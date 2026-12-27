# ----------------------------------------------------------------------------
# Phase 2: generating, building and binding the wrapper crate
#
# Lives here rather than in crate_bindings.jl because it is written in terms of
# `PyO3LinkPlan`, and pyo3.jl is included after crate_bindings.jl (the scan it
# reports comes from `scan_crate`). `generate_bindings` calls into it at run
# time, which needs no include-order relationship.
# ----------------------------------------------------------------------------

"""
    PyO3Wrapper

A built wrapper crate for a PyO3 crate that carries no RustCall attribute
(#275 Phase 2).

- `info`: a `CrateInfo` whose `julia_functions` / `julia_structs` are the items
  the **wrapper** exports, so every existing emitter binds them exactly as it
  binds `#[julia]` ones;
- `plan`: the `PyO3LinkPlan` the wrapper was built under;
- `source`: the generated `lib.rs` and the manifest that describes it;
- `lib_path`: the compiled cdylib;
- `lib_name`: the `RUST_LIBRARIES` key, which includes the feature set, so two
  builds of one crate under different features do not clobber each other;
- `skipped`: the PyO3 items that were *not* wrapped, each with its reason.
"""
struct PyO3Wrapper
    info::CrateInfo
    plan::PyO3LinkPlan
    source::WrapperCrateSource
    lib_path::String
    lib_name::String
    skipped::Vector{Any}
end

"""
    crate_needs_pyo3_wrapper(info::CrateInfo) -> Bool

Whether `@rust_crate` should generate a wrapper crate for the PyO3 items of
this crate rather than bind only its `#[julia]` ones (#275 Phase 2).

The initial scan may find an exportable PyO3 item, or a Cargo build script may
generate one that cannot be seen until the build is probed. Build-script crates
therefore need the resolved scan even when their committed sources expose no
PyO3 items. Other crates with no wrappable PyO3 items keep the pre-#275 path.

This is the cheap pre-check, on the lenient scan `scan_crate` already did.
`build_pyo3_wrapper` has the final say: under the build's own configuration a
marker behind a feature that is off is simply not there, and it returns
`nothing` so the caller falls back to the same pre-#275 path.
"""
function crate_needs_pyo3_wrapper(info::CrateInfo)
    any(isempty(f.skip_reason) for f in info.pyo3_functions) && return true
    for st in info.pyo3_structs
        isempty(st.skip_reason) || continue
        (any(isempty(m.skip_reason) for m in st.methods) ||
         !isempty(st.field_getters) || !isempty(st.field_setters)) && return true
    end
    return _crate_has_build_script(info.path)
end

function _crate_has_build_script(path::AbstractString)
    manifest = parse_cargo_toml(joinpath(path, "Cargo.toml"))
    package = get(manifest, "package", Dict())
    script = get(package, "build", nothing)
    script === false && return false
    script isa AbstractString && return true
    isfile(joinpath(path, "build.rs"))
end

"""
    build_pyo3_wrapper(info; features, default_features, release, cache_enabled) -> PyO3Wrapper

Generate, build and load-prepare the wrapper crate for `info` (#275 Phase 2).

The steps, in the order their failures matter:

1. **Decide whether a wrapper can be linked at all.** `pyo3_link_plan` asks
   Cargo to resolve the feature set, and `pyo3_link_rustflags` raises for an
   `:unlinkable` build or a `:link_libpython` one with no interpreter library
   directory. Nothing is generated or compiled before that is settled.
2. **Generate.** `wrap_crate` re-runs the scan `scan_crate` reported and turns
   it into a `lib.rs` plus the manifest of what that file exports.
3. **Build.** A temporary Cargo project with `crate-type = ["cdylib"]`, the
   target crate as its only dependency — which the target must be able to be:
   a `crate-type = ["cdylib"]`-only crate has no `rlib` for a dependent to
   link and is refused with the one-line fix (`_require_linkable_lib_target`)
   — (with the plan's features, and
   `default-features` switched off there when the plan says so — nothing on the
   `cargo build` command line can do that for a *dependency*), `panic =
   "unwind"` pinned as every RustCall build is, and the plan's link flags.
4. **Cache.** Under an `ArtifactId` of kind `pyo3-wrapper` whose codegen fields
   carry the feature set and the link flags, so a build under other features is
   a different artifact rather than a silent cache hit.

# The scan is lenient, and that is deliberate

A PyO3 marker can be conditional (`#[cfg_attr(feature = "python", pyfunction)]`)
while the item it marks is not. The wrapper calls the *item*, so it can be built
even for a feature set in which nothing is exposed to Python — which is how a
crate with an optional pyo3 dependency gets a wrapper that links no libpython at
all. Scanning strictly under such a build would report no PyO3 item and wrap
nothing.

The price is that an item whose own `#[cfg]` predicate is undecided cannot be
called safely, so the generator refuses it with `cfg_undecided` rather than
guessing. When Cargo resolved the build's configuration, the plan carries it,
the scan is strict, and no item is refused for that reason.
"""
function build_pyo3_wrapper(info::CrateInfo;
                            features::Vector{String} = String[],
                            default_features::Bool = true,
                            release::Bool = true,
                            cache_enabled::Bool = true,
                            plan::Union{Nothing, PyO3LinkPlan} = nothing,
                            snapshot::BuildEnvSnapshot = BuildEnvSnapshot())
    # A caller that already has the plan — `generate_bindings` computes it for
    # the artifact identity and the fallback decision — passes it in rather
    # than resolving the crate twice, together with the snapshot it was
    # resolved under: the key, the build and the caller's record all read that
    # one environment (#481).
    if plan === nothing
        plan = pyo3_link_plan(info.path; features = features, default_features = default_features,
                              release = release, snapshot = snapshot)
    end

    cargo_toml = parse_cargo_toml(joinpath(info.path, "Cargo.toml"))
    source_files = sort(find_rust_sources(info.path))
    lib_root, tree_files = _crate_scan_inputs(info.path, cargo_toml, source_files)
    # The scan that feeds the generator runs under the configuration the build
    # is actually compiled with whenever Cargo could answer, so an item behind
    # a `#[cfg]` is *decided* rather than refused: asking for
    # `features = ["python"]` and then declaring every feature-gated item
    # undecidable would refuse exactly the API that was requested. Only an
    # unresolved plan falls back to lenient evaluation, where the generator
    # does refuse such an item (`cfg_undecided`) rather than call something the
    # build may not have.
    cfg, cfg_text = isempty(plan.cfg_text) ? (:lenient, nothing) : (:cargo, plan.cfg_text)
    target_identifier, target_renamed = wrapper_target_identifier(info.name, cargo_toml)
    source = wrap_crate(tree_files; crate_name = target_identifier,
                        cfg = cfg, cfg_text = cfg_text,
                        crate_root = lib_root,
                        edition = _crate_rust_edition(info.path, cargo_toml;
                                                      env = snapshot_env(snapshot)),
                        skip_unparsable = true, build_env = plan.build_env)

    functions, structs, skipped, pyo3_exports = _pyo3_wrapper_items(source.manifest)
    # Nothing PyO3 to wrap under this feature set — a crate whose markers are
    # all behind a feature that is off exposes no Python API in this build, and
    # so has nothing for a wrapper crate to export. The caller falls back to the
    # pre-#275 path rather than building an empty cdylib.
    pyo3_exports == 0 && return nothing

    # The wrapper depends on the crate *as a Rust library*, which needs an
    # `rlib` (or `dylib`) target. A PyO3 extension crate is often
    # `crate-type = ["cdylib"]` alone — Cargo then warns that the dependency
    # "provides no linkable target" and every `user_crate::item` in the
    # generated source is an unresolved crate. Refused here, before anything is
    # built, with the one-line fix (#307 review).
    _require_linkable_lib_target(info.name, cargo_toml)

    # Raises for :unlinkable and for :link_libpython with no interpreter
    # directory. After generation, which compiles nothing, and before the build.
    rustflags = pyo3_link_rustflags(plan)

    wrapper_info = CrateInfo(info.name, info.path, info.version, info.dependencies,
                             functions, structs, sort!(unique(vcat(info.source_files, source.source_files))),
                             info.pyo3_functions, info.pyo3_structs)

    build_env = _pyo3_wrapper_build_env(snapshot, plan, rustflags;
                                        source_files = source.source_files,
                                        crate_root = info.path)
    key = compute_crate_hash(info; release = release, kind = "pyo3-wrapper",
                             features = features, default_features = default_features,
                             build_env = build_env, snapshot = snapshot)
    lib_name = _crate_library_label(info, key)

    cached = cache_enabled ? get_cargo_cached_library(key) : nothing
    lib_path = if cached !== nothing && isfile(cached)
        @debug "Using cached PyO3 wrapper library" key=artifact_short_id(key, 8) # short-id: label
        cached
    else
        _build_pyo3_wrapper_project(snapshot, info, plan, source, rustflags, release, key,
                                    cache_enabled)
    end

    return PyO3Wrapper(wrapper_info, plan, source, lib_path, lib_name, skipped)
end


"""
    pyo3_wrapper_build_record(crate_path, plan, snapshot; release, features,
                              default_features) -> CrateBuildRecord

The `CrateBuildRecord` of a PyO3 wrapper build made under `snapshot` from
`plan`, unnamed (`_record_named` names it once the key is known). A
`:link_libpython` plan's interpreter, fingerprint and link directory are
recorded as the plan has them — the values `_pyo3_wrapper_build_env` puts in
the artifact key — not asked of the interpreter again: an interpreter replaced
in place after the build was verified would otherwise be recorded, and the
load-time check would accept a wrapper built for the Python it replaced (#485
review). Both crate emitters are handed this record on the wrapper path.
"""
function pyo3_wrapper_build_record(crate_path::AbstractString, plan::PyO3LinkPlan,
                                   snapshot::BuildEnvSnapshot; release::Bool = true,
                                   features::Vector{String} = String[],
                                   default_features::Bool = true)
    links_python = plan.mode === :link_libpython
    return crate_build_record(crate_path, "";
        build_options = crate_build_options(release = release, features = features,
                                            default_features = default_features,
                                            kind = :pyo3_wrapper),
        python = links_python, snapshot = snapshot,
        link_source = links_python ? (plan.rpath, plan.interpreter, plan.interpreter_config) :
                      nothing)
end

"""
    _pyo3_wrapper_build_env(plan, rustflags) -> Vector{Pair{String, String}}

The build-environment half of a wrapper's `ArtifactId`. The environment the
build inherits is part of the artifact, not just the flags RustCall adds:
`RUSTFLAGS` and the rest of the #282 allowlist reach `cargo` through
`_build_pyo3_wrapper_project`, so two builds under different ambient flags are
different binaries. So are the plan's link flags — and, for `:link_libpython`,
the interpreter the build pins `PYO3_PYTHON` to: it is decided by the plan,
*before* the key, so a wrapper configured for one Python never answers a lookup
made for another that happens to share its library directory (#307 review;
#278's rule that identity is exhaustive). A `:python_free` build pins nothing
and records nothing. pyo3's other build inputs (`PYO3_CONFIG_FILE`,
`PYO3_CROSS_*`, …) reach the key through the `PYO3_*` prefix of the allowlist,
and the contents of `PYO3_CONFIG_FILE` are hashed here on top.
"""
_pyo3_wrapper_build_env(plan::PyO3LinkPlan, rustflags::Vector{String}; kwargs...) =
    _pyo3_wrapper_build_env(BuildEnvSnapshot(), plan, rustflags; kwargs...)

function _pyo3_wrapper_build_env(snapshot::BuildEnvSnapshot, plan::PyO3LinkPlan,
                                 rustflags::Vector{String};
                                 source_files::Vector{String} = String[],
                                 crate_root::AbstractString = "")
    build_env = artifact_build_env(; env = snapshot_env(snapshot))
    generated_root = plan.build_env === nothing ? "" : get(plan.build_env, "OUT_DIR", "")
    external_roots = plan.build_env === nothing ? Pair{String, String}[] :
        Pair{String, String}[String(name) => String(value)
                             for (name, value) in sort!(collect(plan.build_env); by = first)
                             if isabspath(value)]
    append!(build_env, artifact_scan_inputs(source_files; crate_root = crate_root,
                                             generated_root = generated_root,
                                             external_roots = external_roots))
    if plan.build_env !== nothing
        append!(build_env, ["rustcall-target-env:" * name =>
                            _stable_probe_env_value(value, crate_root, generated_root)
                            for (name, value) in sort!(collect(plan.build_env); by = first)])
    end
    push!(build_env, "rustcall-link-flags" => join(rustflags, " "))
    if plan.mode === :link_libpython
        push!(build_env, "rustcall-pyo3-python" => plan.interpreter)
        # ... and what it is, not only where it is: the same path can be a
        # different Python after an in-place upgrade (#307 review).
        push!(build_env, "rustcall-pyo3-python-config" => plan.interpreter_config)
    end
    # pyo3's own build inputs are captured by prefix (`PYO3_*`, #282's
    # allowlist), but `PYO3_CONFIG_FILE` names a file whose *contents* decide
    # the configuration — version, ABI, library directory — so the contents
    # are hashed the way a path dependency's are (#278), not the path.
    digest = _pyo3_config_file_digest(snapshot)
    isempty(digest) || push!(build_env, "pyo3-config-file-digest" => digest)
    return build_env
end

function _stable_probe_env_value(value::AbstractString, crate_root::AbstractString,
                                 generated_root::AbstractString)
    isabspath(value) || return String(value)
    relative = _scan_input_relative(value, generated_root)
    relative === nothing || return "generated:" * relative
    relative = _scan_input_relative(value, crate_root)
    relative === nothing ? String(value) : "crate:" * relative
end

"""
    crate_rust_identifier(package_name, cargo_toml) -> String

The name **Rust code** refers to this crate by, which is not always its package
name: `[lib] name = "..."` renames the library target, and a dependent crate
then writes `that_name::item`. Cargo also maps `-` to `_` in an identifier.

Generated wrapper code names the dependency by path, so getting this wrong is
an unresolved-crate compile error in code the user never wrote.
"""
function crate_rust_identifier(package_name::AbstractString, cargo_toml::AbstractDict)
    lib = get(cargo_toml, "lib", nothing)
    name = lib isa AbstractDict ? String(get(lib, "name", String(package_name))) :
                                  String(package_name)
    return replace(name, '-' => '_')
end

"""
    WRAPPER_RESERVED_CRATE_NAMES

The crate names a generated wrapper spends on itself: `rustcall_pyo3` is the
alias for the PyO3 the target crate resolved, and `rustcall_julia_macros` is
the runtime the quiet-panic guard comes from. Both are written into the
wrapper's `Cargo.toml` and named literally by the generated Rust.

Nothing reserves a crate *name* — the crate being wrapped is the user's — so a
target crate may legitimately be called either of these. See
`wrapper_target_identifier`.
"""
const WRAPPER_RESERVED_CRATE_NAMES = ("rustcall_pyo3", "rustcall_julia_macros")

"""
    wrapper_target_identifier(package_name, cargo_toml) -> (identifier, renamed)

The name the generated wrapper depends on the target crate under, which is also
the identifier its generated Rust names the crate by.

Normally that is `crate_rust_identifier`. When it — or the package name Cargo
would key the dependency table on — is one of `WRAPPER_RESERVED_CRATE_NAMES`,
the dependency is **renamed**: `[dependencies.rustcall_pyo3]` would otherwise
be written twice into one `Cargo.toml` (invalid TOML), and `use
rustcall_pyo3::*` in the generated `lib.rs` would resolve to the wrapped crate
rather than to PyO3 (#392 review).

A rename is a plain Cargo feature: the table keeps `package = "<real name>"`
and the crate is available in Rust under the key. `renamed` says whether the
caller has to emit that key.
"""
function wrapper_target_identifier(package_name::AbstractString, cargo_toml::AbstractDict)
    identifier = crate_rust_identifier(package_name, cargo_toml)
    key = replace(String(package_name), '-' => '_')
    (identifier in WRAPPER_RESERVED_CRATE_NAMES || key in WRAPPER_RESERVED_CRATE_NAMES) ||
        return (identifier, false)
    # The wrapper has exactly three dependencies, and the other two are the
    # reserved names themselves, so one prefix is enough to be unique.
    return ("rustcall_target_" * identifier, true)
end

"""
    _pyo3_wrapper_items(manifest) -> (functions, structs, skipped, pyo3_exports)

Split the wrapper crate's manifest into what Julia binds and what it reports.

**Both origins are bound.** A crate may carry `#[julia]` items *and* PyO3-only
ones; the wrapper crate exports the second kind and links the first, whose
`rustcall_*` symbols the dependency's own object code already provides (the
generated `lib.rs` keeps the glob import that pulls them into the cdylib).
Returning only the PyO3 entries silently dropped every `#[julia]` function and
struct of such a crate from the module `@rust_crate` handed back.

Only entries the generator actually emitted are bound: a `skip_reason` means no
symbol exists, and generating a Julia definition for one would produce a
`dlsym` failure at the first call instead of a message at scan time. Methods are
filtered inside their class for the same reason, and the class keeps its fields
untouched because the generator already cleared the accessors it did not emit.

`pyo3_exports` counts the **PyO3-origin** items that were emitted, which is what
decides whether a wrapper crate is worth building at all.
"""
function _pyo3_wrapper_items(manifest::Dict)
    skipped = Any[]
    functions = RustFunctionSignature[]
    pyo3_exports = 0

    # `#[julia]` items first, unchanged: the wrapper crate does not generate
    # them, it links them.
    for f in manifest_function_signatures(manifest)
        f.is_generic || push!(functions, f)
    end
    for f in manifest_function_signatures(manifest; origins = PYO3_ATTRIBUTE_ORIGINS)
        if isempty(f.skip_reason) && f.exported && !f.is_generic
            push!(functions, f)
            pyo3_exports += 1
        else
            push!(skipped, f)
        end
    end

    structs = RustStructInfo[]
    append!(structs, manifest_struct_infos(manifest))
    for st in manifest_struct_infos(manifest; origins = PYO3_ATTRIBUTE_ORIGINS)
        if !isempty(st.skip_reason)
            push!(skipped, st)
            continue
        end
        kept = RustMethod[]
        for m in st.methods
            isempty(m.skip_reason) ? push!(kept, m) : push!(skipped, m)
        end
        # Every accessor the wrapper emits is an export, a setter with no
        # getter included (#307 review).
        pyo3_exports += length(kept) + count(!isempty, values(st.field_getters)) +
                        count(!isempty, values(st.field_setters))
        push!(structs, RustStructInfo(
            st.name, st.type_params, kept, st.context_code, st.fields,
            st.has_derive_julia_struct, st.derive_options;
            field_abis = st.field_abis, field_getters = st.field_getters,
            field_vec_elements = st.field_vec_elements,
            field_free_symbols = st.field_free_symbols,
            field_setters = st.field_setters, has_clone = st.has_clone,
            field_pyo3_get = st.field_pyo3_get, field_pyo3_set = st.field_pyo3_set,
            field_python_names = st.field_python_names, field_py_shapes = st.field_py_shapes,
            has_owned_string_helper = st.has_owned_string_helper,
            has_borrowed_string_helper = st.has_borrowed_string_helper,
            generic_wrappers = st.generic_wrappers, constraints = st.constraints,
            module_path = st.module_path, attribute = st.attribute, vis = st.vis,
            skip_reason = st.skip_reason, python_name = st.python_name,
            pyo3_extends = st.pyo3_extends, pyo3_options = st.pyo3_options,
            python_owned_handle = st.python_owned_handle,
            cfg_features = st.cfg_features, ffi_name = st.ffi_name))
    end
    return functions, structs, skipped, pyo3_exports
end

"""
    _build_pyo3_wrapper_project(info, plan, source, rustflags, release, key, cache_enabled) -> String

Write the generated wrapper crate to a directory of its own under
`crate_target_directory(crate, :pyo3_wrapper)` — RustCall's cache, never the
crate's own `target/` (#486) — build it from the crate's directory, and return a
path to the result that **outlives that directory**.

The wrapper is a Cargo root of its own, and Cargo gives a root three things it
does not give a dependency: `.cargo/config.toml` discovery (from the working
directory upwards), the lockfile, and the `[patch]` table. A wrapper written to
an unrelated temporary directory therefore resolved and compiled the crate
differently from the crate's own build — no config, a fresh resolution, no
overrides. `_wrapper_shaped_project` seeds it with the crate's `Cargo.lock`
and `[patch]`, and Cargo runs in the crate's directory with `--manifest-path`
naming the wrapper, so the three apply as they do to the crate itself (#307
review, #486).

A generated `build.rs` carries the plan's link options
(`_pyo3_wrapper_build_script`); `PYO3_PYTHON` pins the interpreter pyo3's build
script probes to the one whose library directory that script put on the search
path, so the cdylib cannot end up linked against one Python and pointed at
another.

The build directory is temporary and removed as soon as the build finishes, so
the library is copied out **before** the cleanup — into the artifact cache under
`key` when caching is on, and otherwise into a directory of its own. Returning
Cargo's own output path here left `load_artifact!` opening a file that had
already been deleted.
"""
_build_pyo3_wrapper_project(info::CrateInfo, plan::PyO3LinkPlan, source::WrapperCrateSource,
                            rustflags::Vector{String}, release::Bool, key::String,
                            cache_enabled::Bool) =
    _build_pyo3_wrapper_project(BuildEnvSnapshot(), info, plan, source, rustflags, release,
                                key, cache_enabled)

function _build_pyo3_wrapper_project(snapshot::BuildEnvSnapshot, info::CrateInfo,
                                     plan::PyO3LinkPlan,
                                     source::WrapperCrateSource,
                                     rustflags::Vector{String}, release::Bool,
                                     key::String, cache_enabled::Bool)
    # With the crate's lockfile and `[patch]` table, built from the crate's
    # directory, so the wrapper resolves as the crate does (`_with_shaped_project`), and
    # with a lease the sweep in another process can see (#425).
    return _with_shaped_project(info.path, "rustcall-pyo3-wrapper") do wrapper_path
        # Named by a short name of the key, not the full key: Cargo nests
        # `build/<package>-<hash>/build_script_build-<hash>.exe` under the
        # target directory, and a 64-hex package name put that past Windows'
        # 260-character path limit (#486). Dependency outputs are shared with
        # the probe, so two builds whose full keys share the short id name one
        # package and write one `<profile>/librustcall_wrapper_<short>.*`.
        # Cargo's own lock ends when Cargo exits, before the file is copied
        # out, so the name is held under its lock from before the build until
        # the copy (`with_short_name`, #495 review, #504): the copy is always
        # of this build's output, and the library is kept under the full key.
        target = _crate_target!(info.path, :pyo3_wrapper)
        return with_short_name(target, key; prefix = "rustcall_wrapper_") do wrapper_name
            project = CargoProject(wrapper_name, "0.1.0", DependencySpec[],
                                   "2021", wrapper_path)
            # The cleanup scope opens here, at the directory that already exists,
            # not at the build. Writing the manifest can *refuse* — a pyo3 older
            # than the dispatcher needs, or one from a registry the alias cannot
            # name — and those are expected outcomes, not crashes. Entering the
            # `try` only at `build_cargo_project` left a project tree behind for
            # every refused attempt, for the life of the process (#392 review).
            try
                # The same choice `wrap_crate` was given, from the same function:
                # the dependency table has to be keyed on the identifier the
                # generated `lib.rs` names the crate by, or the two disagree about
                # what `use <crate>::*` means.
                target_identifier, target_renamed =
                    wrapper_target_identifier(info.name,
                                              parse_cargo_toml(joinpath(info.path, "Cargo.toml")))
                write(joinpath(wrapper_path, "Cargo.toml"),
                      generate_pyo3_wrapper_cargo_toml(
                          info, plan; wrapper_name = wrapper_name,
                          python_dispatch = source.uses_python_dispatch,
                          target_identifier = target_identifier, target_renamed = target_renamed,
                          pyo3_dependency = _resolved_pyo3_dependency(snapshot, info.path, plan)) *
                      _root_patch_toml(info.path))
                write(joinpath(wrapper_path, "src", "lib.rs"), source.lib_rs)

                # The link options travel in the wrapper's own build script, not in
                # `RUSTFLAGS`: an environment `RUSTFLAGS` replaces the crate's
                # `[build] rustflags` from config, and is itself ignored whenever
                # `CARGO_ENCODED_RUSTFLAGS` is set — either way the flags reach the
                # wrong place or none. `cargo:rustc-link-search` /
                # `cargo:rustc-link-arg` from `build.rs` apply to exactly this
                # cdylib's link step and to nothing else (#307 review). `rustflags`
                # stays the identity input it always was.
                script = _pyo3_wrapper_build_script(plan)
                isempty(script) || write(joinpath(wrapper_path, "build.rs"), script)

                # The build's snapshot, not the process's `ENV` now: the key above
                # was computed from it, and the caller records it (#481).
                env = snapshot_env(snapshot)
                # Only where pyo3 is actually in the graph: a `:python_free` build
                # has no pyo3 build script to configure, and pinning an interpreter
                # it will never consult would misdescribe the build. The interpreter
                # is the plan's — it honours a caller's own `PYO3_PYTHON`, was chosen
                # next to `plan.rpath`, and is already in the artifact key
                # (`_pyo3_wrapper_build_env`).
                if plan.mode === :link_libpython && !isempty(plan.interpreter)
                    env["PYO3_PYTHON"] = plan.interpreter
                end
                built = build_cargo_project(project; release = release, env = env,
                                            policy = crate_wrapper_policy(),
                                            target_directory = target,
                                            working_directory = info.path)
                # The key names the interpreter by what it reported when the plan
                # was made; an interpreter replaced in place since then configured
                # this build for another Python. Refused before anything is cached
                # (#481).
                if plan.mode === :link_libpython
                    _verify_build_interpreter(snapshot, plan.interpreter, plan.interpreter_config,
                                              info.name)
                end
                if cache_enabled
                    try
                        save_cargo_cached_library(key, built)
                        cached = get_cargo_cached_library(key)
                        cached === nothing || return cached
                    catch e
                        @debug "Failed to cache PyO3 wrapper library: $e"
                    end
                end
                # No cache: keep the library somewhere the cleanup below does not
                # reach — and that outlives this process, since the module that
                # records the path may be loaded by a later one (#339 review).
                return _uncached_library_home(built)
            finally
                cleanup_cargo_project(project)
            end
        end
    end
end

"""
    _linkable_lib_target(cargo_toml) -> Bool

Whether a dependent crate can link this one as a Rust library: its `[lib]
crate-type` is absent (Cargo's default is `lib`, i.e. an rlib) or lists `lib`,
`rlib` or `dylib`. A `["cdylib"]`, `["staticlib"]` or `["proc-macro"]`-only
library has no target a `path` dependency can use, and Cargo builds the
dependent with a "provides no linkable target" warning followed by an
unresolved-crate error.
"""
function _linkable_lib_target(cargo_toml::AbstractDict)
    lib = get(cargo_toml, "lib", nothing)
    lib isa AbstractDict || return true
    types = get(lib, "crate-type", nothing)
    types === nothing && return true
    return any(t -> String(t) in ("lib", "rlib", "dylib"), types)
end

# Refuse a crate the wrapper could not depend on, naming the fix. Adding
# `"rlib"` next to `"cdylib"` leaves the Python extension exactly as it was.
function _require_linkable_lib_target(name::AbstractString, cargo_toml::AbstractDict)
    _linkable_lib_target(cargo_toml) && return nothing
    types = join((repr(String(t)) for t in cargo_toml["lib"]["crate-type"]), ", ")
    throw(RustError(
        "`$(name)` declares `[lib] crate-type = [$(types)]`, which provides no target another " *
        "Rust crate can link. The PyO3 wrapper crate RustCall generates depends on `$(name)` " *
        "as a Rust library, so it needs an `rlib` target: add \"rlib\" to the list " *
        "(`crate-type = [$(types), \"rlib\"]`). The Python extension module is unaffected."))
end

"""
    _wrapper_shaped_project(crate_path, subdir) -> (dir, lease)

A fresh directory for a Cargo project that stands in for the wrapper crate —
the generated wrapper itself, or the cfg probe — placed under
`crate_target_directory(crate, :pyo3_wrapper)/<subdir>/`, in RustCall's cache
and never in the crate, so a read-only crate can be wrapped (#486), and seeded
with the root-only inputs of the crate's own build, so Cargo resolves the
project the way it resolves the crate (#307 review):

* `.cargo/config.toml` is discovered from the working directory upwards, so
  every Cargo command on the project runs **in the crate's directory** and
  names the project with `--manifest-path`: it finds the crate's config exactly
  as a build in the crate does — a project run from elsewhere found nothing,
  and an item that exists only under the config's `rustflags` was a compile
  error in generated code;
* `Cargo.lock` is the root's, so the lockfile of the crate's Cargo root — the
  crate itself, or the workspace it is a member of (`_workspace_root_dir`) — is
  copied in; Cargo adds the project's own entry to the copy and pins everything
  else as the crate pinned it;
* `[patch]` is honoured only in the root manifest, so that root's table is
  carried over by `_root_patch_toml`, relative paths made absolute.

Both generated manifests declare an empty `[workspace]`: a project below a
workspace (a cache directory inside one, or the crate's own `target/` before
#486) would otherwise make Cargo climb to it and reject a crate it does not list
("believes it's in a workspace when it's not").

The claim comes before the directory: `_publish_shaped_project_lease` names the
project, locks its lease under a staging name and renames it into place, and
only then is the directory made (#437). A sweep therefore never sees a project
without its lock, so it needs no grace window. The returned `lease` is the held
stream (or `nothing` where there is no lock); pass both to
`_remove_shaped_project` when done.
"""
function _wrapper_shaped_project(crate_path::AbstractString, subdir::AbstractString)
    parent = joinpath(_crate_target!(crate_path, :pyo3_wrapper), String(subdir))
    mkpath(parent)
    _sweep_abandoned_projects(parent)
    dir = _new_shaped_project_dir(parent)
    lease = _publish_shaped_project_lease(parent, dir)
    try
        mkpath(joinpath(dir, "src"))
        lock = joinpath(_cargo_root_dir(crate_path), "Cargo.lock")
        # Its contents, not the file: `cp` keeps the mode, and the lockfile of
        # a read-only crate is read-only, while Cargo has to add the project's
        # own entry to this copy (#486).
        isfile(lock) && write(joinpath(dir, "Cargo.lock"), read(lock))
    catch
        # The claim is already held, so `_with_shaped_project` will never see
        # this project to clean it up: do it here, or the locked lease and the
        # partial tree outlive the failure and a sweep keeps calling them live
        # (#437 review).
        _remove_shaped_project(dir, lease)
        rethrow()
    end
    return dir, lease
end

"""
    _new_shaped_project_dir(parent) -> String

A unique, not-yet-created `project_<pid>_<random>` path under `parent`. The
directory is made only after its lease is published (`_wrapper_shaped_project`),
so no sweep can see an unclaimed project.
"""
function _new_shaped_project_dir(parent::AbstractString)
    token = basename(tempname(String(parent); cleanup = false))
    return joinpath(String(parent), "project_$(getpid())_$(token)")
end

"""
    _publish_shaped_project_lease(parent, dir) -> Union{IOStream, Nothing}

Take the claim on `dir` before it exists: create a staging lease under
`parent`, lock it, then rename it to `generation_lease_path(dir)`. The rename is
atomic and the file is already locked, so `<dir>.lease` is **never visible
unlocked** — the sweep asks the lock, never a timestamp (#437).

Returns the open, locked stream, or `nothing` where there is no lock to publish
(Windows, whose machine-wide process table decides instead, a file system
without advisory locking, or a locking error); the sweep then falls back to the
pid in the name. Only a lease this call actually holds is published: a stream
left unlocked — a transient lock failure, not a file system without locking —
would let a later sweep take a still-active project for abandoned (#437
review).
"""
function _publish_shaped_project_lease(parent::AbstractString, dir::AbstractString)
    Sys.iswindows() && return nothing
    tmp = joinpath(String(parent), ".rustcall-lease-" * basename(tempname(parent; cleanup = false)))
    io = try
        open(tmp, "w")
    catch e
        @debug "Could not stage a shaped-project lease" path = dir exception = e
        return nothing
    end
    state = try
        _try_lock_lease(io)
    catch e
        @debug "Could not lock a staged shaped-project lease" path = dir exception = e
        nothing
    end
    if state !== true
        # `false`: a name from `tempname`, ours alone, is already locked, so
        # locking is not advisory here. `nothing`: no lock, or a transient
        # error. Build without a claim, as before #425.
        close(io)
        rm(tmp; force = true)
        return nothing
    end
    try
        # Keep the lock on this exact file through publication. A copy
        # fallback would publish a different, unlocked file.
        Base.rename(tmp, generation_lease_path(dir))
    catch e
        @debug "Could not publish a shaped-project lease" path = dir exception = e
        close(io)
        rm(tmp; force = true)
        return nothing
    end
    return io
end

"""
    _with_shaped_project(f, crate_path, subdir)

Claim a wrapper-shaped project (`_wrapper_shaped_project`), hold its lease for
the duration of `f(dir)`, and remove it afterwards.

The lease is `<dir>.lease`, held with the same advisory lock the generation
copies use (`_try_lock_lease`). It is what makes the sweep safe across pid
namespaces: a project whose lease another process still holds is live even when
that process's pid means nothing here, and a project whose owner died — this
`finally` never ran — is left with a free lease and is swept (#425 review). The
claim is atomic (#437), so no grace window and no re-check are needed: the
directory cannot appear before the lock, and no sweep can take a held lease.
Where the file system offers no locking, the lease records nothing and the
sweep falls back to the pid in the name.
"""
function _with_shaped_project(f::Function, crate_path::AbstractString,
                              subdir::AbstractString)
    dir, lease = _wrapper_shaped_project(crate_path, subdir)
    try
        return f(dir)
    finally
        _remove_shaped_project(dir, lease)
    end
end

"""
    _remove_shaped_project(path, lease = nothing)

Remove a wrapper-shaped project and its lease file. The directory goes first,
while `lease` is still held, so a sweep — and an owner resuming from a pause —
cannot claim it in between; then the lock is released and the lease file
removed. Windows refuses to delete a file an open handle still holds, so the
lease file goes after the close.
"""
function _remove_shaped_project(path::AbstractString,
                                lease::Union{Nothing, IOStream} = nothing)
    try
        rm(path; recursive = true, force = true)
    finally
        if lease !== nothing
            close(lease)                     # releases the lock
        end
        rm(generation_lease_path(path); force = true)
    end
    return nothing
end

"""
    _sweep_abandoned_projects(parent) -> Int

Remove the generated projects under `parent` whose owner is gone.

A project is named `project_<owner pid>_<random>` and, while its owner works on
it, is claimed by a held `<project>.lease`. The claim is published atomically:
the lease is locked under a staging name and renamed into place
(`_publish_shaped_project_lease`) **before the directory exists**, so a visible
lease is always already locked (#437). A **held** lease keeps a project whatever
the name's pid says; a **free** lease means the owner is gone — the `finally`
that removes it did not run when the process was interrupted, and the cfg
probe's project can be hundreds of MB (measured on a crate with large path
dependencies, the probe wrote 538 MB before it was killed: #425) — and the
project is removed. There is no window in which an owner is still claiming a
visible project, so no age or grace window is consulted.

Where there is no lease — Windows, whose machine-wide process table decides
instead of a lease, a file system without advisory locking, or a pre-#437
directory — the pid in the name is consulted, and only a provably dead owner is
removed. `_process_alive` reads only the caller's pid namespace, but that is
exact on Windows and the only signal left on a lockless volume. Returns the
count.
"""
function _sweep_abandoned_projects(parent::AbstractString)
    isdir(parent) || return 0
    me = getpid()
    removed = 0
    for entry in readdir(parent)
        startswith(entry, "project_") || continue
        path = joinpath(parent, String(entry))
        if !isdir(path)
            # A lease whose project never appeared, because its owner died
            # between the claim and `mkdir`: remove it when its lock is free.
            endswith(entry, GENERATION_LEASE_SUFFIX) || continue
            _sweep_orphan_project_lease(path) && (removed += 1)
            continue
        end
        dir = path
        lease_path = generation_lease_path(dir)
        if isfile(lease_path)
            lease = try
                # Read/write but non-creating: some network file systems need a
                # writable descriptor for the exclusive lock, and `"r+"` still
                # fails rather than recreates a lease that just vanished (#437
                # review).
                open(lease_path, "r+")
            catch e
                @debug "Could not open a shaped-project lease" path = dir exception = e
                nothing
            end
            if lease !== nothing
                state = try
                    _try_lock_lease(lease)
                catch e
                    @debug "Could not lock a shaped-project lease" path = dir exception = e
                    nothing
                end
                if state === false
                    close(lease)                 # a live owner holds it
                    continue
                elseif state === true
                    # Free: the owner is gone. Remove the directory while the
                    # lock is still held, so no sweep — and no owner resuming
                    # from a pause — can interleave, then release and unlink the
                    # lease (`_remove_shaped_project`).
                    _remove_shaped_project(dir, lease)
                    removed += 1
                    continue
                end
                close(lease)                     # `nothing`: no advisory locking
            end
        end
        # No lease, or a file system without locking: consult the owner pid, and
        # only remove a provably dead owner.
        parts = split(entry, '_'; limit = 3)
        length(parts) >= 2 || continue
        pid = tryparse(Int, parts[2])
        pid === nothing && continue          # a pre-#425 name with no lease
        pid == me && continue
        _process_alive(pid) && continue
        _remove_shaped_project(dir)
        removed += 1
    end
    return removed
end

# Remove a `<project>.lease` whose directory does not exist. Its owner publishes
# the lease just before `mkdir`, so such a file is either live-and-paused (the
# lock is held) or abandoned; the lock answers which, exactly as it does for a
# whole project.
function _sweep_orphan_project_lease(lease_path::AbstractString)
    io = try
        open(lease_path, "r+")                # writable, for the lock
    catch
        return false                          # already gone
    end
    state = try
        _try_lock_lease(io)
    catch
        nothing
    end
    try
        state === true || return false
        # A Windows handle can prevent deletion. Windows owners use the pid
        # fallback and never publish a replacement claim here. On Unix keep
        # the lock through unlink so another sweep cannot take it first.
        Sys.iswindows() && close(io)
        rm(lease_path; force = true)
        return true
    finally
        isopen(io) && close(io)
    end
end

# The directory whose manifest is the Cargo root of a build of `crate_path`:
# the workspace root when the crate is a member, else the crate itself.
_cargo_root_dir(crate_path::AbstractString) =
    something(_workspace_root_dir(abspath(String(crate_path))), abspath(String(crate_path)))

# The root-only `[patch]` and `[replace]` tables of the crate's Cargo root as
# TOML text for a root manifest that lives elsewhere, every `path = ` entry
# rewritten to an absolute path; "" when the root has neither. `[replace]` is
# deprecated but remains valid Cargo input and is still used by older crates.
function _root_patch_toml(crate_path::AbstractString)
    root = _cargo_root_dir(crate_path)
    manifest = joinpath(root, "Cargo.toml")
    isfile(manifest) || return ""
    parsed = TOML.parsefile(manifest)
    patch = get(parsed, "patch", nothing)
    replacement = get(parsed, "replace", nothing)
    (patch isa AbstractDict && !isempty(patch)) ||
        (replacement isa AbstractDict && !isempty(replacement)) || return ""
    rewritten = Dict{String, Any}()
    if patch isa AbstractDict
        patched = Dict{String, Any}()
        for (source, entries) in patch
            entries isa AbstractDict || continue
            table = Dict{String, Any}()
            for (name, spec) in entries
                if spec isa AbstractDict && haskey(spec, "path")
                    spec = Dict{String, Any}(spec)
                    spec["path"] = abspath(joinpath(root, String(spec["path"])))
                end
                table[String(name)] = spec
            end
            patched[String(source)] = table
        end
        isempty(patched) || (rewritten["patch"] = patched)
    end
    if replacement isa AbstractDict
        replacements = Dict{String, Any}()
        for (package, spec) in replacement
            if spec isa AbstractDict && haskey(spec, "path")
                spec = Dict{String, Any}(spec)
                spec["path"] = abspath(joinpath(root, String(spec["path"])))
            end
            replacements[String(package)] = spec
        end
        isempty(replacements) || (rewritten["replace"] = replacements)
    end
    io = IOBuffer()
    println(io)
    TOML.print(io, rewritten)
    return String(take!(io))
end

"""
    _pyo3_wrapper_build_script(plan) -> String

The `build.rs` of a wrapper crate: the link options `pyo3_link_rustflags`
describes, spoken the way a build script speaks them — `cargo:rustc-link-search=
native=<dir>` for the interpreter's library directory and, where the platform
has an rpath, `cargo:rustc-link-arg=-Wl,-rpath,<dir>`; nothing for a
`:python_free` plan, which links no libpython. A build script reaches exactly
this crate's link step, which an environment `RUSTFLAGS` did not reliably do
(#307 review).
"""
function _pyo3_wrapper_build_script(plan::PyO3LinkPlan)
    (plan.mode === :link_libpython && !isempty(plan.rpath)) || return ""
    dir = escape_string(plan.rpath)
    io = IOBuffer()
    println(io, "// Generated by RustCall.jl for a PyO3 wrapper crate (#275 Phase 2).")
    println(io, "fn main() {")
    println(io, "    println!(\"cargo:rustc-link-search=native=", dir, "\");")
    # `link.exe` rejects `-Wl,-rpath` and Windows has no equivalent: there the
    # interpreter's DLL is opened before the wrapper when the module loads
    # (`plan.runtime_libraries`). Everywhere else the rpath is what lets the
    # cdylib find libpython when Julia loads it (#294 review).
    Sys.iswindows() || println(io, "    println!(\"cargo:rustc-link-arg=-Wl,-rpath,", dir, "\");")
    println(io, "}")
    return String(take!(io))
end

"""
    PYO3_DISPATCHER_MINIMUM

The oldest PyO3 a **dispatcher-using** wrapper can be generated against (#370).

A wrapper that reaches Python — a defaulted callable, or a class made
Python-owned by inheritance — is emitted with `Python::initialize` and
`Python::attach`. Those names arrived in PyO3 0.26; 0.25 and earlier spell the
same operations `pyo3::prepare_freethreaded_python` and `Python::with_gil`, so
the generated source does not compile against them. Determined by reading the
`marker.rs` of 0.24, 0.25 and 0.26 rather than from the changelog.

Everything else RustCall generates for a PyO3 crate calls the crate's own
functions and is unaffected, which is why the floor is checked only where the
dispatcher is actually used.
"""
const PYO3_DISPATCHER_MINIMUM = v"0.26"

"""
    _require_dispatcher_pyo3_version(version, crate_name)

Refuse a dispatcher-using wrapper whose PyO3 predates
`PYO3_DISPATCHER_MINIMUM`, naming the version, the floor and the way out.

Before this, generation succeeded and the *wrapper build* failed with rustc
errors about `Python::attach` — an error about generated code the user never
wrote, for a crate that is otherwise wrappable (#370).
"""
function _require_dispatcher_pyo3_version(version::AbstractString,
                                          crate_name::AbstractString)
    parsed = tryparse(VersionNumber, String(version))
    # An unparseable version is not evidence of anything; the build will say so
    # far better than a guess here would.
    parsed === nothing && return nothing
    parsed >= PYO3_DISPATCHER_MINIMUM && return nothing
    throw(RustError(
        "`$(crate_name)` resolves pyo3 $(version), and this wrapper needs at least " *
        "$(PYO3_DISPATCHER_MINIMUM). The crate has a defaulted callable or an " *
        "inherited `#[pyclass]`, so its wrapper calls Python through " *
        "`Python::initialize` / `Python::attach`; those names arrived in pyo3 " *
        "$(PYO3_DISPATCHER_MINIMUM), and earlier releases spell them " *
        "`pyo3::prepare_freethreaded_python` / `Python::with_gil` (#370).\n" *
        "Either raise the crate's pyo3 dependency to $(PYO3_DISPATCHER_MINIMUM) " *
        "or later, or wrap it without the items that need the dispatcher — a " *
        "`#[pyfunction]` with no defaults and a `#[pyclass]` with no `extends` " *
        "are generated as direct calls and work on older pyo3."))
end

"""
    generate_pyo3_wrapper_cargo_toml(info::CrateInfo, plan::PyO3LinkPlan) -> String

The `Cargo.toml` of a #275 Phase-2 wrapper crate.

The dependency entry comes from `pyo3_dependency_toml`, which is the only place
a **dependency's** default features can be switched off — `cargo build
--no-default-features` applies to the package being built, i.e. the wrapper.
Most wrappers need only the target crate and `std`. A wrapper that calls PyO3's
dispatcher also gets an exact-version, macros-only `rustcall_pyo3` alias; the
alias keeps generated paths stable without unifying against a different PyO3
release.
"""
function generate_pyo3_wrapper_cargo_toml(info::CrateInfo, plan::PyO3LinkPlan;
                                         wrapper_name::AbstractString = "$(info.name)_rustcall_wrapper",
                                         python_dispatch::Bool = false,
                                         target_identifier::AbstractString = "",
                                         target_renamed::Bool = false,
                                         pyo3_dependency = (; version = "", source = "",
                                                            dir = ""))
    lines = String[
        "# Generated by RustCall.jl for the PyO3 crate `$(info.name)` (#275 Phase 2).",
        "# Link plan: $(plan.mode) — $(plan.reason)",
        "[package]",
        "name = \"$(wrapper_name)\"",
        "version = \"0.1.0\"",
        "edition = \"2021\"",
        "",
        "[lib]",
        "crate-type = [\"cdylib\"]",
        "",
        "# A root of its own: were the wrapper below a workspace, Cargo would climb",
        "# to it and reject a crate it does not list (#307 review).",
        "[workspace]",
        "",
        # Cargo keys an ordinary dependency table on the **package** name, which
        # is not the crate identifier: a `-` in the name, or a `[lib] name` of
        # its own, makes the two differ. Only a rename replaces the key, and
        # then `package =` carries the real name.
        rstrip(target_renamed ?
               pyo3_dependency_toml(plan, target_identifier, info.path;
                                    package = String(info.name)) :
               pyo3_dependency_toml(plan, info.name, info.path)),
    ]
    if python_dispatch
        isempty(pyo3_dependency.version) && throw(RustError(
            "the generated wrapper needs PyO3's dispatcher, but Cargo metadata did not " *
            "identify the target crate's direct pyo3 version"))
        _require_dispatcher_pyo3_version(pyo3_dependency.version, info.name)
        # The *same* package the crate resolved, by source and not only by
        # version (#370).
        append!(lines, _pyo3_alias_toml(pyo3_dependency))
    end
    # The generated wrappers take their quiet-panic boundary guard from this
    # crate rather than defining the hook items here: this wrapper links the
    # same rlib as the crate it wraps, so a second `#[no_mangle]`
    # `__rustcall_install_panic_hook` in this `cdylib` would be a duplicate
    # symbol — and would split the image's wrappers across two depth counters,
    # neither of which the one installed hook could see in full (#304). Declared
    # as its own table so it cannot collide with `pyo3_dependency_toml`'s block.
    append!(lines, [
        "",
        "[dependencies.rustcall_julia_macros]",
        "path = \"$(escape_toml_string(rustcall_runtime_crate_path()))\"",
    ])
    append!(lines, ["", "[profile.release]", "opt-level = 3"])
    # Pinned for the same reason every RustCall build pins it: the generated
    # `catch_unwind` boundary can only catch a panic that unwinds (#244).
    panic_line = cargo_profile_panic_line(crate_wrapper_policy())
    panic_line === nothing || push!(lines, panic_line)
    return join(lines, "\n") * "\n"
end


"""
    _resolved_pyo3_dependency(crate_path, plan) -> NamedTuple

The pyo3 package the target crate actually resolves, as
`(; version, source, dir)`.

`source` is Cargo's own spelling — `registry+...`, `git+...`, or empty for a
path dependency — and `dir` is the directory of the resolved package's
manifest. Both are needed, not just the version: the wrapper's `rustcall_pyo3`
alias has to name the **same** package, and a version-only alias silently
resolves a second copy from crates.io whenever the crate gets pyo3 from a path
or a git checkout. Two pyo3 instances in one build is not a duplicate-work
problem: the target's macro metadata carries types from its instance while the
generated dispatcher supplies `Python` and the traits from the other, so the
defaults and inherited classes do not build (#370).

All-empty when Cargo could not be asked, or when the crate resolves more than
one pyo3, in which case nothing is claimed.
"""
_resolved_pyo3_dependency(crate_path::AbstractString, plan::PyO3LinkPlan) =
    _resolved_pyo3_dependency(BuildEnvSnapshot(), crate_path, plan)

function _resolved_pyo3_dependency(snapshot::BuildEnvSnapshot, crate_path::AbstractString,
                                   plan::PyO3LinkPlan)
    empty_result = (; version = "", source = "", dir = "")
    manifest = realpath(joinpath(String(crate_path), "Cargo.toml"))
    metadata = try
        # `--filter-platform` makes Cargo prune the resolve graph to the
        # platform the wrapper is actually built for, so a
        # `[target.'cfg(...)'.dependencies]` edge survives exactly when it is
        # live. Deciding that here would mean evaluating `cfg` predicates in
        # Julia; Cargo already knows.
        #
        # Run it **from the crate**, like the cfg probe and the wrapper build.
        # Cargo discovers `.cargo/config.toml` by walking up from its working
        # directory, and `--manifest-path` does not move that root: a crate
        # whose config names a private registry, replaces a source, or carries
        # credentials would otherwise be resolved from wherever Julia happens to
        # have been started — failing, or naming a different source than the
        # build will use, and either way caught below as "no pyo3" and turned
        # into a refusal of every dispatcher-using wrapper (#392 review).
        #
        # The environment is the build's snapshot (#481). Nothing the probe adds
        # to it (`CARGO_TARGET_DIR`, the panic profile, `PYO3_PYTHON`) takes part
        # in resolving a dependency graph; the configuration that does is what
        # the working directory reaches.
        env = snapshot_env(snapshot)
        parse_json(read(cargo_command(`metadata $(_cargo_network_args(env)) --format-version=1 --manifest-path $manifest --filter-platform $(get_default_target()) $(plan.feature_flags)`,
                                      env; dir = dirname(manifest)), String))
    catch e
        @debug "Could not resolve the target crate's pyo3 package" crate_path exception = e
        return empty_result
    end
    target = only(p for p in metadata["packages"] if realpath(p["manifest_path"]) == manifest)
    node = only(n for n in metadata["resolve"]["nodes"] if n["id"] == target["id"])
    package_by_id = Dict(p["id"] => p for p in metadata["packages"])
    found = NamedTuple[]
    for dep in node["deps"]
        package = package_by_id[dep["pkg"]]
        package["name"] == "pyo3" || continue
        # The *normal* edge only. A crate may also take pyo3 as a
        # `[build-dependencies]` or `[dev-dependencies]` entry — a different
        # version by construction, and neither is linked into the wrapper —
        # and both appear here: collecting edges by package name alone made an
        # unambiguous crate look like it resolved several pyo3s, and the
        # dispatcher then refused to generate for want of a version (#392
        # review). A `dep_kinds` entry with a null `kind` is the normal
        # dependency. Its `target` is *not* examined: `--filter-platform` above
        # has already dropped the target-conditional edges that are not live,
        # and requiring a null target here instead discarded every crate whose
        # pyo3 sits under `[target.'cfg(unix)'.dependencies]` — a shape that
        # links pyo3 perfectly normally on Unix.
        kinds = get(dep, "dep_kinds", nothing)
        # `dep_kinds` is absent from very old `cargo metadata` output; there is
        # nothing to filter on then, so the edge is taken as it was before.
        normal = kinds === nothing || isempty(kinds) ||
                 any(k -> get(k, "kind", nothing) === nothing, kinds)
        normal || continue
        source = get(package, "source", nothing)
        push!(found, (; version = String(package["version"]),
                      source = source === nothing ? "" : String(source),
                      dir = dirname(String(package["manifest_path"]))))
    end
    unique!(found)
    return length(found) == 1 ? only(found) : empty_result
end

"""
    CRATES_IO_SOURCES

The `source` spellings Cargo uses for crates.io, the one registry a generated
dependency can name with a bare version requirement.

Cargo reports the registry protocol it used, and the sparse protocol has been
the default since 1.70, so both spellings occur.

Compared for **equality**, never as a prefix: a custom registry whose URL merely
begins with one of these — `...crates.io-index-mirror` — would otherwise be
taken for crates.io and aliased by bare version, which is the second-instance
failure the refusal exists to prevent (#392 review).
"""
const CRATES_IO_SOURCES = ("registry+https://github.com/rust-lang/crates.io-index",
                           "sparse+https://index.crates.io/")

"""
    _git_dependency_keys(source) -> Vector{String}

The `git = ...` dependency keys that reproduce Cargo's git `source` string
**exactly**, selector included.

A git source is `git+<url>[?<selector>]#<commit>`, and the selector is part of
the package's identity: `git+URL?branch=main` and `git+URL?rev=SHA` are two
different sources to Cargo *even when they resolve to the same commit*. So the
selector is copied as it stands and the commit is **not** turned into a `rev` —
pinning that way would create the second pyo3 instance this is here to avoid
(#392 review). The commit does not need repeating: the wrapper is seeded with
the target crate's own `Cargo.lock` (`_wrapper_shaped_project`), which pins it.
"""
function _git_dependency_keys(source::AbstractString)
    rest = source[5:end]
    hash_at = findlast('#', rest)
    hash_at === nothing || (rest = rest[1:(hash_at - 1)])
    url = rest
    selector = ""
    query_at = findfirst('?', rest)
    if query_at !== nothing
        url = rest[1:(query_at - 1)]
        selector = rest[(query_at + 1):end]
    end
    keys = ["git = \"$(escape_toml_string(url))\""]
    isempty(selector) && return keys
    key, _, value = partition_first(selector, '=')
    if !(key in ("branch", "tag", "rev")) || isempty(value)
        throw(RustError(
            "the target crate resolves pyo3 from the git source $(source), whose " *
            "`$(selector)` selector RustCall does not know how to reproduce. " *
            "Reproducing it exactly is what keeps Cargo from treating the " *
            "wrapper's alias as a second package (#370)."))
    end
    push!(keys, "$(key) = \"$(escape_toml_string(value))\"")
    return keys
end

"""
    partition_first(text, delimiter) -> (before, found, after)

Split `text` at the first `delimiter`. `found` is `false` when there is none, in
which case `before` is all of `text`.
"""
function partition_first(text::AbstractString, delimiter::Char)
    at = findfirst(delimiter, text)
    at === nothing && return (String(text), false, "")
    return (String(text[1:(at - 1)]), true, String(text[(at + 1):end]))
end

"""
    _pyo3_alias_toml(dependency) -> Vector{String}

The `[dependencies.rustcall_pyo3]` table naming the *same* pyo3 package the
target crate resolved (`_resolved_pyo3_dependency`).

A crates.io package is pinned by exact version and a path dependency by its
directory. A git dependency repeats Cargo's source exactly, selector included
(`_git_dependency_keys`), and not the resolved commit: `git+URL?branch=main`
pinned as `rev = <sha>` would be a second source to Cargo, and the commit is
pinned by the target crate's `Cargo.lock` the wrapper is seeded with. A
package from any other registry raises `RustError`, because a bare version
would select crates.io's pyo3 instead (#370, #392 review).
"""
function _pyo3_alias_toml(dependency)
    lines = ["", "[dependencies.rustcall_pyo3]", "package = \"pyo3\""]
    source = dependency.source
    if startswith(source, "git+")
        append!(lines, _git_dependency_keys(source))
    elseif isempty(source)
        # A path dependency: name the directory Cargo resolved, so the alias is
        # the very same package rather than a registry release that happens to
        # share its version.
        push!(lines, "path = \"$(escape_toml_string(dependency.dir))\"")
    elseif source in CRATES_IO_SOURCES
        push!(lines, "version = \"=$(dependency.version)\"")
    else
        # A registry that is not crates.io. A bare `version` would select
        # crates.io and hand the wrapper a *different* pyo3 — the very failure
        # this function exists to prevent — and the alternative, `registry =
        # "<name>"`, needs a name from the user's Cargo configuration that
        # nothing in the metadata gives us. Refuse rather than silently build
        # against the wrong package (#370, #392 review).
        throw(RustError(
            "the target crate resolves pyo3 $(dependency.version) from $(source), " *
            "and RustCall cannot name that registry in the generated wrapper: a " *
            "plain version requirement would select crates.io and put a second " *
            "pyo3 in the build, whose `Python` and traits would not match the " *
            "types in your crate's macro metadata.\n" *
            "Depend on pyo3 from crates.io, or by `path` or `git`, for the items " *
            "that need RustCall's dispatcher (a defaulted callable, or a " *
            "`#[pyclass(extends = ...)]`)."))
    end
    append!(lines, ["default-features = false", "features = [\"macros\"]"])
    return lines
end
