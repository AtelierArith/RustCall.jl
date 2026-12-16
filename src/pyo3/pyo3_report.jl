# ----------------------------------------------------------------------------
# Phase 1: reporting the scan
# ----------------------------------------------------------------------------

"""
    PYO3_SKIP_REASONS

Human-readable text for each `skip_reason` the extractor records
(`rustcall_julia_core::manifest::skip_reason`). A reason may carry a detail after a
colon (`pyo3_type:Python<'_>`); `pyo3_skip_explanation` splits it off.
"""
const PYO3_SKIP_REASONS = Base.ImmutableDict(Base.ImmutableDict{String, String}(),
    "not_public" => "not `pub`, so a wrapper crate cannot name it (rustc E0603)",
    "pyo3_type" => "the signature uses a type that needs a live Python interpreter",
    "pymodule" => "a `#[pymodule]` initializer: it only means something to Python's import machinery",
    "generic" => "generic; monomorphizing PyO3 items is not supported",
    "owner_skipped" => "its `#[pyclass]` is itself skipped",
    "async_fn" => "an `async fn`: a wrapper would return the future, not the value it " *
                  "resolves to, and has no executor to drive it",
    "julia_name_collision" => "its Julia name is taken: a class's name (the Julia type and its " *
                              "constructor), or a module-level function another free function " *
                              "or class static method of the same name and arity already " *
                              "defines; the later definition would silently replace the earlier",
    "symbol_collision" => "another item already claims the symbol a wrapper would give this one. " *
                          "Symbols carry the module path (#300), so this is a same-module clash — " *
                          "an item whose own name spells another item's generated symbol",
    # Reasons the Phase-2 *generator* refuses an item (#275 Phase 2).
    "unsupported_arg" => "an argument type the wrapper cannot lower: neither FFI-compatible " *
                         "nor a `String`/`&str`",
    "unsupported_return" => "a return type the wrapper cannot lower: it does not cross the " *
                            "C ABI as a single value",
    "py_result_payload" => "a `PyResult` whose `Ok` type cannot be lowered into the " *
                           "`CResult` aggregate; widening this is tracked in #303",
    "cfg_undecided" => "the item is behind a `#[cfg]` the scan could not decide, so whether " *
                       "the build the wrapper links against has it is unknown",
    # A `#[julia]` item the Rust codegen refuses (#491); `_rust_refused_item!`
    # reports it through the boundary report.
    "unsafe_fn" => "an `unsafe fn`: its `extern \"C\"` entry point would let Julia call it " *
                   "with none of the requirements its `unsafe` states upheld, so `#[julia]` " *
                   "refuses it; expose a safe function or method that upholds them and " *
                   "calls this one (#491)",
    # The other refusals of the Rust codegen (#503), all in
    # `RUST_CODEGEN_REFUSALS`.
    "generic_signature" => "generic over parameters no wrapper can bind: `#[julia]` in a crate " *
                           "cannot know which instantiations Julia calls, and neither a " *
                           "`rust\"\"\"` struct's instantiation nor a fixed entry point binds " *
                           "a method's own parameters, and a const generic is never " *
                           "instantiated; write a non-generic item that calls it (#462, #471, #477)",
    "impl_trait" => "`impl Trait` in its signature makes it generic, and an `extern \"C\"` " *
                    "entry point needs concrete types; name the concrete type (#462, #471)",
    "non_ffi_payload" => "a `Result` / `Option` payload that cannot cross the C ABI; use a " *
                         "primitive, `String`/`&str` or `#[repr(C)]` type",
    "self_trait_path" => "an unqualified `Self::…` in a trait impl whose trait the header names " *
                         "by a path, which the wrapper may not have in scope; write " *
                         "`<Self as Trait>::…` (#482)",
    "unspellable_self" => "a `Self` the wrapper, a free function, cannot spell as the impl's " *
                          "type (inside a macro invocation); write the type (#482)",
    "lowered_str_borrow" => "its returned reference borrows a `&str` argument, which arrives " *
                            "as a pointer and a length and lives only for the call; return an " *
                            "owned value (#484)",
    "lowered_str_lifetime" => "a `&str` argument whose lifetime must outlive the call, while " *
                              "the string is rebuilt for the call only; take `String` (#482)",
    "slice_signature" => "a slice signature outside the finite synchronous numeric slice contract (#570)",
    "optional_owner_signature" => "an optional owner borrow outside the synchronous checked-owner contract (#571)",
    "owned_return" => "an explicit owned return outside the concrete marked Sized + static owner contract (#572)",
    "receiver_type" => "a method whose receiver type does not show its shape (a type " *
                       "alias, a smart pointer, or the type spelled otherwise than the impl " *
                       "header); its wrapper calls it by path, which passes the receiver " *
                       "exactly as declared; write `self`, `&self`, `&mut self` or reference " *
                       "layers over `Self` (#509)",
    # The name v0.7.1 gave the same refusal, for trait-impl methods (#497).
    "trait_receiver" => "a trait-impl method whose receiver type does not show its shape; " *
                        "its wrapper calls it through the trait, which passes the receiver " *
                        "exactly as declared (#497)",
)

"""
    PYO3_OPAQUE_ERROR

The error a lowered `PyResult` reports. It is fixed, and deliberately so.

Creating and dropping a `PyErr` without a Python interpreter is safe;
**rendering** one is not — `Display`/`Debug` on a `PyErr` asserts inside pyo3
that the interpreter is initialized, and the resulting panic crossing
`extern "C"` aborts the process. Reading only the exception *type* would still
need a `Python` token, which a wrapper crate by definition does not have. So the
generated wrapper drops the `PyErr` and reports the fixed code
`rustcall_julia_core::wrap::PYERR_CODE`, and this is the sentence Julia raises for it.

Must equal `rustcall_julia_core::wrap::PYERR_MESSAGE`; `test/test_pyo3_wrapper.jl`
checks that it does.
"""
const PYO3_OPAQUE_ERROR =
    "PyErr (Python-side error; message unavailable without an interpreter)"

"""
    PYO3_ERROR_CODE

The `i32` a lowered `PyResult` carries in the `Err` slot
(`rustcall_julia_core::wrap::PYERR_CODE`). It is the only value the wrapper produces,
so the Julia side never decodes it — it reports `PYO3_OPAQUE_ERROR` instead —
but the number is part of the ABI and is written down here.
"""
const PYO3_ERROR_CODE = Int32(1)

"""
    pyo3_skip_explanation(reason::AbstractString) -> String

Turn a manifest `skip_reason` into a sentence. Unknown reasons are passed
through unchanged so a newer extractor never produces an empty explanation.
"""
function pyo3_skip_explanation(reason::AbstractString)
    isempty(reason) && return ""
    kind, _, detail = partition_skip_reason(reason)
    text = get(PYO3_SKIP_REASONS, kind, kind)
    return isempty(detail) ? text : "$(text) ($(detail))"
end

"""
    partition_skip_reason(reason) -> (kind, has_detail, detail)

Split `"pyo3_type:Python<'_>"` into `("pyo3_type", true, "Python<'_>")`.
"""
function partition_skip_reason(reason::AbstractString)
    idx = findfirst(==(':'), reason)
    idx === nothing && return (String(reason), false, "")
    return (String(reason[1:prevind(reason, idx)]), true, String(reason[nextind(reason, idx):end]))
end

# ----------------------------------------------------------------------------
# Phase 1 reporting: scan_report and item formatting
# ----------------------------------------------------------------------------

"""
    scan_report(crate_path; features = String[], default_features = true, io = stdout,
                generate = true, resolve = true) -> NamedTuple

Report what a crate offers to RustCall, including the items it marks only for
PyO3 (#275 Phase 1).

By default the crate is scanned **under the build the plan describes**:
`pyo3_link_plan` asks Cargo to resolve `features` / `default_features`, and the
scan then runs in strict mode under that build's configuration, so `#[cfg]` and
`#[cfg_attr]` on functions, structs, impls, methods and fields are evaluated by
the extractor's own evaluator and the items listed are exactly the items that
build has.

Pass `resolve = false` for a **probe-free Phase-1 mode**: no Cargo runs at all.
The plan is the declaration-only conservative reading of `Cargo.toml`
(`plan.resolved == false`) and the scan is lenient, so a `#[cfg]`-carrying item
is reported rather than decided — the same distinction an unresolved plan makes.
Use it for large crates (the default mode's cfg probe compiles the crate's whole
dependency graph as a wrapper dependency, which can be minutes and gigabytes),
offline machines, and item-inventory checks that need no link plan. A workspace
member's inherited `version` / `edition` are read from the workspace manifest,
so even that does not reach `cargo metadata`. `candidates` is empty in this
mode. `generate = false` is orthogonal: it skips the Phase-2 generator, but the
default plan resolution still runs.

Returns `(; julia, wrappable, wrapped, skipped, plan, info, candidates)`:

* `julia` — items carrying a RustCall attribute (`#[julia]`), which
  `@rust_crate` wraps today;
* `wrappable` — PyO3 items the *scan* found no reason to reject: a wrapper crate
  can name each of them;
* `wrapped` — the items the Phase-2 **generator** actually emitted an entry point
  for, with `symbol` naming it (#275 Phase 2). It is a subset of `wrappable`:
  the generator refuses a signature it cannot lower — a `Vec` argument, a
  `PyResult<String>`, an item behind an undecided `#[cfg]` — and those appear in
  `skipped` with the reason it gave. `nothing` when the wrapper could not be
  generated at all (`generate = false`, or an `:unlinkable` plan), in which case
  `skipped` holds only the scan's own reasons;
* `skipped` — PyO3 items that cannot be wrapped, each with its reason;
* `plan` — the `PyO3LinkPlan` for the requested feature set;
* `info` — the `CrateInfo` scanned under it;
* `candidates` — `pyo3_feature_candidates(crate_path)`, the features that
  activate pyo3, so a different set can be chosen deliberately.

```julia
RustCall.scan_report("/path/to/some_pyo3_crate")
RustCall.scan_report(crate; features = ["python"], default_features = false)
RustCall.scan_report(crate; resolve = false)   # no Cargo, lenient scan
```
"""
function scan_report(crate_path::AbstractString; features::Vector{String} = String[],
                     default_features::Bool = true, release::Bool = true, io::IO = stdout,
                     generate::Bool = true, resolve::Bool = true)
    manifest_path = joinpath(String(crate_path), "Cargo.toml")
    # One environment for the plan and the candidates it is reported beside.
    snapshot = BuildEnvSnapshot()
    plan = if resolve
        pyo3_link_plan(crate_path; features = features, default_features = default_features,
                       release = release, snapshot = snapshot)
    else
        # `resolve = false`: no Cargo at all. The plan is the declaration-only
        # conservative reading and the scan stays lenient, as it does whenever
        # `cfg_text` is empty (#425).
        isfile(manifest_path) ||
            throw(RustError("Cargo.toml not found in: $(crate_path)"))
        _pyo3_conservative_plan(_declaration_manifest(crate_path);
                                flags = _pyo3_feature_flags(features, default_features),
                                features = features, default_features = default_features,
                                resolution = :skipped, snapshot = snapshot)
    end
    # A resolved plan carries the cfg text of its build, so the scan runs in
    # strict mode and the manifest holds exactly that build's items. Without one
    # (no Cargo) the scan stays lenient and reports everything, which
    # `resolved = false` on the plan makes explicit.
    # `allow_cargo = resolve` keeps the scan itself free of Cargo under
    # `resolve = false`, where `scan_crate` must not ask for a workspace-member's
    # inherited `edition` / `version` either (#425 review).
    info = if !isempty(plan.cfg_text)
        scan_crate(String(crate_path); cfg = :cargo, cfg_text = plan.cfg_text,
                   build_env = plan.build_env, allow_cargo = resolve,
                   cargo_env = snapshot_env(snapshot))
    elseif resolve
        # Cargo could not resolve the crate; the dependency-free cfg probe still
        # decides target predicates for the lenient scan.
        scan_crate(String(crate_path); allow_cargo = true, cargo_env = snapshot_env(snapshot))
    else
        # `resolve = false`: an explicit empty snapshot keeps the lenient scan
        # from falling back to `_cargo_cfg_text` — `_cfg_file_args` passes no
        # arguments for an empty text, which is the Cargo-unavailable case — so
        # no Cargo runs here either (#425 review).
        scan_crate(String(crate_path); cfg_text = "", allow_cargo = false,
                   cargo_env = snapshot_env(snapshot))
    end

    julia_items = Any[info.julia_functions...; info.julia_structs...]
    wrappable = Any[]
    skipped = Any[]
    for f in info.pyo3_functions
        push!(isempty(f.skip_reason) ? wrappable : skipped, f)
    end
    for s in info.pyo3_structs
        push!(isempty(s.skip_reason) ? wrappable : skipped, s)
        for m in s.methods
            push!(isempty(m.skip_reason) ? wrappable : skipped, m)
        end
    end

    # `pyo3_feature_candidates` is a Cargo resolution per feature; under
    # `resolve = false` there is no Cargo to ask, so the column is empty (#425).
    candidates = if resolve
        try
            pyo3_feature_candidates(crate_path; snapshot = snapshot)
        catch
            NamedTuple[]
        end
    else
        NamedTuple[]
    end

    # What the Phase-2 generator would actually emit. This is the column that
    # answers "and does it *build*?": the scan says an item is namable, the
    # generator says whether its signature can be lowered. Generating is cheap
    # (it runs the extractor again and compiles nothing), so the report shows
    # it by default; `generate = false` drops just this column, while the plan
    # is still resolved — use `resolve = false` for the mode with no Cargo.
    wrapped = nothing
    generate_error = ""
    if generate
        try
            cargo_toml = parse_cargo_toml(joinpath(String(crate_path), "Cargo.toml"))
            source_files = sort(find_rust_sources(String(crate_path)))
            lib_root, tree_files = _crate_scan_inputs(String(crate_path), cargo_toml, source_files)
            # An explicit empty snapshot under `resolve = false` keeps the
            # generator scan from reaching `_cargo_cfg_text` too (#425 review).
            cfg, cfg_text = isempty(plan.cfg_text) ?
                (:lenient, resolve ? nothing : "") : (:cargo, plan.cfg_text)
            source = wrap_crate(tree_files;
                                crate_name = first(wrapper_target_identifier(info.name, cargo_toml)),
                                cfg = cfg, cfg_text = cfg_text,
                                crate_root = lib_root,
                                edition = _crate_rust_edition(crate_path, cargo_toml;
                                                              allow_cargo = resolve,
                                                              env = snapshot_env(snapshot)),
                                skip_unparsable = true, build_env = plan.build_env)
            functions, structs, refused, _ = _pyo3_wrapper_items(source.manifest)
            wrapped = Any[]
            for f in functions
                String(f.attribute) in PYO3_ATTRIBUTE_ORIGINS || continue
                push!(wrapped, f)
            end
            for st in structs
                String(st.attribute) in PYO3_ATTRIBUTE_ORIGINS || continue
                push!(wrapped, st)
                append!(wrapped, st.methods)
            end
            # The generator's refusals replace the scan's list: it starts from
            # the same scan and only ever adds reasons.
            skipped = refused
        catch e
            generate_error = sprint(showerror, e)
        end
    end

    build = isempty(plan.feature_flags) ? "default features" : join(plan.feature_flags, " ")
    unresolved_note = plan.resolved ? "" :
        resolve ? " (Cargo could not resolve it; every #[cfg] item is reported)" :
        " (resolution skipped: every #[cfg] item is reported undecided)"
    println(io, "Crate $(info.name) v$(info.version) ($(info.path))")
    println(io, "  Build scanned: $(build)", unresolved_note)
    println(io, "  RustCall items (wrapped today): $(length(julia_items))")
    for item in julia_items
        println(io, "    $(_pyo3_item_label(item))")
    end
    println(io, "  PyO3 items the scan can name: $(length(wrappable))")
    for item in wrappable
        println(io, "    $(_pyo3_item_label(item))")
    end
    if wrapped === nothing
        println(io, "  Wrapper crate: not generated",
                isempty(generate_error) ? "" : " ($(generate_error))")
    else
        println(io, "  Wrapper crate exports: $(length(wrapped))")
        for item in wrapped
            println(io, "    $(_pyo3_item_label(item))$(_pyo3_symbol_suffix(item))")
        end
    end
    println(io, "  PyO3 items skipped: $(length(skipped))")
    for item in skipped
        println(io, "    $(_pyo3_item_label(item)) — $(pyo3_skip_explanation(item.skip_reason))")
    end
    println(io, "  Link plan: $(plan.mode) — $(plan.reason)")
    if !isempty(candidates)
        println(io, "  Features that activate pyo3:")
        for c in candidates
            println(io, "    $(c.feature)",
                    c.extension_module ? " (also enables extension-module, unlinkable)" : "")
        end
    end

    return (julia = julia_items, wrappable = wrappable, wrapped = wrapped,
            skipped = skipped, plan = plan, info = info, candidates = candidates)
end

# The exported symbol of a wrapped item, for the report. A class has no symbol
# of its own -- it is a handle its methods and accessors hang off.
_pyo3_symbol_suffix(f::RustFunctionSignature) = isempty(f.symbol) ? "" : " -> $(f.symbol)"
_pyo3_symbol_suffix(m::RustMethod) = isempty(m.symbol) ? "" : " -> $(m.symbol)"
_pyo3_symbol_suffix(s::RustStructInfo) = " -> $(ffi_struct_free_symbol(s.ffi_name))"

_pyo3_item_label(f::RustFunctionSignature) =
    "fn $(qualified_name(f.module_path, f.name)) -> $(f.return_type) [$(f.attribute)]"
_pyo3_item_label(s::RustStructInfo) = "struct $(qualified_name(s.module_path, s.name)) [$(s.attribute)]"
_pyo3_item_label(m::RustMethod) = "method $(m.name) -> $(m.return_type)"
