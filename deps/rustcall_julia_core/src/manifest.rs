//! FFI manifest model.
//!
//! The manifest is the single source of truth that Julia consumes. It describes
//! every symbol the generated shared library exposes, plus the information
//! Julia needs for generic monomorphization. It is produced by the same `syn`
//! visitors that drive wrapper code generation, so it always reflects what was
//! actually generated.
//!
//! Serialized as TOML so that Julia can read it with the standard-library
//! `TOML` module without extra dependencies.

use serde::{Deserialize, Serialize};

/// The manifest compatibility identifier: the **`MAJOR.MINOR` of the RustCall
/// release** this crate ships in, so `"0.10"` for every v0.10.x. Julia derives
/// the same string from its `Project.toml` and refuses a manifest whose
/// `schema_version` differs (#372).
///
/// Through v0.3.x this was an integer bumped on every manifest edit (the
/// history below, last value 13). Tying it to the release instead means: a
/// **patch** release never changes the identifier, so cached artifacts and an
/// installed extractor stay valid across it; a **minor** release always does,
/// so every consumer rebuilds once and a manifest can change shape freely
/// inside that release; and the extractor and the package cannot disagree,
/// because `test/test_schema_version.jl` reads this constant back through
/// the extractor's `schema-version` output and compares it with the
/// `MAJOR.MINOR` of `Project.toml`. It is a **literal** here, not derived
/// from this crate's version: since #451 the published crates carry a
/// semver of their own (`0.1.0` at first), so a package minor release edits
/// this line by hand (the unit test below only pins its shape). A pre-v0.4
/// consumer meets a string where it expects `13` and refuses it, which is
/// the intended answer.
///
/// History of the integer scheme:
/// * 1: initial manifest (#264).
/// * 2: string ABI (#242): `Arg.abi`, `Method.return_abi` and the
///   `has_owned_string_helper` / `has_borrowed_string_helper` flags decide
///   how a consumer must call the exported symbols (`(ptr, len)` pairs and
///   `<name>_RustCallOwnedString` buffers), so a version-1 consumer must not
///   load a version-2 manifest, nor the reverse.
/// * 3: additive `#[julia]` (#279): the annotated item keeps its name and the
///   exported entry point is a wrapper emitted next to it, so `Function.symbol`
///   and `Method.symbol` now differ from `name` for *every* wrapped item
///   (`rustcall_<fn>` / `rustcall_<Struct>_<method>`), not only for generic
///   instantiations. A version-2 consumer would `dlsym` the Rust name and find
///   nothing.
/// * 4: one vocabulary for the type contract (#276): `Function.return_abi`
///   replaces the pair of `has_*_string_helper` booleans as the *normative*
///   description of a free function's return (the booleans stay, derived, for
///   one release), `Field.abi` says how a field getter returns its value so
///   Julia never re-derives it from the type spelling, and
///   `Method.returns_boxed_struct` states explicitly what Julia used to infer
///   by comparing `return_type` against `"Self"`. A version-3 consumer would
///   read a `String` field getter as an opaque value.
/// * 5: PyO3 crate scan (#275 Phase 1): items carrying only PyO3 attributes are
///   reported alongside `#[julia]` ones with a PyO3 [`Attribute`] origin,
///   every function / struct / method carries [`Function::vis`] and
///   [`Function::skip_reason`], and a `PyResult<T>` return is reported as
///   [`ReturnKind::PyResult`]. `Function::cfg_features` names the crate features
///   an item's `#[cfg]` predicate depends on, so a consumer can reconcile a
///   leniently evaluated scan with a feature set without reading Rust `cfg`
///   syntax. A version-4 consumer would treat a `#[pyfunction]` as an exported
///   `#[julia]` function and `dlsym` a symbol that no wrapper crate has emitted
///   yet.
/// * 6: `Result` / `Option` on struct methods (#268). A `#[julia]` method
///   returning `Result<T, E>` / `Option<T>` is now lowered exactly like a free
///   function — the wrapper returns `CResult_<Struct>_<method>` /
///   `COption_<Struct>_<method>` instead of the type as written — so
///   [`Method::return_kind`] reports [`ReturnKind::Result`] /
///   [`ReturnKind::Option`] where it always said [`ReturnKind::Plain`], with
///   the payload types in [`Method::ok_type`] / [`Method::err_type`] /
///   [`Method::inner_type`]. That is an **ABI change** for those methods, not
///   just a richer description: a version-5 consumer would read a two-payload
///   aggregate as the scalar it used to be. The same version adds
///   [`Function::ok_abi`] / [`Function::err_abi`] / [`Function::inner_abi`] and
///   their `Method` counterparts, which say whether a payload travels as an
///   owned `<owner>_RustCallOwnedString` buffer — the composition of the
///   `Result` and string lowerings that makes `Result<String, String>` work.
///   The same version 6 bump also covers the PyO3 wrapper crate (#275 Phase
///   2), landing together since neither shipped separately: the manifest a
///   wrapper build emits
///   describes generated entry points rather than a scan, so a `py_*` entry can
///   now have `exported = true` and a filled-in `return_abi`, a `PyResult`
///   entry's `err_type` is the `i32` code the wrapper reports
///   (`crate::wrap::PYERR_CODE`) rather than being empty, and the
///   [`skip_reason`] vocabulary gains the four reasons the *generator* can
///   refuse an item for. A version-5 consumer would read a wrapper manifest as
///   a scan and never call anything. Within version 6, additively:
///   [`Method::cfg`] and [`Field::cfg`] carry a class member's own undecided
///   `#[cfg]` predicate (serialized only when non-empty), so a wrapper
///   generated from a lenient scan refuses the member the way it refuses an
///   item; no consumer reads the column, only the generator (#307 review).
///   Also additive within version 6: [`Method::attribute`], the attribute of
///   the impl block a method came from (serialized only when there is one),
///   so the dual-binding attribute deprecated by #275 Phase 3 was reported
///   even on a `#[julia] struct`.
/// * **6 → 7**: two changes, landing in one breaking release (v0.3.0).
///   (a) The dual-binding proc-macro is removed (#312), and with it its value
///   of the [`Attribute`] vocabulary. A version-6 consumer could still meet
///   that origin — and bind the item under its as-written, non-lowered
///   signature — so the two must not read each other's manifests.
///   (b) Module-qualified symbols (#300). Every exported symbol is derived
///   from the item's **FFI name** — [`Function::ffi_name`] /
///   [`Struct::ffi_name`], the item's name with its module path folded in
///   (`crate::codegen::symbol_stem`: `a::run` -> `a__run`) — so two `run`s or
///   two `struct C` in different modules of one crate no longer want the same
///   `rustcall_run` / `C_free`. `Function.symbol` / `Method.symbol` and the
///   field accessors are qualified accordingly, and crate mode now records
///   [`Function::module_path`] / [`Struct::module_path`] for `#[julia]` items
///   (the chain of `#[julia]`-marked inline modules) instead of an empty list.
///   A version-6 consumer would derive `<Struct>_free` and
///   `<owner>_free_rust_string` from the bare name and release a buffer through
///   a symbol that no longer exists.
///
/// * **8** adds [`Method::string_owner`] (#342), the stem a method's string
///   buffers hang off, and it is a *breaking* addition rather than an additive
///   one. Since #342 an inline manifest can hold both buffer shapes at once —
///   a method sharing its struct's buffers, and a cross-module method carrying
///   its own — so a consumer that does not read the column falls back to
///   deriving `<Struct>_free_rust_string` by flavour. For a cross-module
///   method returning an owned `String`, the expanded library exports only
///   `<Struct>_<method>_free_rust_string`, and where the struct has no local
///   string helper at all that derived symbol does not exist: the buffer is
///   never released and leaks, silently. `src/extractor/manifest.jl` validates exact
///   equality, so bumping the version is what makes such a consumer refuse the
///   manifest instead of using the wrong owner (#342 review).
/// * **9** adds [`Function::callable_path`] and [`Struct::callable_path`]
///   (#303): wrappers must call the externally reachable re-export instead
///   of a canonical definition inside a private module.
/// * **10** adds the owned-vector field ABI. [`Field::vec_element`] states the
///   element spelling and [`Field::free_symbol`] names the allocator-matched
///   release export; an older consumer would otherwise read the returned
///   `(ptr, len, cap)` aggregate as a Rust `Vec<T>` value.
/// * **11** widens the `PyResult` ABI: `String` / `&str` success values use
///   [`Function::ok_abi`] / [`Method::ok_abi`] to declare an owned string
///   payload, and a class-valued `PyResult<Self>` stores an owned pointer in
///   the success slot. A schema-10 consumer ignores those shapes and would
///   decode the aggregate with the wrong field type.
/// * **12** records PyO3 class object shape (`extends`, `subclass`, `dict`,
///   `weakref`) and each argument's Python parameter kind/default expression,
///   so wrapper generation can select Python-owned dispatch without reparsing
///   Rust attributes. Default expressions remain diagnostic manifest data;
///   generated wrappers ask PyO3's in-crate dispatcher to evaluate them in
///   their original lexical scope.
/// * **13** adds [`Struct::python_owned_handle`], the wrapper generator's
///   authoritative handle decision. Consumers must not re-infer it after
///   skipped methods have been filtered from the binding surface.
/// * **0.4.x** (additive, #296): [`Arg::abi`] gains `"callback"`, with
///   [`Arg::callback_args`] / [`Arg::callback_return`] carrying the function
///   pointer's signature. A consumer that does not know the column sees an
///   argument it cannot describe and fails closed, as before.
/// * **0.7** (additive, #491): the [`skip_reason`] vocabulary gains
///   [`skip_reason::UNSAFE_FN`], set on a `#[julia]` function or method that
///   is an `unsafe fn`. Codegen refused such an item before the value
///   existed and still does; a consumer that ignores the reason emits a
///   binding for an item whose build fails, as before. Additive within 0.7
///   (#503): every item the codegen refuses stays in the manifest with a
///   [`skip_reason`] from [`skip_reason::CODEGEN_REFUSALS`] — a generic or
///   `impl Trait` signature the flavour cannot wrap, a `Result` / `Option`
///   payload that cannot cross the C ABI, a `Self` the wrapper cannot spell,
///   a lowered string whose lifetime the wrapper cannot honour — decided by
///   [`crate::refusal`], the one place the `compile_error!` comes from too.
pub const SCHEMA_VERSION: &str = "0.10";

#[cfg(test)]
mod schema_version_tests {
    use super::SCHEMA_VERSION;

    /// The identifier is the `MAJOR.MINOR` of the RustCall.jl **release**, not
    /// of this crate: `rustcall_julia_core` is published on crates.io and its semver
    /// moves on its own, while the identifier is the manifest contract between
    /// RustCall.jl and the extractor, both of which ship from one tree. It is
    /// therefore a literal here, cross-checked where both sides exist — the
    /// extractor's `schema-version` output against `MANIFEST_SCHEMA_VERSION`
    /// (from `Project.toml`) in `test/test_schema_version.jl`. This test only
    /// pins its shape.
    #[test]
    fn schema_version_is_major_minor() {
        let parts: Vec<&str> = SCHEMA_VERSION.split('.').collect();
        assert_eq!(parts.len(), 2, "SCHEMA_VERSION must be MAJOR.MINOR");
        for part in parts {
            assert!(
                !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()),
                "SCHEMA_VERSION components must be numeric, got {SCHEMA_VERSION}"
            );
        }
    }
}

/// Vocabulary of [`Function::skip_reason`] / [`Struct::skip_reason`] /
/// [`Method::skip_reason`]. An empty reason means the item is wrappable.
///
/// The values are a closed set so Julia can group and translate them; anything
/// carrying a detail appends it after a `:`.
pub mod skip_reason {
    /// The item is not `pub`, so a wrapper crate compiled outside the scanned
    /// crate cannot name it (`E0603`).
    pub const NOT_PUBLIC: &str = "not_public";
    /// The signature mentions a type that only exists with a live Python
    /// interpreter (`PyObject`, `Py<T>`, `Bound<'_, T>`, `Python<'_>`,
    /// `PyRef`, anything under `pyo3::`). The offending type follows the colon.
    pub const PYO3_TYPE: &str = "pyo3_type";
    /// A `#[pymodule]` initialiser: it exists to be called by the Python
    /// import machinery and has no meaning without an interpreter.
    pub const PYMODULE: &str = "pymodule";
    /// A generic item: monomorphization of PyO3 items is not part of #275.
    pub const GENERIC: &str = "generic";
    /// A method whose `#[pyclass]` is itself skipped (the reason follows the
    /// colon), so there is no handle type to hang it off.
    pub const OWNER_SKIPPED: &str = "owner_skipped";
    /// Another item already claims this entry's exported symbol (it follows the
    /// colon). Since #300 the symbol folds the module path in, so items in
    /// different modules no longer collide; what remains is a coincidence
    /// such as a crate-root `fn a__run` next to `a::run`, or a `#[julia]` item
    /// and a PyO3 entry on one name. A single wrapper crate cannot export a
    /// symbol twice.
    pub const SYMBOL_COLLISION: &str = "symbol_collision";
    /// The wrapper generator cannot lower an argument: its type is neither
    /// FFI-compatible nor a `String` / `&str`, or its name is not an
    /// identifier. The spelling follows the colon (#275 Phase 2).
    pub const UNSUPPORTED_ARG: &str = "unsupported_arg";
    /// The wrapper generator cannot lower the return value: the type, or a
    /// `Result` / `Option` payload inside it, does not cross the C ABI as a
    /// single value. The spelling follows the colon (#275 Phase 2).
    pub const UNSUPPORTED_RETURN: &str = "unsupported_return";
    /// A `PyResult<T>` whose `Ok` type does not fit in the `CResult`
    /// aggregate (a `Vec`, an unrelated struct by value, ...). The spelling follows the
    /// colon. Widening this is tracked by #303 (#275 Phase 2).
    pub const PY_RESULT_PAYLOAD: &str = "py_result_payload";
    /// The item carries a `#[cfg(...)]` predicate the scan could not decide,
    /// so whether the build the wrapper links against has it at all is
    /// unknown; calling an item that is not there is a compile error in
    /// generated code. The predicate follows the colon (#275 Phase 2).
    pub const CFG_UNDECIDED: &str = "cfg_undecided";
    /// An `async fn`: its declared output is what the future resolves to, and
    /// a wrapper calling it would hand back the future — a type error in the
    /// generated crate, and nothing an `extern "C"` could return. The wrapper
    /// has no executor to drive it (#307 review).
    pub const ASYNC_FN: &str = "async_fn";
    /// A `#[staticmethod]` whose Julia name and arity another item already
    /// defines — a free function, or another class's static method of the
    /// same name: both become one untyped module-level Julia function, and the
    /// later definition would silently replace the earlier. The earlier
    /// item's qualified name follows the colon (#307 review).
    pub const JULIA_NAME_COLLISION: &str = "julia_name_collision";
    /// A `#[julia]` item that is an `unsafe fn` — a free function, or a method
    /// of a `#[julia]` struct (#491). Its `extern "C"` entry point would let
    /// Julia call it with none of the requirements its `unsafe` states
    /// upheld, so codegen refuses it with a `compile_error!` at the item;
    /// the reason lets the Julia generators name that refusal before anything
    /// is built.
    pub const OWNED_RETURN: &str = "owned_return";
    pub const UNSAFE_FN: &str = "unsafe_fn";
    /// An optional owner outside the finite synchronous nullable-pointer contract.
    pub const OPTIONAL_OWNER_SIGNATURE: &str = "optional_owner_signature";
    /// A `#[julia]` item generic over type or const parameters the flavour
    /// cannot bind (#503): any generic item of a crate (the proc macro sees
    /// one item and cannot know the instantiations), a const-generic
    /// function of a `rust"""` block, or a method generic in its own right.
    /// The parameters follow the colon (`generic_signature:T, const N`).
    pub const GENERIC_SIGNATURE: &str = "generic_signature";
    /// A `#[julia]` function or method with `impl Trait` in its signature,
    /// which makes it generic (#503).
    pub const IMPL_TRAIT: &str = "impl_trait";
    /// A `#[julia]` function whose `Result` / `Option` payload cannot cross
    /// the C ABI (#503). The payload type follows the colon.
    pub const NON_FFI_PAYLOAD: &str = "non_ffi_payload";
    /// A method whose signature names a trait's `Self::X` in a trait impl
    /// whose trait the header names by a path the wrapper may not have in
    /// scope (#482, #503).
    pub const SELF_TRAIT_PATH: &str = "self_trait_path";
    /// A method whose signature has a `Self` the wrapper, a free function,
    /// cannot spell — inside a macro invocation, whose name follows the
    /// colon (#482, #503).
    pub const UNSPELLABLE_SELF: &str = "unspellable_self";
    /// An item whose returned reference borrows, by lifetime elision, a
    /// `&str` argument that arrives as a pointer and a length and is rebuilt
    /// for the call (#484, #503). The argument follows the colon.
    pub const LOWERED_STR_BORROW: &str = "lowered_str_borrow";
    /// An item one of whose lowered `&'a str` arguments names a lifetime the
    /// call cannot end inside the wrapper (#482, #503). The argument follows
    /// the colon.
    pub const LOWERED_STR_LIFETIME: &str = "lowered_str_lifetime";
    /// A numeric slice with an unsupported representation or a signature
    /// outside the synchronous call-scoped contract (#570), including generic
    /// and async wrappers. The argument or signature category follows the colon.
    pub const SLICE_SIGNATURE: &str = "slice_signature";
    /// A method whose typed receiver the wrapper cannot read — a type alias,
    /// a smart pointer, or the type under another spelling than the impl
    /// header's (`crate::receiver`, #497, #509). Its wrapper calls the method
    /// by path (`<S>::m(..)`, `<S as Trait>::m(..)`), which passes the
    /// receiver exactly as declared. The receiver type follows the colon.
    pub const RECEIVER_TYPE: &str = "receiver_type";
    /// The name v0.7.1 gave [`RECEIVER_TYPE`] (#497), for trait-impl methods
    /// only. No longer emitted, but kept a codegen refusal: schema 0.7 is
    /// additive, so a manifest written by a v0.7.1 extractor still carries
    /// it, and a consumer must go on treating it as refused (PR #511
    /// review).
    pub const TRAIT_RECEIVER: &str = "trait_receiver";

    /// Every reason the `#[julia]` codegen itself refuses an item for, with a
    /// `compile_error!` at the item ([`crate::refusal`], #503). An item
    /// carrying one of them gets no wrapper and claims no symbol; Julia binds
    /// nothing for it and the boundary report lists it.
    pub const CODEGEN_REFUSALS: &[&str] = &[
        SLICE_SIGNATURE,
        OPTIONAL_OWNER_SIGNATURE,
        OWNED_RETURN,
        UNSAFE_FN,
        GENERIC_SIGNATURE,
        IMPL_TRAIT,
        NON_FFI_PAYLOAD,
        SELF_TRAIT_PATH,
        UNSPELLABLE_SELF,
        LOWERED_STR_BORROW,
        LOWERED_STR_LIFETIME,
        RECEIVER_TYPE,
        TRAIT_RECEIVER,
    ];

    /// The kinds of [`CODEGEN_REFUSALS`] no current codegen emits, kept only
    /// so a manifest of an earlier release within the schema is still read
    /// as refusing the item.
    pub const LEGACY_CODEGEN_REFUSALS: &[&str] = &[TRAIT_RECEIVER];

    /// Whether `reason` is one of [`CODEGEN_REFUSALS`], its detail aside.
    pub fn is_codegen_refusal(reason: &str) -> bool {
        let kind = reason.split(':').next().unwrap_or("");
        CODEGEN_REFUSALS.contains(&kind)
    }

    /// `"<kind>:<detail>"`, e.g. `"pyo3_type:Python<'_>"`.
    pub fn detailed(kind: &str, detail: &str) -> String {
        format!("{kind}:{detail}")
    }
}

/// Which pipeline produced the manifest.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    /// `rust"""..."""` blocks: `#[julia]` items are expanded by the extractor CLI
    /// before `rustc` runs, all `pub fn` methods of `#[julia]` structs are wrapped,
    /// and generic items are reported for runtime monomorphization.
    Inline,
    /// `@rust_crate`: `#[julia]` items are expanded by the `rustcall_julia_macros`
    /// proc-macro inside Cargo; only explicitly attributed methods are wrapped.
    Crate,
}

impl Mode {
    pub fn parse(s: &str) -> Option<Mode> {
        match s {
            "inline" => Some(Mode::Inline),
            "crate" => Some(Mode::Crate),
            _ => None,
        }
    }
}

/// Which attribute (if any) marked an item.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Attribute {
    Julia,
    /// `#[derive(JuliaStruct)]` on a struct (inline mode only).
    DeriveJuliaStruct,
    /// `#[pyfunction]` with no RustCall attribute (#275). The item is reported
    /// so a Phase-2 wrapper crate can generate an `extern "C"` entry point for
    /// it; nothing exports it yet.
    PyFunction,
    /// `#[pyclass]` with no RustCall attribute (#275): an opaque handle, never
    /// `repr(C)`.
    PyClass,
    /// A method collected from a `#[pymethods]` block of a [`Attribute::PyClass`]
    /// struct (#275).
    PyMethods,
    /// A `#[pymodule]` initialiser (#275). Always skipped, see
    /// [`skip_reason::PYMODULE`].
    PyModule,
    /// No RustCall attribute: a plain function that is still reported so Julia
    /// can register return types for `@rust f(...)` calls without `::T`.
    None,
}

impl Attribute {
    /// Whether this origin comes from the PyO3 scan (#275) rather than from a
    /// RustCall attribute.
    pub fn is_pyo3_scan(self) -> bool {
        matches!(
            self,
            Attribute::PyFunction | Attribute::PyClass | Attribute::PyMethods | Attribute::PyModule
        )
    }

    /// `serde(skip_serializing_if)` predicate for the optional
    /// [`Method::attribute`] column: no attribute, nothing written.
    pub fn is_none(&self) -> bool {
        matches!(self, Attribute::None)
    }

    /// Whether RustCall generates an `extern "C"` wrapper for an item
    /// reported under this attribute, and with it a panic channel and any
    /// string buffers the signature needs.
    ///
    /// False for [`Attribute::None`]: a plain `#[no_mangle] extern "C"`
    /// function is reported only so Julia can register its return type. It is
    /// exported under its own name and claims no derived name, which is why a
    /// hand-written `release` / `release_take_panic` pair is two unrelated
    /// exports rather than a collision (#338).
    pub fn generates_wrapper(self) -> bool {
        !matches!(self, Attribute::None)
    }
}

/// The absence of an attribute, which is what a `#[serde(default)]` column
/// reads as when the extractor omitted it.
impl Default for Attribute {
    fn default() -> Self {
        Attribute::None
    }
}

/// Shape of a function's return value on the C ABI.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReturnKind {
    /// Returned as-is.
    #[default]
    Plain,
    /// `()` / no return type.
    Unit,
    /// `Result<T, E>` wrapped into `CResult_<fn>` `{ is_ok: u8, ok_value: T, err_value: E }`.
    Result,
    /// `Option<T>` wrapped into `COption_<fn>` `{ is_some: u8, value: T }`.
    Option,
    /// `PyResult<T>` (= `Result<T, PyErr>`) of a scanned PyO3 item (#275), with
    /// `T` in [`Function::ok_type`] / [`Method::ok_type`].
    ///
    /// Creating and dropping a `PyErr` without a Python interpreter is safe,
    /// but rendering one is not: `Display`/`Debug` on a `PyErr` panics inside
    /// pyo3 and the panic crossing `extern "C"` aborts the process. A Phase-2
    /// wrapper must therefore report the error as an opaque flag and never
    /// format it.
    PyResult,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Arg {
    /// Why a reference-shaped argument could not be proved to name a checked owner.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub borrow_reason: String,
    pub name: String,
    pub rust_type: String,
    /// How the wrapper receives the argument: `""` as written (`rust_type`),
    /// `"string"` (`String`: `(ptr, len)` bytes copied into an owned String),
    /// `"str"` (`&str`, any lifetime: `(ptr, len)` bytes borrowed),
    /// `"slice"` / `"slice_mut"` (`&[T]` / `&mut [T]`: a typed pointer and
    /// `usize` length, with [`Arg::slice_element`] / [`Arg::slice_length`]; #570),
    /// `"option_slice"` / `"option_slice_mut"` (`Option<&[T]>` /
    /// `Option<&mut [T]>`: an `i32` presence tag followed by the same typed
    /// pointer and `usize` length, rebuilt call-scoped; #619),
    /// `"callback"` (a C-ABI function pointer, passed as written; #296),
    /// `"handle"` / `"handle_mut"` (`&T` / `&mut T` of a `#[julia]` struct
    /// of this scan, [`Arg::handle`]; #565), `"handle_optional"` /
    /// `"handle_optional_mut"` (a nullable thin pointer for `Option<&T>` /
    /// `Option<&mut T>`, explicitly reconstructed by the producer; #571),
    /// `"option_scalar"` (`Option<T>` for a primitive `T`: an `i32` presence
    /// tag and the value, with [`Arg::slice_element`] naming the element;
    /// #609), `"option_str"` (`Option<&str>`: an `i32` presence tag and the
    /// `(ptr, len)` bytes of a call-scoped string; #612).
    /// `"optional_borrow"` is an unresolved optional reference: consumers
    /// must refuse it rather than assume a concrete owner or native Option ABI.
    /// `"borrow_unresolved"` marks a required reference whose lexical scope cannot
    /// prove a borrowed owner ([`Arg::borrow_reason`]; #569).
    #[serde(default)]
    pub abi: String,
    /// For required or optional handle ABIs: the [`Struct::ffi_name`] of
    /// the `#[julia]` struct the argument borrows (`&Self`, `&Value`,
    /// `&mut crate::a::Value`). The wrapper takes the reference as written —
    /// a thin pointer in the C ABI — so the consumer passes the pointer its
    /// own handle object owns, never a value. Recorded only when the path
    /// names that struct with certainty (`borrow_scope`);
    /// unresolved optional references keep `abi = "optional_borrow"` and
    /// an empty handle; they may carry [`Arg::borrow_reason`]. Required
    /// unsupported scope carries `borrow_unresolved`; ordinary unknown paths
    /// stay unclassified. Optional producers export `_optional_owner_ptr_v1`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub handle: String,
    /// Canonical initialized primitive representation for `slice` /
    /// `slice_mut` / `option_slice` / `option_slice_mut`, and the element
    /// type for `option_scalar`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub slice_element: String,
    /// Length slot representation (`usize`, the C ABI's size_t).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub slice_length: String,
    /// For `abi == "callback"`: the parameter spellings of the function
    /// pointer (`extern "C" fn(i64, f64) -> i64` → `["i64", "f64"]`), so the
    /// consumer builds the callback from the manifest rather than from Rust
    /// syntax (#264). Empty otherwise.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub callback_args: Vec<String>,
    /// For `abi == "callback"`: the return spelling of the function pointer,
    /// `""` for a unit or absent return. Empty otherwise.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub callback_return: String,
    /// Rust expression from `#[pyo3(signature = (...))]` / `#[args(...)]`.
    /// It is never evaluated by a manifest consumer; an empty value means the
    /// Python argument is required.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub python_default: String,
    /// `positional_only`, `positional_or_keyword`, `keyword_only`, `var_args`
    /// or `kw_args`; empty outside a declared PyO3 signature.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub python_kind: String,
    /// The PyO3 host's hint for this value, read by the scan off the type
    /// (#264): see [`PyShape`]. Present on every PyO3-scanned position and
    /// absent everywhere else. Additive within schema 0.7.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub py_shape: Option<PyShape>,
}

/// What the Python-host bindings may assume about a value of a PyO3 item's
/// argument, return or property, read by the scan off the type's spelling so
/// no consumer reads a Rust type (#264). It is a **hint**, never a correctness
/// input (PR #525 review): the host converts every value by what it is at run
/// time — a class handle to its Python object, a Julia array to a numpy array,
/// `None` to `nothing`, an object of a bound class to its Julia handle — and a
/// hint only chooses the Julia type an otherwise unconverted Python value is
/// read back as, falling back to the Python object when it does not fit. No
/// path is resolved, so an alias or a crate's own `Option` is `opaque`:
///
/// * `"scalar"` — a bare primitive, `name` its spelling (`i32`, `f64`, `bool`);
/// * `"string"` — `String` or a `&str`; `"unit"` — `()`;
/// * `"vec"` / `"option"` — `Vec<T>` / `Option<T>`, bare or under `std` /
///   `core` / `alloc`, `inner` the element's hint;
/// * `"array"` — a pyo3-numpy `PyArray<N>` / `PyReadonlyArray<N>` (`N` a rank
///   or `Dyn`, `rank = -1`), bare or behind `Py` / `Bound`; `name` the element
///   primitive;
/// * `"injected"` — supplied by the interpreter, not by the caller: a type
///   whose last segment is `Python` (PyO3's own rule for the token) or
///   `PyModule`; the one kind the host acts on, by dropping the argument;
/// * `"opaque"` — anything else.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PyShape {
    pub kind: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    #[serde(default, skip_serializing_if = "is_zero_rank")]
    pub rank: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inner: Option<Box<PyShape>>,
}

fn is_zero_rank(rank: &i32) -> bool {
    *rank == 0
}

impl PyShape {
    pub fn of(kind: &str) -> Self {
        PyShape {
            kind: kind.to_string(),
            name: String::new(),
            rank: 0,
            inner: None,
        }
    }

    pub fn named(kind: &str, name: &str) -> Self {
        PyShape {
            name: name.to_string(),
            ..PyShape::of(kind)
        }
    }

    pub fn wrapping(kind: &str, inner: PyShape) -> Self {
        PyShape {
            inner: Some(Box::new(inner)),
            ..PyShape::of(kind)
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TraitBound {
    pub trait_name: String,
    #[serde(default)]
    pub type_params: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TypeParam {
    pub name: String,
    #[serde(default)]
    pub bounds: Vec<TraitBound>,
}

/// A free function.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Function {
    pub name: String,
    /// The stem every generated symbol of the function hangs off
    /// (`crate::codegen::symbol_stem`, schema 7, #300): `name` at the crate
    /// root, module-qualified otherwise (`a::run` -> `a__run`). The wrapper is
    /// `rustcall_<ffi_name>` ([`Function::symbol`]) and a string result is
    /// released through `<ffi_name>_free_rust_string`.
    #[serde(default)]
    pub ffi_name: String,
    /// Exported C symbol. `#[julia]` is additive, so a wrapped function is
    /// exported as `rustcall_<name>` and never under `name` itself (#279); a
    /// plain `#[no_mangle] extern "C"` function keeps its own name.
    pub symbol: String,
    /// Which attribute the item was reported for. Since schema 5 this is also
    /// the *origin*: a `py_*` value means the entry came from the PyO3 scan of
    /// #275, not from a RustCall attribute.
    pub attribute: Attribute,
    /// Visibility as written: `"pub"`, `"pub(crate)"`, `"pub(super)"`,
    /// `"pub(in path)"`, or `""` for a private item. Only a `pub` item can be
    /// called from a wrapper crate compiled outside the scanned crate (#275).
    #[serde(default)]
    pub vis: String,
    /// Why this item cannot be wrapped, from the [`skip_reason`] vocabulary;
    /// empty when it can (#275). Always empty for `#[julia]` items, which are
    /// only reported when they are wrapped.
    #[serde(default)]
    pub skip_reason: String,
    /// The name the item is exposed under in Python (`#[pyo3(name = "...")]`),
    /// empty when it is the Rust name or the item is not a PyO3 one (#275).
    #[serde(default)]
    pub python_name: String,
    /// The Python attribute path of a **declarative** PyO3 module item
    /// (`#[pymodule] mod outer { ... }`, #424), below the imported module:
    /// empty for a direct item (`module.f`, and for every function-form
    /// crate), `["inner"]` for one in a nested `#[pymodule] mod inner`
    /// (`module.inner.g`). Additive within schema 0.6.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub python_path: Vec<String>,
    /// True when the generated code carries `#[no_mangle] extern "C"`.
    ///
    /// Always `false` for a PyO3-scanned item: [`Function::symbol`] names the
    /// wrapper a Phase-2 wrapper crate *will* emit, and nothing exports it yet.
    pub exported: bool,
    /// `#[cfg(...)]` predicate of the item (`unix`, `all(unix, feature = "x")`),
    /// empty when unconditional. Items whose predicate is false under the
    /// configuration given to the extractor are not reported at all.
    #[serde(default)]
    pub cfg: String,
    /// Crate features the item's `#[cfg(...)]` predicate depends on
    /// (`#[cfg(feature = "python")]` -> `["python"]`), empty when it has none.
    ///
    /// The crate scan evaluates `#[cfg]` leniently, so a feature-gated item is
    /// reported even though whether it exists depends on the feature set the
    /// crate is built with. This column lets a consumer reconcile the two by
    /// set membership, without handling Rust `cfg` syntax itself (#275, #264).
    #[serde(default)]
    pub cfg_features: Vec<String>,
    pub is_generic: bool,
    #[serde(default)]
    pub type_params: Vec<TypeParam>,
    #[serde(default)]
    pub args: Vec<Arg>,
    /// Return type as written in the source (`i32`, `Result<f64, i32>`, `()`).
    pub return_type: String,
    pub return_kind: ReturnKind,
    /// How the wrapper returns the value: `""` as written, `"string"` for an
    /// owned `<fn>_RustCallOwnedString` (a `String`, or a `&str` copied because
    /// it may borrow from a converted argument), `"str"` for a borrowed
    /// `<fn>_RustCallBorrowedString`. Same vocabulary as [`Arg::abi`] and
    /// [`Method::return_abi`]; this is the normative column since schema 4 and
    /// the `has_*_string_helper` booleans below are derived from it (#276).
    #[serde(default)]
    pub return_abi: String,
    /// Explicit owned direct result or Result Ok owner (Struct::ffi_name).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub return_handle: String,
    /// `T` of `Result<T, E>`, empty otherwise.
    #[serde(default)]
    pub ok_type: String,
    /// `E` of `Result<T, E>`, empty otherwise.
    #[serde(default)]
    pub err_type: String,
    /// `T` of `Option<T>`, empty otherwise.
    #[serde(default)]
    pub inner_type: String,
    /// How each `Result` / `Option` payload travels: `""` as written,
    /// `"string"` for an owned `<fn>_RustCallOwnedString` buffer released
    /// through `<fn>_free_rust_string` (schema 6, #268). This is what makes
    /// the `Result` and string lowerings composable: `Result<String, String>`
    /// is one aggregate holding two such buffers, of which exactly the active
    /// one is initialized and must be released.
    #[serde(default)]
    pub ok_abi: String,
    #[serde(default)]
    pub err_abi: String,
    #[serde(default)]
    pub inner_abi: String,
    /// The function returns `String`: the wrapper returns
    /// `<fn>_RustCallOwnedString { ptr, len, cap }`, released through
    /// `<fn>_free_rust_string(ptr, len, cap)` (#242).
    ///
    /// Derived from [`Function::return_abi`] since schema 4 and kept for one
    /// release so a consumer that still reads the boolean keeps working (#276).
    #[serde(default)]
    pub has_owned_string_helper: bool,
    /// The function returns `&str`: the wrapper returns
    /// `<fn>_RustCallBorrowedString { ptr, len }` (#242). Derived from
    /// [`Function::return_abi`], see [`Function::has_owned_string_helper`].
    #[serde(default)]
    pub has_borrowed_string_helper: bool,
    /// Source of the function item (generic functions only), used for
    /// runtime monomorphization via `specialize`.
    #[serde(default)]
    pub source: String,
    /// Whether the body contains a `#[cfg(...)]` / `#[cfg_attr(...)]`
    /// attribute or a `cfg!(...)` macro. Item-level pruning never resolves
    /// those, so the body still depends on the configuration it is compiled
    /// under; a caller that later compiles the (specialized) source under
    /// another configuration than the one the item was extracted for must
    /// refuse rather than guess.
    #[serde(default)]
    pub body_has_cfg: bool,
    /// 1-based line of the item in the input file.
    pub line: usize,
    /// Enclosing inline modules (`mod api { mod deep { fn f } }` -> `["api", "deep"]`).
    /// `specialize` locates the function by `module_path::name` in the expanded source.
    ///
    /// What the list means depends on the origin (schema 7, #300): for an
    /// inline block it is every enclosing inline module; for a `#[julia]` item
    /// of a crate it is the chain of `#[julia]`-marked inline modules — the
    /// path the proc-macro folded into the symbol — with file modules
    /// (`mod a;`) transparent; for a PyO3-scanned item it is the real path of
    /// the crate's module tree. In every case [`Function::ffi_name`] is derived
    /// from it, and a consumer that lays items out per module keys on it.
    #[serde(default)]
    pub module_path: Vec<String>,
    /// External Rust spelling, including the item name, when re-exported from
    /// its canonical module. Empty means module_path + name (legacy manifests).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub callable_path: Vec<String>,
    /// The PyO3-host hint of the value the function returns — of `T` for a
    /// `PyResult<T>` — see [`Arg::py_shape`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub py_return: Option<PyShape>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Field {
    pub name: String,
    pub rust_type: String,
    /// How the generated getter returns the field: `""` as written
    /// (`rust_type`), `"string"` for an owned `<Struct>_RustCallOwnedString`
    /// released through `<Struct>_free_rust_string`, or `"vec"` for the
    /// owned buffer described by [`Field::vec_element`] and [`Field::free_symbol`]. Same vocabulary as
    /// [`Arg::abi`] / [`Method::return_abi`], so Julia never has to re-derive
    /// the lowering from the type spelling (#276).
    #[serde(default)]
    pub abi: String,
    /// Element type for the `"vec"` ABI. Empty for every other field.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub vec_element: String,
    /// Export that reconstructs and drops the owned vector returned by this
    /// getter. Empty unless `abi == "vec"` and a getter is emitted.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub free_symbol: String,
    /// Whether Julia may read this field through an exported getter.
    pub ffi_compatible: bool,
    /// Exported symbol that reads the field. Usually `<Struct>_get_<field>`; in
    /// inline mode a same-named method wrapper takes precedence. Empty if none.
    #[serde(default)]
    pub getter: String,
    /// Exported symbol that writes the field (`<Struct>_set_<field>`). Empty if none.
    #[serde(default)]
    pub setter: String,
    /// The name the field is exposed under in Python
    /// (`#[pyo3(get, name = "...")]`), empty when it is the Rust name or the
    /// struct is not a `#[pyclass]` (#275).
    #[serde(default)]
    pub python_name: String,
    /// Visibility of the field as written, in the vocabulary of
    /// [`Function::vis`]. A `#[pyo3(get)]` on a **private** field still gives
    /// Python a descriptor — pyo3 generates it inside the crate — but a wrapper
    /// crate compiled outside cannot read `Struct::field`, so only a `pub`
    /// field gets accessors from the PyO3 scan (#275).
    #[serde(default)]
    pub vis: String,
    /// `#[cfg(...)]` predicate on the field that the scan could not decide
    /// (see [`Function::cfg`]); empty — and then omitted — when there is
    /// none. A wrapper crate generated from a leniently evaluated scan refuses
    /// the accessors of such a field instead of naming a member the build it
    /// is compiled against may not have (#307 review).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cfg: String,
    /// Whether PyO3 exposes the field to Python (`#[pyo3(get)]`, or
    /// `get_all`), independent of whether a wrapper crate can read it
    /// ([`Field::ffi_compatible`]). The Python-host path reads through the
    /// object, so a private field of a private struct is readable even though
    /// it has no exported getter (#424). Additive within schema 0.6.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pyo3_get: bool,
    /// Whether PyO3 exposes a setter for the field (`#[pyo3(set)]`, or
    /// `set_all`; never when the class is `frozen`). See [`Field::pyo3_get`].
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pyo3_set: bool,
    /// The PyO3-host hint of the field's value; see [`Arg::py_shape`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub py_shape: Option<PyShape>,
    /// The accessors this field had before a **symbol collision** took them.
    ///
    /// In memory only, and never serialized: it exists so the collision
    /// analysis can be run again from the state it found. Every other skip the
    /// analysis produces is a `skip_reason` it can simply clear and re-derive,
    /// but a field's accessors are *erased*, and the entry that took them may
    /// yet be refused by the generator — after which the field's own getter is
    /// valid again and there would be nothing left to restore it from
    /// (#392 review). Set by the first clearing only, so the original survives
    /// any number of passes.
    #[serde(skip)]
    pub precollision: Option<Box<FieldAccessors>>,
}

/// What [`Field::precollision`] remembers: everything a symbol collision
/// clears on a field.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FieldAccessors {
    pub ffi_compatible: bool,
    pub getter: String,
    pub setter: String,
    pub free_symbol: String,
}

impl Field {
    /// Remember the accessors, once, before a collision clears them.
    pub fn remember_accessors(&mut self) {
        if self.precollision.is_none() {
            self.precollision = Some(Box::new(FieldAccessors {
                ffi_compatible: self.ffi_compatible,
                getter: self.getter.clone(),
                setter: self.setter.clone(),
                free_symbol: self.free_symbol.clone(),
            }));
        }
    }

    /// Put back what a collision cleared, so the analysis can decide again.
    pub fn restore_accessors(&mut self) {
        if let Some(saved) = &self.precollision {
            self.ffi_compatible = saved.ffi_compatible;
            self.getter = saved.getter.clone();
            self.setter = saved.setter.clone();
            self.free_symbol = saved.free_symbol.clone();
        }
    }
}

impl Method {
    /// The part of every per-method name after the struct stem
    /// ([`crate::codegen::method_stem`], #506), from [`Method::trait_path`].
    pub fn method_stem(&self) -> String {
        let trait_name = syn::parse_str::<syn::Path>(&self.trait_path)
            .ok()
            .and_then(|path| crate::codegen::trait_name_of(&path));
        crate::codegen::method_stem(trait_name.as_deref(), &self.name)
    }

    /// The name Julia binds the method under: [`Method::julia_name`], or the
    /// Rust name when that is empty.
    pub fn julia_name(&self) -> &str {
        if self.julia_name.is_empty() {
            &self.name
        } else {
            &self.julia_name
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Method {
    pub name: String,
    /// Exported C symbol of the wrapper (`rustcall_<Struct>_<method>`, #279).
    /// Empty for generic structs, whose wrappers are registered for
    /// monomorphization instead.
    pub symbol: String,
    pub is_static: bool,
    pub is_mutable: bool,
    pub is_constructor: bool,
    /// Visibility as written: `"pub"`, `"pub(crate)"`, `"pub(super)"`,
    /// `"pub(in path)"`, or `""` for a private item. Only a `pub` item can be
    /// called from a wrapper crate compiled outside the scanned crate (#275).
    #[serde(default)]
    pub vis: String,
    /// Why this item cannot be wrapped, from the [`skip_reason`] vocabulary;
    /// empty when it can (#275). Always empty for `#[julia]` items, which are
    /// only reported when they are wrapped.
    #[serde(default)]
    pub skip_reason: String,
    /// The name the item is exposed under in Python (`#[pyo3(name = "...")]`),
    /// empty when it is the Rust name or the item is not a PyO3 one (#275).
    /// For a `#[getter]` / `#[setter]` method it is the **property** PyO3
    /// exposes: `#[getter(x)]`, or the method's name without `r#` and without
    /// a `get_` / `set_` prefix (`fn set_x` is `x`, #524).
    #[serde(default)]
    pub python_name: String,
    /// `"getter"` / `"setter"` for a `#[getter]` / `#[setter]` method of a
    /// `#[pymethods]` block, empty otherwise (#275).
    #[serde(default)]
    pub accessor: String,
    /// The attribute of the **impl block** the method came from — `julia` for
    /// a `#[julia] impl`, `py_methods` for a scanned `#[pymethods]` block —
    /// which need not be the struct's own (#275 Phase 3). `None` — and then
    /// omitted — for an inline-mode impl, which carries no attribute. Additive
    /// within schema 6, like [`Method::cfg`].
    #[serde(default, skip_serializing_if = "Attribute::is_none")]
    pub attribute: Attribute,
    /// Shape of the return value, as for a free function. A `#[julia]` method
    /// returning `Result<T, E>` / `Option<T>` is [`ReturnKind::Result`] /
    /// [`ReturnKind::Option`] (schema 6, #268); a scanned `#[pymethods]` method
    /// returning `PyResult<T>` is [`ReturnKind::PyResult`] with `T` in
    /// [`Method::ok_type`], so a Phase-2 wrapper never has to re-read the Rust
    /// type spelling (#275).
    #[serde(default)]
    pub return_kind: ReturnKind,
    /// `T` of a `PyResult<T>` / `Result<T, E>` return, empty otherwise (#275).
    #[serde(default)]
    pub ok_type: String,
    /// `E` of a `Result<T, E>` return, empty otherwise (#275).
    #[serde(default)]
    pub err_type: String,
    /// `T` of an `Option<T>` return, empty otherwise (#275).
    #[serde(default)]
    pub inner_type: String,
    /// The stem this method's string buffers hang off:
    /// `<owner>_RustCallOwnedString`, `<owner>_free_rust_string` and
    /// `<owner>_RustCallBorrowedString` — for a string return
    /// ([`Method::return_abi`]) as much as for a string `Result` / `Option`
    /// payload ([`Method::ok_abi`]).
    ///
    /// The struct's own [`Struct::ffi_name`] when the wrapper is emitted next
    /// to the struct and shares its buffers; `<ffi_name>_<method>`
    /// (`crate::codegen::method_string_owner`) when the wrapper declares its
    /// own — every crate-flavour method, and since #342 an inline method whose
    /// `#[julia] impl` block sits in another module than its struct, whose
    /// wrapper is emitted at the block. One inline manifest can hold both
    /// shapes, so the manifest **states** the owner rather than leaving a
    /// consumer to infer it from the flavour, exactly as schema 6 states the
    /// payload ABIs instead of leaving them to be read off the spelling
    /// (#268). Empty when no `#[julia]` wrapper exists (a scanned
    /// `#[pymethods]` entry, a generic struct's methods, whose wrappers are
    /// monomorphized under names Julia chooses); a consumer then falls back to
    /// its flavour's derivation. Additive within schema 7.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub string_owner: String,
    /// The trait of the impl block the method was written in, as the header
    /// spells it (`tr::Limits`); empty — and then omitted — for an inherent
    /// method. A method is identified by `(trait_path, name)`: a refused
    /// `#[julia]` method of a trait impl is recorded on its struct (#503) and
    /// must not be merged with an inherent method, or another trait's, of the
    /// same name. Additive within schema 0.7. Since #506 every `#[julia]`
    /// method of a crate trait impl is described, its wrapper exported under
    /// [`Method::method_stem`].
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub trait_path: String,
    /// The name Julia binds the method under, when it is not [`Method::name`]
    /// (#506): a trait impl's method whose name another described method of
    /// the struct also has — an inherent one, or another trait's — is bound
    /// as `<Trait>_<name>` (`Far_m`), the inherent method keeping `m`, as
    /// Rust's own method resolution prefers it. Empty — and then omitted —
    /// for every other method, which is bound under its name. Decided once,
    /// by the crate scan (`extract::julia_method_names`). Additive within
    /// schema 0.7.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub julia_name: String,
    /// The PyO3-host hint of the value the method returns — of `T` for a
    /// `PyResult<T>`; see [`Arg::py_shape`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub py_return: Option<PyShape>,
    /// How each `Result` / `Option` payload travels: `""` as written,
    /// `"string"` for an owned `<owner>_RustCallOwnedString` buffer released
    /// through `<owner>_free_rust_string` (schema 6, #268), the owner being
    /// [`Method::string_owner`].
    #[serde(default)]
    pub ok_abi: String,
    #[serde(default)]
    pub err_abi: String,
    #[serde(default)]
    pub inner_abi: String,
    /// Whether the wrapper boxes the result and returns `*mut Struct`
    /// (`crate::codegen::returns_boxed_struct`). Julia used to infer this by
    /// comparing `return_type` against `"Self"` and the struct name, which
    /// disagreed with codegen for a non-static method called `new` (#276).
    #[serde(default)]
    pub returns_boxed_struct: bool,
    #[serde(default)]
    pub args: Vec<Arg>,
    pub return_type: String,
    /// How the wrapper returns the value: `""` as written, `"string"` for an
    /// owned `<owner>_RustCallOwnedString` (a `String`, or a `&str` copied
    /// because it may borrow from a converted argument), `"str"` for a
    /// borrowed `<owner>_RustCallBorrowedString`, the owner being
    /// [`Method::string_owner`].
    #[serde(default)]
    pub return_abi: String,
    /// Explicit owned direct result or Result Ok owner (Struct::ffi_name).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub return_handle: String,
    /// For generic structs: the generic wrapper source registered for
    /// monomorphization. Empty otherwise.
    #[serde(default)]
    pub generic_wrapper: String,
    /// For generic structs: the name of [`Method::generic_wrapper`], the
    /// [`GenericWrapper::name`] a consumer registers and monomorphizes it
    /// under — `<ffi_name>_<method>`, module-qualified like every other name
    /// of the struct (#462). Empty — and then omitted — otherwise. Additive
    /// within schema 0.6.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub generic_wrapper_name: String,
    /// `#[cfg(...)]` predicate on the method that the scan could not decide
    /// (see [`Function::cfg`]); empty — and then omitted — when there is
    /// none. A wrapper crate generated from a leniently evaluated scan refuses
    /// such a method with [`skip_reason::CFG_UNDECIDED`], as it refuses an
    /// item (#307 review).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cfg: String,
    /// Whether the method carries `#[classmethod]` (#424). [`Method::is_static`]
    /// is true for it too — neither takes a `self` receiver — but Python's call
    /// passes the class as the first argument, so a Python-host binding drops
    /// that argument rather than requiring it from Julia. Additive within
    /// schema 0.6.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_classmethod: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Struct {
    pub name: String,
    /// The stem every generated symbol of the struct hangs off
    /// (`crate::codegen::symbol_stem`, schema 7, #300): `name` at the crate
    /// root, module-qualified otherwise (`a::C` -> `a__C`). The destructor is
    /// `<ffi_name>_free`, the accessors `<ffi_name>_get_<field>` /
    /// `<ffi_name>_set_<field>`, the clone `<ffi_name>_clone`, the shared
    /// string buffer `<ffi_name>_RustCallOwnedString` /
    /// `<ffi_name>_free_rust_string`, and a method's symbol
    /// `rustcall_<ffi_name>_<method>` with its per-method buffer
    /// `<ffi_name>_<method>_RustCallOwnedString` (crate flavour).
    #[serde(default)]
    pub ffi_name: String,
    pub attribute: Attribute,
    /// Visibility as written: `"pub"`, `"pub(crate)"`, `"pub(super)"`,
    /// `"pub(in path)"`, or `""` for a private item. Only a `pub` item can be
    /// called from a wrapper crate compiled outside the scanned crate (#275).
    #[serde(default)]
    pub vis: String,
    /// Why this item cannot be wrapped, from the [`skip_reason`] vocabulary;
    /// empty when it can (#275). Always empty for `#[julia]` items, which are
    /// only reported when they are wrapped.
    #[serde(default)]
    pub skip_reason: String,
    /// The name the item is exposed under in Python (`#[pyo3(name = "...")]`),
    /// empty when it is the Rust name or the item is not a PyO3 one (#275).
    #[serde(default)]
    pub python_name: String,
    /// The Python attribute path of a **declarative** PyO3 module class
    /// (`#[pymodule] mod outer { ... }`, #424), below the imported module:
    /// empty for a direct class (`module.Point`) and for every function-form
    /// crate, `["inner"]` for one in a nested module
    /// (`module.inner.Point`). See [`Function::python_path`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub python_path: Vec<String>,
    /// Base type named by `#[pyclass(extends = ...)]`; empty for ordinary
    /// classes and non-PyO3 structs. This selects a Python-owned handle.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub pyo3_extends: String,
    /// Object-shape flags from `#[pyclass(...)]` (`subclass`, `dict`,
    /// `weakref`). They are data for the wrapper, not inferred from docs.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pyo3_options: Vec<String>,
    /// Whether this wrapper stores a Python object rather than a boxed Rust
    /// `Self`. Set before wrapper generation filters unsupported methods;
    /// consumers use it for image pinning and finalizer liveness.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub python_owned_handle: bool,

    /// `#[cfg(...)]` predicate of the struct item, see [`Function::cfg`].
    #[serde(default)]
    pub cfg: String,
    /// Crate features the predicate depends on, see [`Function::cfg_features`].
    #[serde(default)]
    pub cfg_features: Vec<String>,
    #[serde(default)]
    pub type_params: Vec<TypeParam>,
    #[serde(default)]
    pub fields: Vec<Field>,
    #[serde(default)]
    pub methods: Vec<Method>,
    /// Other derives seen alongside `JuliaStruct` (e.g. `Clone`).
    #[serde(default)]
    pub derives: Vec<String>,
    /// Whether a `<Struct>_clone` wrapper was generated.
    pub has_clone: bool,
    /// Whether the `<Struct>_RustCallOwnedString` / `<Struct>_free_rust_string`
    /// helpers were generated (inline mode).
    pub has_owned_string_helper: bool,
    /// Whether the `<Struct>_RustCallBorrowedString` helper was generated (inline mode).
    pub has_borrowed_string_helper: bool,
    /// Source of the struct and its impl blocks (generic structs only), used as
    /// context for runtime monomorphization.
    #[serde(default)]
    pub context_source: String,
    /// Generic accessor / free wrappers registered for monomorphization
    /// (generic structs only).
    #[serde(default)]
    pub generic_wrappers: Vec<GenericWrapper>,
    pub line: usize,
    /// Enclosing inline modules of the struct (see [`Function::module_path`]).
    #[serde(default)]
    pub module_path: Vec<String>,
    /// External Rust spelling; canonical identity remains module_path + name.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub callable_path: Vec<String>,
}

/// A generic wrapper of a generic inline struct. In inline mode the wrapper is
/// also emitted (non-exported) into the expanded source next to the struct so
/// that `specialize` can instantiate it in place with all module-scoped names
/// available.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GenericWrapper {
    pub name: String,
    pub source: String,
    /// Type parameter names as declared by the wrapper, in the order of the
    /// struct's own parameters (an `impl<U> Wrapper<U>` wrapper lists `U` where
    /// the struct declares `T`), followed by method-level parameters.
    #[serde(default)]
    pub type_params: Vec<String>,
}

/// `` `a::C` (line 3) `` — how [`Manifest::symbol_owners`] names an item.
fn symbol_owner(path: &[String], name: &str, line: usize) -> String {
    let mut segments = path.to_vec();
    segments.push(name.to_string());
    format!("`{}` (line {line})", segments.join("::"))
}

impl Function {
    /// Every name this `#[julia]` function's generated code defines — its
    /// wrapper, the reader of that wrapper's panic channel, the slot the
    /// reader drains and, when it returns a string, the buffer type and its
    /// release function — with the owner label of [`Manifest::symbol_owners`].
    /// Empty when it defines none (a PyO3 item, an unexported or generic one,
    /// an undecided `#[cfg]`).
    ///
    /// The panic reader is as much an export as the wrapper itself
    /// (`crate::codegen::panic_channel` emits it `#[no_mangle]` next to it),
    /// so a crate-root `#[julia] fn a__run_take_panic` next to `a::run` is a
    /// duplicate symbol even though the two wrappers differ (#338). Only a
    /// wrapper RustCall generates has one: a plain `#[no_mangle] extern "C"`
    /// function is reported so Julia can register its return type, is
    /// exported under its own name, and adds nothing — a hand-written
    /// `release` / `release_take_panic` pair is two unrelated exports, not a
    /// collision.
    pub fn claims(&self) -> Vec<(crate::claims::Claim, String)> {
        if self.attribute.is_pyo3_scan() {
            return Vec::new();
        }
        let who = symbol_owner(&self.module_path, &self.name, self.line);
        crate::claims::function_claims(self, crate::claims::Policy::JULIA)
            .into_iter()
            .map(|claim| (claim, who.clone()))
            .collect()
    }
}

impl Struct {
    /// The exported symbols this `#[julia]` struct claims — `free`, the field
    /// accessors, the method wrappers, the panic-channel reader every one of
    /// those wrappers exports next to itself, and the release functions of the
    /// owned-string buffers they use — with the owner label of
    /// [`Manifest::symbol_owners`].
    ///
    /// A buffer's release function is claimed once however many items share
    /// it: an inline method wrapped next to its struct shares the struct's
    /// (`string_owner == ffi_name`), one wrapped at a `#[julia] impl` block in
    /// another module declares its own (#342).
    pub fn claims(&self) -> Vec<(crate::claims::Claim, String)> {
        if self.attribute.is_pyo3_scan() {
            return Vec::new();
        }
        let who = symbol_owner(&self.module_path, &self.name, self.line);
        crate::claims::struct_claims(self, crate::claims::Policy::JULIA)
            .into_iter()
            .map(|claim| (claim, who.clone()))
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    /// See [`SCHEMA_VERSION`]: the `MAJOR.MINOR` of the producing release.
    pub schema_version: String,
    pub mode: Mode,
    #[serde(default)]
    pub functions: Vec<Function>,
    #[serde(default)]
    pub structs: Vec<Struct>,
}

impl Manifest {
    pub fn new(mode: Mode) -> Self {
        Manifest {
            schema_version: SCHEMA_VERSION.to_string(),
            mode,
            functions: Vec::new(),
            structs: Vec::new(),
        }
    }

    /// Merge another manifest (e.g. from a second source file) into this one.
    pub fn merge(&mut self, other: Manifest) {
        self.functions.extend(other.functions);
        self.structs.extend(other.structs);
    }

    /// Sort entries so output is deterministic regardless of file order.
    pub fn sort(&mut self) {
        self.functions.sort_by(|a, b| {
            a.module_path
                .cmp(&b.module_path)
                .then(a.name.cmp(&b.name))
                .then(a.line.cmp(&b.line))
        });
        self.structs.sort_by(|a, b| {
            a.module_path
                .cmp(&b.module_path)
                .then(a.name.cmp(&b.name))
                .then(a.line.cmp(&b.line))
        });
    }

    /// Every exported symbol a `#[julia]` item of this manifest claims, with
    /// the item that claims it (`module::name`, line) — the input of the
    /// crate-wide duplicate check (#300).
    ///
    /// The scheme keeps items in different modules apart by construction, so
    /// what this catches is a coincidence it cannot exclude: two file modules
    /// (which are transparent to the scheme) both defining `#[julia] fn run`,
    /// or a crate-root `fn a__run` next to `a::run`. Items whose `#[cfg]` the
    /// scan could not decide are left out — two variants of one function under
    /// mutually exclusive predicates are the normal shape of a portable crate,
    /// not a clash. PyO3-scanned items are not listed either: the scan marks
    /// their clashes with a `skip_reason` (`crate::pyo3`).
    pub fn symbol_owners(&self) -> Vec<(String, String)> {
        self.claim_owners()
            .into_iter()
            .filter(|(claim, _)| claim.exported)
            .map(|(claim, who)| (claim.name, who))
            .collect()
    }

    /// The same, widened to every name the generated code defines: the
    /// exported ones plus the module-private panic slots and helper types.
    /// Two generated items wanting one private name is a duplicate definition
    /// rustc reports inside generated code, which is exactly what this
    /// machinery exists to pre-empt (#338).
    pub fn claim_owners(&self) -> Vec<(crate::claims::Claim, String)> {
        let mut out = Vec::new();
        for f in &self.functions {
            out.extend(f.claims());
        }
        for s in &self.structs {
            out.extend(s.claims());
        }
        out
    }

    /// Symbols [`Manifest::symbol_owners`] lists twice, as
    /// `(symbol, first owner, second owner)` in the order they were claimed.
    ///
    /// The crate scan claims incrementally as it walks files, so it reports a
    /// duplicate itself (`crate::extract::CrateScan`). Inline expansion builds
    /// one manifest for one block and asks this instead, so a `rust"""` block
    /// whose generated symbols collide fails with a `compile_error!` naming
    /// both items rather than with rustc's duplicate-symbol diagnostic
    /// pointing into generated code (#342 review).
    pub fn duplicate_symbols(&self) -> Vec<(String, String, String)> {
        self.duplicate_claims()
            .into_iter()
            .filter(|(claim, _, _)| claim.exported)
            .map(|(claim, first, second)| (claim.name, first, second))
            .collect()
    }

    /// The same over every generated name, exported or not, so a caller can
    /// tell a reader which kind of clash it is looking at: a `#[no_mangle]`
    /// symbol the `cdylib` cannot export twice, or an internal item — a panic
    /// slot, a string buffer type — the crate cannot define twice (#338).
    pub fn duplicate_claims(&self) -> Vec<(crate::claims::Claim, String, String)> {
        let mut seen: Vec<(crate::claims::Claim, String)> = Vec::new();
        let mut out = Vec::new();
        for (claim, who) in self.claim_owners() {
            // Same name is not enough: an exported symbol is crate-global,
            // while a private item has to be unique only in its own module
            // and its own Rust namespace (#338 review).
            match seen.iter().find(|(c, _)| c.clashes_with(&claim)) {
                Some((_, first)) => out.push((claim, first.clone(), who)),
                None => seen.push((claim, who)),
            }
        }
        out
    }

    pub fn to_toml(&self) -> Result<String, toml::ser::Error> {
        toml::to_string(self)
    }

    pub fn from_toml(s: &str) -> Result<Manifest, toml::de::Error> {
        toml::from_str(s)
    }
}
