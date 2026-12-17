# LoadPolicy record, named per-door constructors, and policy accessors.
# Included by src/loading/loadpolicy.jl into RustCall (issue #277).

"""
    SYMBOL_VISIBILITY_RULE

Prose statement of the rule Phase B should apply when choosing `RTLD_GLOBAL`
over `RTLD_LOCAL`.  Kept as data so the tests and the docs quote one text.

The rule: a library is loaded `RTLD_GLOBAL` **only** when other libraries
loaded later must resolve undefined symbols against it.  **No artifact RustCall
loads is in that category, so every policy is `RTLD_LOCAL | RTLD_NOW`** (#277
Phase B2).

Why the category is empty:

* Nothing in `src/` writes a `ccall((:name, "lib"), ...)`. Every call goes
  through a pointer obtained from `Libdl.dlsym` **on a specific handle**, and
  `dlsym` on a handle works identically whether the image was opened LOCAL or
  GLOBAL. The cross-library fallback in `_resolve_call` iterates the handles in
  `RUST_LIBRARIES`, not the process-global namespace, so it keeps working too.
* Every artifact RustCall builds is a self-contained `cdylib`. Under `RTLD_NOW`
  a genuinely unresolved symbol fails at load rather than at first call.
* The ownership helper library (`deps/rustcall_helpers`) looked like the one
  exception and is not: every user reaches it through `RUST_HELPERS_LIB[]` plus
  `dlsym`, and no artifact links against it.
* PyO3 crates look like an exception and are not: their `Py_*` symbols resolve
  against libpython, which PythonCall has already loaded globally. RustCall's
  own flag does not affect that.

What `RTLD_LOCAL` buys: two `rust\"\"\"` blocks that both export `f` no longer
shadow one another in the process-global namespace, so which one a call reaches
stops depending on load order (#250).

Before B2 the rule was exactly inverted — leaf artifacts were mostly
`RTLD_GLOBAL` and the helper library was `RTLD_LOCAL` — and the split among
inline blocks ran along the dependency axis: no `// cargo-deps:` meant
`RTLD_LOCAL`, `// cargo-deps:` meant `RTLD_GLOBAL`, for the same construct.

(`RUSTCALL_DLOPEN_GLOBAL=1` restored the old process-global behaviour through
v0.4.x and is ignored since v0.5, #417.)
"""
const SYMBOL_VISIBILITY_RULE = """
RTLD_GLOBAL is for libraries whose symbols other libraries resolve against; \
no artifact RustCall loads is one, because every call goes through dlsym on a \
specific handle, so every artifact is RTLD_LOCAL.\
"""

"""
    LoadPolicy

One explicit record of the load/compile policy for a single compiled artifact.

Construct one through a named constructor (see `inline_rustc_policy`,
`inline_cargo_policy`, `crate_direct_policy`, `helper_library_policy`, and the rest of
`ALL_LOAD_POLICIES`) rather than calling this constructor directly, so that
every front door keeps a name.

# Fields

- `name::String` — the front door this policy describes, for diagnostics.

- `dlopen_flags::UInt32` — the exact flag set handed to `Libdl.dlopen`:
  `RTLD_LOCAL | RTLD_NOW` for every named policy.

- `global_symbols::Bool` — whether the flag set includes `RTLD_GLOBAL`, i.e.
  whether this artifact publishes its symbols into the process-global
  namespace.  See `SYMBOL_VISIBILITY_RULE` for when that is legitimate.

- `panic_strategy::Symbol` — the panic strategy the artifact is *compiled*
  with, one of:
    * `:unwind` — RustCall pins unwinding: `-C panic=unwind` on the `rustc`
      command line (`rustc_panic_flags`), `panic = "unwind"` in a generated
      `[profile.release]` (`cargo_profile_panic_line`) and
      `CARGO_PROFILE_<PROFILE>_PANIC=unwind` in Cargo's environment, so an
      inherited `CARGO_PROFILE_RELEASE_PANIC=abort` cannot turn it into an
      aborting build.  Every door RustCall builds itself carries this value;
    * `:crate_profile` — RustCall does **not** control the build: Cargo runs in
      the *user's* crate, so the effective profile (the crate's own
      `[profile.release]`, a workspace profile, `.cargo/config.toml`, or
      `CARGO_PROFILE_RELEASE_PANIC`) decides, and `panic = "abort"` there is
      honoured, hence a separate value rather than a guess;
    * `:abort` — `-C panic=abort`; the keyword constructor's default, which no
      named policy uses any more (the direct-`rustc` path aborted until #244);
    * `:cargo_default` — Cargo drives the build and RustCall pins nothing, so
      Cargo's default for the profile applies, subject to
      `CARGO_PROFILE_<PROFILE>_PANIC` from the environment.  No named policy
      uses it any more; `effective_panic_strategy` resolves it.

- `boundary_catches_panics::Bool` — whether the generated `extern "C"` wrapper
  wraps the user body in `std::panic::catch_unwind` and reports the panic
  through the thread-local panic channel.  `true` for every named policy
  (#244, #346).

- `registry::Symbol` — where the loaded handle is recorded:
  `:rust_libraries` (the `RUST_LIBRARIES` dict), `:module_local` (a `Ref` in
  the generated `@rust_crate` module), `:helper_slot` (`RUST_HELPERS_LIB`), or
  `:none`.

- `registry_key_kind::Symbol` — the shape of the key used with
  `:rust_libraries`: `:content_hash` (`rust_<hash>` from the inline paths),
  `:lib_basename` (unused since #278), `:crate_lib_name` (hot reload), or
  `:none`. `:irust_hash` went with `@irust` (#538).

- `registration_mode::Symbol` — what `load_artifact!` does when the name is
  already registered: `:replace` (install the new image and retire the old
  one) or `:insert_only` (keep the existing entry and its function-pointer
  cache, and hand the loser the incumbent image; `generics_policy`).

- `sets_current_lib::Bool` — whether the site also moves `CURRENT_LIB[]`.

- `finalizer_frees::Bool` — whether objects produced by this artifact free
  their Rust allocation in their finalizer.  `true` for inline `#[julia]`
  structs (since #277 Phase B4) and `@rust_crate` structs alike (#249);
  `false` for the generics policy.

- `call_sites::Vector{String}` — the sites this policy was written to subsume
  (#277).  Kept as a record of that inventory; its `file:line` references
  date from it and are not maintained.

- `issues::Vector{Int}` — the issues behind this policy's decisions.

- `notes::String` — free-form description of the policy.
"""
struct LoadPolicy
    name::String
    dlopen_flags::UInt32
    global_symbols::Bool
    panic_strategy::Symbol
    cargo_profile::Symbol
    boundary_catches_panics::Bool
    registry::Symbol
    registry_key_kind::Symbol
    registration_mode::Symbol
    sets_current_lib::Bool
    finalizer_frees::Bool
    call_sites::Vector{String}
    issues::Vector{Int}
    notes::String
end

const _VALID_PANIC_STRATEGIES = (:abort, :unwind, :cargo_default, :crate_profile)
const _VALID_REGISTRIES = (:rust_libraries, :module_local, :helper_slot, :none)
const _VALID_KEY_KINDS = (:content_hash, :lib_basename, :crate_lib_name, :none)
const _VALID_REGISTRATION_MODES = (:replace, :insert_only)

abstract type AbstractPanicStrategy end
struct _AbortPanic <: AbstractPanicStrategy end
struct _UnwindPanic <: AbstractPanicStrategy end
struct _CargoDefaultPanic <: AbstractPanicStrategy end
struct _CrateProfilePanic <: AbstractPanicStrategy end

function _panic_strategy(s::Symbol)::AbstractPanicStrategy
    s === :abort && return _AbortPanic()
    s === :unwind && return _UnwindPanic()
    s === :cargo_default && return _CargoDefaultPanic()
    s === :crate_profile && return _CrateProfilePanic()
    throw(ArgumentError("invalid panic_strategy $(s); expected one of $(_VALID_PANIC_STRATEGIES)"))
end

_panic_strategy(policy::LoadPolicy) = _panic_strategy(policy.panic_strategy)

_panic_strategy_symbol(::_AbortPanic) = :abort
_panic_strategy_symbol(::_UnwindPanic) = :unwind
_panic_strategy_symbol(::_CargoDefaultPanic) = :cargo_default
_panic_strategy_symbol(::_CrateProfilePanic) = :crate_profile

abstract type AbstractArtifactRegistry end
struct _RustLibrariesRegistry <: AbstractArtifactRegistry end
struct _ModuleLocalRegistry <: AbstractArtifactRegistry end
struct _HelperSlotRegistry <: AbstractArtifactRegistry end
struct _NoRegistry <: AbstractArtifactRegistry end

function _artifact_registry(r::Symbol)::AbstractArtifactRegistry
    r === :rust_libraries && return _RustLibrariesRegistry()
    r === :module_local && return _ModuleLocalRegistry()
    r === :helper_slot && return _HelperSlotRegistry()
    r === :none && return _NoRegistry()
    throw(ArgumentError("invalid registry $(r); expected one of $(_VALID_REGISTRIES)"))
end

_artifact_registry(policy::LoadPolicy) = _artifact_registry(policy.registry)

_registers_in_rust_libraries(::_RustLibrariesRegistry) = true
_registers_in_rust_libraries(::AbstractArtifactRegistry) = false

_validate_registry_key_kind(::_RustLibrariesRegistry, ::Symbol) = nothing
function _validate_registry_key_kind(::AbstractArtifactRegistry, key_kind::Symbol)
    key_kind === :none ||
        throw(ArgumentError("registry_key_kind must be :none unless registry is :rust_libraries"))
    return nothing
end

abstract type AbstractRegistrationMode end
struct _ReplaceMode <: AbstractRegistrationMode end
struct _InsertOnlyMode <: AbstractRegistrationMode end

function _registration_mode(m::Symbol)::AbstractRegistrationMode
    m === :replace && return _ReplaceMode()
    m === :insert_only && return _InsertOnlyMode()
    throw(ArgumentError("invalid registration_mode $(m); expected one of $(_VALID_REGISTRATION_MODES)"))
end

_registration_mode(policy::LoadPolicy) = _registration_mode(policy.registration_mode)

"""
    LoadPolicy(name; kwargs...) -> LoadPolicy

Keyword constructor. The defaults are `RTLD_LOCAL | RTLD_NOW`, `panic=abort`
with no `catch_unwind` boundary, registration in `RUST_LIBRARIES` under a
content hash replacing any previous entry, `CURRENT_LIB` untouched, and
finalizers that free.

Every named constructor below states its own values; none keeps the `:abort`
default (every door RustCall builds is pinned to `:unwind`, #244).
"""
function LoadPolicy(name::AbstractString;
                    dlopen_flags::Integer = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
                    panic_strategy::Symbol = :abort,
                    cargo_profile::Symbol = :release,
                    boundary_catches_panics::Bool = false,
                    registry::Symbol = :rust_libraries,
                    registry_key_kind::Symbol = :content_hash,
                    registration_mode::Symbol = :replace,
                    sets_current_lib::Bool = false,
                    finalizer_frees::Bool = true,
                    call_sites::AbstractVector{<:AbstractString} = String[],
                    issues::AbstractVector{<:Integer} = Int[],
                    notes::AbstractString = "")
    _panic_strategy(panic_strategy)
    reg = _artifact_registry(registry)
    registry_key_kind in _VALID_KEY_KINDS ||
        throw(ArgumentError("invalid registry_key_kind $(registry_key_kind); expected one of $(_VALID_KEY_KINDS)"))
    _registration_mode(registration_mode)
    _validate_registry_key_kind(reg, registry_key_kind)
    flags = UInt32(dlopen_flags)
    return LoadPolicy(String(name), flags,
                      (flags & UInt32(Libdl.RTLD_GLOBAL)) != 0,
                      panic_strategy, cargo_profile, boundary_catches_panics,
                      registry, registry_key_kind, registration_mode, sets_current_lib,
                      finalizer_frees,
                      String[String(s) for s in call_sites],
                      Int[Int(i) for i in issues],
                      String(notes))
end

# ---------------------------------------------------------------------------
# Named constructors: one per front door.
# ---------------------------------------------------------------------------

"""
    inline_rustc_policy() -> LoadPolicy

Inline `rust\"\"\"...\"\"\"` block with **no** `// cargo-deps:`, compiled straight by
`rustc`, on both cache states (a disk-cache hit and a fresh compile).  Compiled
with `-C panic=unwind` (`rustc_panic_flags`, `src/build/compiler.jl`) behind the
generated `catch_unwind` boundary, and loaded `RTLD_LOCAL | RTLD_NOW`.

Until #277 Phase B2 this door was `RTLD_LOCAL` while `inline_cargo_policy` —
the same `rust\"\"\"` construct declaring `// cargo-deps:` — was `RTLD_GLOBAL`
(#250); until #244 this one aborted on a panic and that one did not.  The two
doors now agree on every decision.
"""
inline_rustc_policy() = LoadPolicy("inline-rustc";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :unwind,
    boundary_catches_panics = true,
    registry = :rust_libraries,
    registry_key_kind = :content_hash,
    registration_mode = :replace,
    sets_current_lib = true,
    finalizer_frees = true,
    call_sites = ["src/artifacts/cache.jl:270", "src/macros/ruststr.jl:251",
                  "src/macros/ruststr.jl:284", "src/macros/ruststr.jl:291",
                  "src/build/compiler.jl:381", "src/ffi/structs.jl:282-285"],
    issues = [244, 249, 250],
    notes = "RTLD_LOCAL on both cache states, as every policy is since B2; " *
            "inline #[julia] struct finalizers free, as crate ones always " *
            "have (B4).")

"""
    inline_cargo_policy() -> LoadPolicy

Inline `rust\"\"\"...\"\"\"` block carrying `// cargo-deps:`, built through a
generated Cargo project.

Covers both cache states (a Cargo cache hit and a fresh build), both loaded
`RTLD_LOCAL | RTLD_NOW` like `inline_rustc_policy`.

The strategy is pinned to `:unwind`: the generated `Cargo.toml` writes
`panic = "unwind"` into `[profile.release]` (`cargo_profile_panic_line`,
`src/build/cargoproject.jl`) and `build_cargo_project` passes
`CARGO_PROFILE_<PROFILE>_PANIC=unwind` to Cargo (`src/build/cargobuild.jl`), so an
inherited `CARGO_PROFILE_RELEASE_PANIC=abort` cannot produce an artifact whose
`catch_unwind` boundary never fires (#244).
"""
inline_cargo_policy() = LoadPolicy("inline-cargo";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :unwind,
    cargo_profile = :release,
    boundary_catches_panics = true,
    registry = :rust_libraries,
    registry_key_kind = :content_hash,
    sets_current_lib = true,
    finalizer_frees = true,
    call_sites = ["src/macros/ruststr.jl:386", "src/macros/ruststr.jl:389",
                  "src/macros/ruststr.jl:409", "src/macros/ruststr.jl:419",
                  "src/macros/ruststr.jl:426", "src/build/cargobuild.jl:25-67",
                  "src/build/cargoproject.jl:126-128"],
    issues = [244, 250],
    notes = "Pinned to unwind in the generated manifest and in Cargo's " *
            "environment, like the direct rustc path; RTLD_LOCAL since B2.")

"""
    crate_direct_policy() -> LoadPolicy

`@rust_crate` for a crate that already declares `crate-type = ["cdylib"]`, so
RustCall builds it in place: `build_crate_directly` points a `CargoProject` at
`info.path` and runs Cargo there.  The Cargo root is then the **user's**
manifest, so their `[profile.release] panic = "abort"`, a workspace profile,
`.cargo/config.toml` or `CARGO_PROFILE_RELEASE_PANIC` all decide — hence
`:crate_profile`, which `effective_panic_strategy` deliberately leaves
unresolved.  The generated `#[julia]` boundary catches an unwinding panic; a
crate that pins `panic = "abort"` itself aborts on one, which is the user's
decision (`docs/src/panics.md`).

Loading and ownership are shared with `crate_wrapper_policy`.  The generated
module still keeps its own generation record — that is how its wrappers reach
the handle without a registry lookup per call — but the handle is
*published through `load_artifact!`* since #277 Phase B5, so it appears in
`RUST_LIBRARIES` under `crate_library_name(info)` and `unload_library` can see
it.  The module also captures the artifact's liveness flag, which is what makes
its struct finalizers safe against an unload (#249).
"""
crate_direct_policy() = LoadPolicy("rust-crate-direct";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :crate_profile,
    cargo_profile = :release,
    boundary_catches_panics = true,
    registry = :rust_libraries,
    registry_key_kind = :crate_lib_name,
    sets_current_lib = false,
    finalizer_frees = true,
    call_sites = ["src/crate_bindings/crate_bindings.jl:344", "src/crate_bindings/crate_bindings.jl:550",
                  "src/crate_bindings/crate_bindings.jl:852", "src/crate_bindings/crate_bindings.jl:914-925",
                  "src/crate_bindings/crate_bindings.jl:1360"],
    issues = [244, 249, 250],
    notes = "Cargo runs with the user's manifest as the root, so the panic " *
            "strategy is whatever their effective profile says; the generated " *
            "boundary catches regardless.")

"""
    crate_wrapper_policy() -> LoadPolicy

`@rust_crate` for a crate without `cdylib`, where RustCall generates a wrapper
crate around it and builds *that*.  The Cargo root is then RustCall's own
generated manifest, whose `[profile.release]` pins `panic = "unwind"`
(`cargo_profile_panic_line`, in `src/crate_bindings/crate_bindings.jl` and for the PyO3
wrapper in `src/pyo3/pyo3.jl`), and Cargo's environment pins it too — so this door
is `:unwind`, like `inline_cargo_policy`.

The two `@rust_crate` build paths therefore differ only in who decides the
panic strategy, chosen by `crate_has_cdylib` (#244).  Everything else —
`RTLD_LOCAL | RTLD_NOW`, registration under `crate_library_name`, freeing
finalizers — matches `crate_direct_policy`.
"""
crate_wrapper_policy() = LoadPolicy("rust-crate-wrapper";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :unwind,
    cargo_profile = :release,
    boundary_catches_panics = true,
    registry = :rust_libraries,
    registry_key_kind = :crate_lib_name,
    sets_current_lib = false,
    finalizer_frees = true,
    call_sites = ["src/crate_bindings/crate_bindings.jl:266-269", "src/crate_bindings/crate_bindings.jl:344",
                  "src/crate_bindings/crate_bindings.jl:550", "src/crate_bindings/crate_bindings.jl:854-868",
                  "src/crate_bindings/crate_bindings.jl:1360"],
    issues = [244, 249, 250],
    notes = "RustCall's generated wrapper manifest is the Cargo root and pins " *
            "panic = \"unwind\", while the direct-cdylib path takes the " *
            "user's profile.")

"""
    helper_library_policy() -> LoadPolicy

The ownership helper library `deps/rustcall_helpers` — `deps/rust_helpers`
through v0.3.x (#387) — loaded by `load_rust_helpers_lib` and
`try_load_rust_helpers` (`src/ffi/memory.jl`) into `RUST_HELPERS_LIB`, and
registered under the name `rustcall_helpers`.

It looked like the one library other artifacts could legitimately need to
resolve symbols against, and is not: every user goes through
`RUST_HELPERS_LIB[]` plus `dlsym` (`src/ffi/memory.jl`), and no artifact links
against it, so nothing would resolve anything against it even if it were
`RTLD_GLOBAL`.  `SYMBOL_VISIBILITY_RULE`'s "provides symbols to other
artifacts" category is therefore empty, and this policy stays `RTLD_LOCAL`
(#277 Phase B2).

Panic strategy is `:unwind`, and pinned twice over: `deps/rustcall_helpers/Cargo.toml`
declares `[profile.release] panic = "unwind"`, and `build_native_product`
(`deps/build.jl`) passes `CARGO_PROFILE_RELEASE_PANIC=unwind` to Cargo, so an
inherited `CARGO_PROFILE_RELEASE_PANIC=abort` cannot decide it either (#244).
No `catch_unwind` boundary contains this library, so an aborting build would
take the Julia process with it; `effective_panic_strategy` resolves the value.
"""
helper_library_policy() = LoadPolicy("helper-library";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :unwind,
    cargo_profile = :release,
    boundary_catches_panics = true,
    registry = :helper_slot,
    registry_key_kind = :none,
    sets_current_lib = false,
    finalizer_frees = true,
    call_sites = ["src/ffi/memory.jl (load_rust_helpers_lib)",
                  "src/ffi/memory.jl (try_load_rust_helpers)",
                  "deps/build.jl (build_native_product)",
                  "deps/rustcall_helpers/Cargo.toml"],
    issues = [244, 250],
    notes = "Every user reaches it through RUST_HELPERS_LIB[] and dlsym and " *
            "nothing links against it, so RTLD_LOCAL is right after all " *
            "(B2); its panic strategy is pinned by both its own manifest and " *
            "the environment deps/build.jl passes to Cargo, so no inherited " *
            "CARGO_PROFILE_RELEASE_PANIC can turn it into an aborting build.")

"""
    generics_policy() -> LoadPolicy

Monomorphized generic instantiation, registered under
`rust_generic_<artifact_short_id>` and never touching `CURRENT_LIB`.

The key used to be `basename(lib_path)`. `_unique_source_name`
(`src/build/compiler.jl`) returns the fixed base name `rust_code` whenever debug mode
is off, so every instantiation compiled into its own temp directory yielded the
same `librust_code` basename and they all collided on one `RUST_LIBRARIES`
entry. Since #278 Phase B the key is the artifact identity of the
instantiation (`_monomorphization_id`), so distinct instantiations are distinct
entries.

Registration mode stays `:insert_only`: the entry is written only
`if !haskey(RUST_LIBRARIES, lib_name)`. With a content key a second write would
be the same library anyway, and replacing the entry would swap the live handle
and throw away the accumulated function-pointer cache.
"""
generics_policy() = LoadPolicy("generics-monomorphization";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :unwind,
    boundary_catches_panics = true,
    registry = :rust_libraries,
    registry_key_kind = :content_hash,
    registration_mode = :insert_only,
    sets_current_lib = false,
    finalizer_frees = false,
    call_sites = ["src/macros/generics.jl (monomorphize_function)"],
    issues = [247, 250],
    notes = "Keyed by the monomorphization artifact identity since #278; " *
            "written only when absent, unlike every other RUST_LIBRARIES writer.")

"""
    hot_reload_policy() -> LoadPolicy

Hot reload of a `@rust_crate` crate (`_reload_library_once` in
`src/loading/hot_reload.jl`). Rebuild first, swap last (#255): the environment check,
the rescan, the build and the `dlopen` of a fresh generation copy all complete
outside `REGISTRY_LOCK` and before the previous image is touched, so any
failure leaves the previous entry in place (#473). The swap is one
`load_artifact!` with `registration_mode = :replace`, which **retires** the
previous image rather than closing it: a call in flight finishes in it and its
objects keep their own destructor (#277).

Like `crate_direct_policy`, the panic strategy is `:crate_profile`: `rebuild_crate`
builds the user's crate as its own Cargo root, exactly as `build_crate_directly`
does, so their profile decides.
"""
hot_reload_policy() = LoadPolicy("hot-reload";
    dlopen_flags = Libdl.RTLD_LOCAL | Libdl.RTLD_NOW,
    panic_strategy = :crate_profile,
    boundary_catches_panics = true,
    registry = :rust_libraries,
    registry_key_kind = :crate_lib_name,
    registration_mode = :replace,
    sets_current_lib = false,
    finalizer_frees = true,
    call_sites = ["src/loading/hot_reload.jl (_reload_library_once)"],
    issues = [244, 250, 255, 277, 473, 474],
    notes = "Rebuild first, swap last: every step that can fail runs before the " *
            "swap, and the swap retires the previous image instead of closing it.")

"""
    ALL_LOAD_POLICIES

Every named policy, in the order the inventory in the #277 PR body lists them
(the `llvm-ir` policy that inventory also listed went with the LLVM IR path,
#265). Used by `test/test_loadpolicy.jl` to pin down the current divergences.
"""
const ALL_LOAD_POLICIES = (
    inline_rustc_policy,
    inline_cargo_policy,
    crate_direct_policy,
    crate_wrapper_policy,
    helper_library_policy,
    generics_policy,
    hot_reload_policy,
)

# ---------------------------------------------------------------------------
# Accessors — what the call sites ask instead of open-coding a decision.
# ---------------------------------------------------------------------------

"""
    dlopen_flags(policy::LoadPolicy) -> UInt32

The flag set to hand to `Libdl.dlopen`: `policy.dlopen_flags`, which is
`RTLD_LOCAL | RTLD_NOW` for every policy since #277 Phase B2
(`SYMBOL_VISIBILITY_RULE`). Nothing overrides it: the `RUSTCALL_DLOPEN_GLOBAL`
escape hatch of #250 lasted one minor release and was removed in v0.5 (#417).
On Windows `LoadLibrary` has no LOCAL/GLOBAL distinction, so the flag changes
nothing there.
"""
dlopen_flags(policy::LoadPolicy) = policy.dlopen_flags

"""
    uses_global_symbols(policy::LoadPolicy) -> Bool

Whether this policy publishes the artifact's symbols process-globally:
`false` for every policy since #277 Phase B2 (`SYMBOL_VISIBILITY_RULE`).
"""
uses_global_symbols(policy::LoadPolicy) = policy.global_symbols

"""
    rustc_panic_flags(policy::LoadPolicy) -> Vector{String}

The `rustc` arguments implied by the policy's panic strategy: `["-C",
"panic=abort"]` for `:abort`, `["-C", "panic=unwind"]` for `:unwind`, and
`missing` for `:cargo_default` and `:crate_profile`, where Cargo drives the
build and RustCall does not invoke `rustc` itself.

`:unwind` is passed explicitly rather than left to rustc's default so that the
strategy is stated at every compile site, and so that the flag list of a policy
is evidence of what was built (the panic parity test compares the two inline
doors through this function).
"""
_rustc_panic_flags(::_AbortPanic) = ["-C", "panic=abort"]
_rustc_panic_flags(::_UnwindPanic) = ["-C", "panic=unwind"]
_rustc_panic_flags(::Union{_CargoDefaultPanic, _CrateProfilePanic}) = missing

rustc_panic_flags(policy::LoadPolicy) = _rustc_panic_flags(_panic_strategy(policy))

"""
    cargo_profile_panic_line(policy::LoadPolicy) -> Union{String, Nothing}

The line the generated `[profile.release]` section needs to honour the policy's
panic strategy, or `nothing` when the Cargo default already matches.  The
generated inline-block and `@rust_crate` wrapper manifests write this line.

`:unwind` and `:abort` are both **pinned**, so both produce a line.  Writing
`panic = "unwind"` explicitly even though it is Cargo's release default is the
point: without it, `CARGO_PROFILE_RELEASE_PANIC=abort` in the caller's
environment silently produces a library whose `catch_unwind` boundary can never
fire, and the same source aborts the Julia session instead of raising
`RustPanicError` (#244).  A manifest key beats the environment variable.

Returns `nothing` for `:cargo_default` — "whatever Cargo decides" is by
definition not a line to write, and no RustCall-owned door carries that value
any more.

Returns `missing` for `:crate_profile`: RustCall generates no `Cargo.toml` for
those doors — the manifest is the user's — so there is no line for it to write.
A crate that pins `panic = "abort"` itself aborts on a panic, which is the
user's decision and is documented as such.
"""
_cargo_profile_panic_line(::_AbortPanic) = "panic = \"abort\""
_cargo_profile_panic_line(::_UnwindPanic) = "panic = \"unwind\""
_cargo_profile_panic_line(::_CargoDefaultPanic) = nothing
_cargo_profile_panic_line(::_CrateProfilePanic) = missing

cargo_profile_panic_line(policy::LoadPolicy) = _cargo_profile_panic_line(_panic_strategy(policy))

"""
    cargo_panic_env_var(policy::LoadPolicy) -> String

The `CARGO_PROFILE_<PROFILE>_PANIC` variable that overrides this policy's panic
strategy, derived from `policy.cargo_profile` — `CARGO_PROFILE_RELEASE_PANIC`
for every Cargo-backed door today.
"""
cargo_panic_env_var(policy::LoadPolicy) =
    "CARGO_PROFILE_$(uppercase(String(policy.cargo_profile)))_PANIC"

"""
    effective_panic_strategy(policy::LoadPolicy; env = ENV) -> Symbol
    effective_panic_strategy(policy::LoadPolicy, snapshot_env) -> Symbol

Resolve `policy.panic_strategy` against the environment a build would inherit.

- `:abort` and `:unwind` are pinned by RustCall and returned unchanged.
- `:cargo_default` is resolved by reading `cargo_panic_env_var(policy)` out of
  the environment: `"abort"` gives `:abort`, `"unwind"` gives `:unwind`, and
  anything else — unset, empty, unrecognised — gives `:unwind`, Cargo's default
  for the `release` profile.  No named policy carries it any more.
- `:crate_profile` is returned unchanged: the environment is only one of the
  inputs there, and the user's manifest — which RustCall does not read for
  this — can pin `panic`.

# Which environment

**The `env = ENV` default answers for an artifact built in *this* process, and
only for that.**  A cached or reloaded artifact was built under the environment
that was live at *build* time, which may differ from the current one, so
resolving it against `ENV` can report the opposite strategy from what the `.so`
on disk actually does.  For those, the caller MUST pass the environment
captured at build time — PR #272 records it on `RustBlockSnapshot.cargo_env` as
serialized `KEY=VALUE` text, one entry per line — using the second method:

    effective_panic_strategy(policy, snapshot.cargo_env)

which accepts that text (parsed by `parse_cargo_env_snapshot`) or any
`AbstractDict`.  Never resolve a cached artifact against the live `ENV`.

The related cache-*identity* problem — two artifacts built under different
`CARGO_PROFILE_*` values sharing a key — is closed by the artifact identity
(`src/artifacts/artifact_id.jl`, #272, #278); this function models only the resolution,
not the key.
"""
_resolve_panic_strategy(strategy::AbstractPanicStrategy, ::LoadPolicy, env)::AbstractPanicStrategy =
    strategy
function _resolve_panic_strategy(::_CargoDefaultPanic, policy::LoadPolicy, env)::AbstractPanicStrategy
    raw = get(env, cargo_panic_env_var(policy), "")
    value = lowercase(strip(String(raw)))
    return value == "abort" ? _AbortPanic() : _UnwindPanic()
end

function effective_panic_strategy(policy::LoadPolicy; env = ENV)
    return _panic_strategy_symbol(_resolve_panic_strategy(_panic_strategy(policy), policy, env))
end

effective_panic_strategy(policy::LoadPolicy, snapshot_env::Union{AbstractDict, AbstractString}) =
    effective_panic_strategy(policy; env = _as_env(snapshot_env))

"""
    parse_cargo_env_snapshot(text::AbstractString) -> Dict{String, String}

Parse a serialized build-time environment snapshot — one `KEY=VALUE` per line,
the shape PR #272 stores in `RustBlockSnapshot.cargo_env` — into a dictionary
suitable as the `env` of `effective_panic_strategy`.

Blank lines and lines without `=` are skipped; the value keeps everything after
the first `=`, so `KEY=a=b` yields `"a=b"`.  Surrounding whitespace is trimmed
from the key only, since a value's whitespace can be significant.
"""
_as_env(env::AbstractDict) = env
_as_env(env::AbstractString) = parse_cargo_env_snapshot(env)

function parse_cargo_env_snapshot(text::AbstractString)
    out = Dict{String, String}()
    for line in eachsplit(text, '\n')
        entry = strip(line)
        isempty(entry) && continue
        sep = findfirst(isequal('='), entry)
        sep === nothing && continue
        key = strip(entry[1:prevind(entry, sep)])
        isempty(key) && continue
        out[String(key)] = String(entry[nextind(entry, sep):end])
    end
    return out
end

"""
    requires_catch_unwind_boundary(policy::LoadPolicy; env = ENV) -> Union{Bool, Missing}

Whether a generated `extern "C"` wrapper for this artifact must wrap the user
body in `std::panic::catch_unwind` to keep a panic from crossing the FFI
boundary.  `true` exactly when the artifact unwinds and the boundary does not
already catch — which no named policy does any more, since every one has
`boundary_catches_panics` (#244).

Routes through `effective_panic_strategy`, so a `:cargo_default` policy answers
`false` under `CARGO_PROFILE_RELEASE_PANIC=abort`.  Returns **`missing`** for
`:crate_profile`, whose answer depends on the user's manifest.  Callers that
need a decision rather than a fact should use `must_assume_unwind`, which
resolves the unknown conservatively.
"""
_requires_catch_unwind(::_UnwindPanic) = true
_requires_catch_unwind(::_AbortPanic) = false
_requires_catch_unwind(::_CrateProfilePanic) = missing

function requires_catch_unwind_boundary(policy::LoadPolicy; env = ENV)
    policy.boundary_catches_panics && return false
    return _requires_catch_unwind(_resolve_panic_strategy(_panic_strategy(policy), policy, env))
end

# Same build-time-snapshot contract as effective_panic_strategy: pass the
# captured environment for a cached or reloaded artifact, never the live ENV.
requires_catch_unwind_boundary(policy::LoadPolicy, snapshot_env::Union{AbstractDict, AbstractString}) =
    requires_catch_unwind_boundary(policy; env = _as_env(snapshot_env))

"""
    must_assume_unwind(policy::LoadPolicy; env = ENV) -> Bool

The conservative resolution of `requires_catch_unwind_boundary`: `true` unless
the artifact is known to abort or the boundary already catches.  An unknown
(`:crate_profile`) strategy resolves to `true`, because a boundary that catches
a panic that cannot happen is merely redundant, while a missing boundary on an
unwinding artifact is undefined behaviour (#244).
"""
_must_assume_unwind(::_AbortPanic) = false
_must_assume_unwind(::AbstractPanicStrategy) = true

function must_assume_unwind(policy::LoadPolicy; env = ENV)
    policy.boundary_catches_panics && return false
    return _must_assume_unwind(_resolve_panic_strategy(_panic_strategy(policy), policy, env))
end

must_assume_unwind(policy::LoadPolicy, snapshot_env::Union{AbstractDict, AbstractString}) =
    must_assume_unwind(policy; env = _as_env(snapshot_env))

"""
    registers_in_rust_libraries(policy::LoadPolicy) -> Bool

Whether `load_artifact!` / `adopt_artifact!` register the image in
`RUST_LIBRARIES`.
"""
registers_in_rust_libraries(policy::LoadPolicy) =
    _registers_in_rust_libraries(_artifact_registry(policy))

"""
    finalizer_frees(policy::LoadPolicy) -> Bool

Whether objects produced by this artifact free their allocation on finalization
(#249).
"""
finalizer_frees(policy::LoadPolicy) = policy.finalizer_frees

function Base.show(io::IO, policy::LoadPolicy)
    vis = policy.global_symbols ? "RTLD_GLOBAL" : "RTLD_LOCAL"
    print(io, "LoadPolicy(", policy.name, ": ", vis,
          ", panic=", policy.panic_strategy,
          ", registry=", policy.registry,
          "/", policy.registration_mode,
          ", finalizer_frees=", policy.finalizer_frees, ")")
end
