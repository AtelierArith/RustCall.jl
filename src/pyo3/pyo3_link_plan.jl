# ----------------------------------------------------------------------------
# Phase 1.5: can a wrapper crate be linked and loaded at all?
# ----------------------------------------------------------------------------

"""
    PyO3LinkPlan

One candidate build of a wrapper crate against a PyO3 crate: which Cargo
features it uses, whether the resulting cdylib can be linked and loaded, and the
configuration to scan the crate under (#275 Phase 1.5).

# Fields
- `mode::Symbol`: one of

  | mode | meaning |
  | --- | --- |
  | `:python_free` | pyo3 is not in the resolved dependency graph of this build, so nothing links libpython |
  | `:link_libpython` | pyo3 is resolved: the wrapper cdylib hard-links libpython and only loads if the interpreter's library directory is on the runtime search path |
  | `:unlinkable` | pyo3's resolved features include `extension-module`: the wrapper cdylib cannot be loaded (it does not link on macOS, and fails `dlopen` on Linux) |

- `feature_flags::Vector{String}`: the Cargo flags that select this build
  (`[]`, `["--no-default-features"]`, `["--all-features"]`).
- `crate_features::Vector{String}`: the root package's features **as Cargo
  resolved them** under those flags.
- `pyo3_features::Vector{String}`: pyo3's resolved features, empty when pyo3 is
  not in the graph. `extension-module` here is what makes a build
  `:unlinkable`.
- `dependency_default_features::Bool`: what the wrapper's
  `[dependencies.<crate>]` entry must set. `false` is how a target crate's
  default features are switched off — the `cargo build --no-default-features`
  **flag applies to the package being built**, i.e. the wrapper, and does not
  reach a dependency's defaults.
- `cfg_text::String`: `rustc --print cfg` for this build, or `""` when Cargo
  could not answer. `scan_report` hands it to the extractor so `#[cfg]` and
  `#[cfg_attr]` are evaluated by the real evaluator and the manifest contains
  exactly the items this build has.
- `interpreter::String`: the interpreter a `:link_libpython` build pins
  `PYO3_PYTHON` to, decided together with `rpath` by `python_link_source` so
  the two never name different Pythons; `""` when none could be identified
  (pyo3 then picks for itself). Part of the wrapper's artifact identity.
- `interpreter_config::String`: what that interpreter *is* — implementation,
  version, ABI tag, the library it links, its `LIBDIR`, pointer width — as one
  line the interpreter itself reported (`_python_interpreter_fingerprint`). Also
  part of the identity, so a Python upgraded in place behind the same path, or
  a retargeted symlink, is a different wrapper rather than a stale cache hit
  (#307 review; the analogue of `artifact_compiler_identity` for `rustc`).
- `runtime_libraries::Vector{String}`: the libraries the wrapper imports by
  name that the loader would not find on its own, opened before it when the
  generated module loads — on Windows, which has no rpath, the interpreter's
  own `python3xy.dll` (`_python_runtime_libraries`); empty elsewhere.
- `resolved::Bool`: whether Cargo answered. `false` means the plan is the
  conservative reading of `Cargo.toml` described below.
- `reason::String`: why this mode was chosen, in words.
- `build_inputs::Vector{String}`: target-package paths declared by its build
  script with `rerun-if-changed`, resolved against the package root.

# Cargo resolves the features, RustCall does not

Feature activation is transitive, target-dependent, and renameable
(`python = { package = "pyo3" }`), and a `#[cfg]` predicate has Boolean
structure (`all`, `any`, `not`). Reimplementing any of that in Julia gets it
wrong in a new way for every crate shape, so the plan asks Cargo instead:
`cargo tree -e features` gives the resolved feature set of the root package and
of pyo3 itself, and `cargo rustc -- --print cfg` gives the configuration the
crate scan then runs under, in strict mode.

When Cargo cannot answer — it is not installed, or the crate does not resolve —
the plan falls back to a deliberately **conservative** read of `Cargo.toml`
that does no resolution at all: any pyo3 declaration listing `extension-module`
is `:unlinkable`, any other pyo3 declaration is `:link_libpython`, and only a
crate with no pyo3 declaration at all is `:python_free`. `resolved` is `false`
and `reason` says so.

# Why `:link_libpython` exists

Disabling `extension-module` is **not** enough to get a Python-free build:
verified in the #275 MWE, any build whose graph contains pyo3 links libpython,
and the resulting cdylib fails to `dlopen` unless the loader can find it. The
only genuinely Python-free build is one in which pyo3 is not resolved at all.

# Why "optional pyo3" is rare

`#[cfg_attr(feature = "python", ...)]` works for the item attributes
(`pyfunction`, `pyclass`, `pymethods`) but **not** for the inner ones (`new`,
`staticmethod`, `getter`, `setter`, `pyo3(get, set)`): the outer macro runs
before `cfg_attr` expands, so rustc reports `cannot find attribute 'new' in
this scope`. Real crates therefore make pyo3 mandatory, which makes
`:link_libpython` the common case rather than the exception.
"""
struct PyO3LinkPlan
    mode::Symbol
    feature_flags::Vector{String}
    rpath::String
    reason::String
    dependency_default_features::Bool
    pyo3_features::Vector{String}
    crate_features::Vector{String}
    cfg_text::String
    resolved::Bool
    interpreter::String
    interpreter_config::String
    runtime_libraries::Vector{String}
    build_env::Union{Nothing, Dict{String, String}}
    build_inputs::Vector{String}
end

function PyO3LinkPlan(mode::Symbol, feature_flags::Vector{String}, rpath::String,
                      reason::String, dependency_default_features::Bool = true;
                      pyo3_features::Vector{String} = String[],
                      crate_features::Vector{String} = String[],
                      cfg_text::String = "", resolved::Bool = false,
                      interpreter::String = "", interpreter_config::String = "",
                      runtime_libraries::Vector{String} = String[],
                      build_env::Union{Nothing, Dict{String, String}} = nothing,
                      build_inputs::Vector{String} = String[])
    PyO3LinkPlan(mode, feature_flags, rpath, reason, dependency_default_features,
                 pyo3_features, crate_features, cfg_text, resolved, interpreter,
                 interpreter_config, runtime_libraries, build_env, build_inputs)
end

"""
    pyo3_dependency_toml(plan, name, path) -> String

The `[dependencies.<name>]` entry a Phase-2 wrapper crate must write for `plan`
to hold. This is where `dependency_default_features` takes effect: nothing on
the `cargo build` command line can turn off a *dependency's* default features.
"""
function pyo3_dependency_toml(plan::PyO3LinkPlan, name::AbstractString, path::AbstractString;
                              package::AbstractString = "")
    io = IOBuffer()
    println(io, "[dependencies.", name, "]")
    # A renamed dependency: `name` is what the generated Rust says, `package`
    # is what Cargo resolves (`wrapper_target_identifier`).
    isempty(package) || println(io, "package = ", repr(String(package)))
    println(io, "path = ", repr(String(path)))
    plan.dependency_default_features || println(io, "default-features = false")
    isempty(plan.crate_features) ||
        println(io, "features = [", join((repr(f) for f in plan.crate_features), ", "), "]")
    return String(take!(io))
end

"""
    pyo3_link_plan(crate_path; features = String[], default_features = true,
                   release = true) -> PyO3LinkPlan

The plan for building a wrapper crate against `crate_path` **under a given
feature set**, which is named the way Cargo and `@rust_crate` name one:
`features` are extra crate features to enable, `default_features = false` is
`--no-default-features`. The default is the crate's own default features.

`release` is the profile the wrapper will be built with, and the cfg probe
follows it: `debug_assertions` is set in a debug build and not in a release
one, so a `#[cfg(debug_assertions)]` item scanned under the other profile would
be decided the wrong way round (#307 review).

The plan is for that set only — it does not go looking for a better one. Use
`pyo3_feature_candidates` to see which features activate pyo3 and which pull
`extension-module`, then ask for the set you want.

# Worked example

```toml
[features]
default = ["extension"]
python = ["dep:pyo3"]
extension = ["python", "pyo3/extension-module"]
```

The default build is `:unlinkable` (`extension` pulls `extension-module`), and
so is `--all-features`. `default_features = false` alone is `:python_free` but
compiles none of the crate's `#[cfg(feature = "python")]` API. The build that
works is the one a person picks from the candidates:

```julia
RustCall.pyo3_feature_candidates(crate)
# ("python",    activates_pyo3 = true,  extension_module = false)
# ("extension", activates_pyo3 = true,  extension_module = true)

plan = RustCall.pyo3_link_plan(crate; features = ["python"], default_features = false)
plan.mode   # :link_libpython
```
"""
function pyo3_link_plan(crate_path::AbstractString; features::Vector{String} = String[],
                        default_features::Bool = true, release::Bool = true,
                        snapshot::BuildEnvSnapshot = BuildEnvSnapshot())
    manifest_path = joinpath(String(crate_path), "Cargo.toml")
    isfile(manifest_path) ||
        throw(RustError("Cargo.toml not found in: $(crate_path)"))
    flags = _pyo3_feature_flags(features, default_features)
    # Every probe of the plan — the feature graph, the interpreter, the cfg —
    # under the one environment the build that follows uses (#481).
    plan = _pyo3_resolved_plan(snapshot, crate_path, flags; release = release,
                               features = features, default_features = default_features)
    plan === nothing || return plan
    return _pyo3_conservative_plan(_declaration_manifest(crate_path); flags = flags,
                                   features = features, default_features = default_features,
                                   snapshot = snapshot)
end

"""
    pyo3_feature_candidates(crate_path) -> Vector{NamedTuple}

Which of the crate's own features activate pyo3, and which of those also pull
`extension-module` — answered by Cargo, one resolution per feature:

```julia
[(feature = "python",    activates_pyo3 = true,  extension_module = false),
 (feature = "extension", activates_pyo3 = true,  extension_module = true)]
```

A feature that does not reach pyo3 at all is not listed. Empty when the crate
has no `[features]` table, or when Cargo cannot resolve it — which is not the
same as "no feature activates pyo3", so check `pyo3_link_plan(...).resolved`
before reading anything into an empty list.
"""
function pyo3_feature_candidates(crate_path::AbstractString;
                                 snapshot::BuildEnvSnapshot = BuildEnvSnapshot())
    manifest_path = joinpath(String(crate_path), "Cargo.toml")
    isfile(manifest_path) ||
        throw(RustError("Cargo.toml not found in: $(crate_path)"))
    features = get(TOML.parsefile(manifest_path), "features", Dict{String, Any}())
    features isa AbstractDict || return NamedTuple[]

    out = NamedTuple[]
    for name in sort(collect(keys(features)))
        name == "default" && continue
        resolved = _cargo_resolved_features(snapshot, crate_path;
                                            features = [String(name)], default_features = false)
        resolved === nothing && continue
        _, pyo3_features, pyo3_active = resolved
        pyo3_active || continue
        push!(out, (feature = String(name), activates_pyo3 = true,
                    extension_module = "extension-module" in pyo3_features))
    end
    return out
end

"""
    _pyo3_feature_flags(features, default_features) -> Vector{String}

The Cargo flags naming a feature set: `--no-default-features` and
`--features a,b`, in the spelling `cargo build` takes.
"""
_pyo3_feature_flags(features::Vector{String}, default_features::Bool) =
    _cargo_feature_args(features, default_features)

"""
    _pyo3_resolved_plan(crate_path, flags; release = true) -> Union{PyO3LinkPlan, Nothing}

Ask Cargo what a build of `crate_path` under `flags` resolves to, and turn the
answer into a plan. `nothing` when Cargo is unavailable or the crate does not
resolve — the caller then falls back to `_pyo3_conservative_plan`. The cfg
probe runs the crate **as a wrapper's dependency**, under the profile the
wrapper will be built with (`_wrapper_probe_cfg_text`).
"""
function _pyo3_resolved_plan(snapshot::BuildEnvSnapshot, crate_path::AbstractString,
                             flags::Vector{String};
                             release::Bool = true, features::Vector{String} = String[],
                             default_features::Bool = true)
    resolved = _cargo_resolved_features(snapshot, crate_path; features = features,
                                        default_features = default_features)
    resolved === nothing && return nothing
    crate_features, pyo3_features, pyo3_active = resolved
    # The interpreter is decided *before* the probe, because the probe runs
    # under it: the wrapper build pins `PYO3_PYTHON` to the plan's interpreter,
    # and the crate's `pyo3-build-config` derives `Py_3_x` cfgs from it, so a
    # probe under another Python describes a build the wrapper never makes
    # (#307 review). Only a build that links libpython has one to pin.
    links_python = pyo3_active &&
                   !("extension-module" in pyo3_features && !extension_module_is_linkable())
    rpath, interpreter, interpreter_config =
        links_python ? _python_link_source_or_empty(snapshot) : ("", "", "")
    context = _wrapper_probe_context(crate_path, snapshot_env(snapshot); features = features,
                                       default_features = default_features, release = release,
                                       interpreter = interpreter)
    cfg_text = context.cfg_text
    # `cargo tree` answered but `cargo rustc -- --print cfg` did not: the plan
    # knows the feature graph and nothing about the configuration the build
    # compiles under, so the scan cannot be run in strict mode. Saying
    # `resolved = true` here made `scan_report` fall back to a lenient scan
    # without ever saying so (#294 review).
    if isempty(cfg_text)
        return _pyo3_unresolved_cfg_plan(snapshot, crate_path, flags, crate_features,
                                         pyo3_features, pyo3_active)
    end

    label = isempty(flags) ? "the crate's default features" : join(flags, " ")
    no_defaults = "--no-default-features" in flags

    if !pyo3_active
        return PyO3LinkPlan(:python_free, copy(flags), "",
                            "with $(label), Cargo does not resolve pyo3 at all, so the wrapper " *
                            "links no libpython", !no_defaults;
                            crate_features = crate_features, cfg_text = cfg_text, resolved = true,
                            build_env = context.build_env, build_inputs = context.build_inputs)
    end

    if "extension-module" in pyo3_features && !extension_module_is_linkable()
        return PyO3LinkPlan(:unlinkable, copy(flags), "",
                            "with $(label), pyo3 resolves with the `extension-module` feature, " *
                            "which leaves libpython's symbols to the Python interpreter that " *
                            "imports the module. A wrapper cdylib is not loaded that way: on " *
                            "macOS it does not even link, and on Linux it links but fails to " *
                            "dlopen under both RTLD_NOW and RTLD_LAZY (undefined symbol: " *
                            "_Py_Dealloc). `pyo3_feature_candidates` lists the features that " *
                            "activate pyo3 without it", !no_defaults;
                            pyo3_features = pyo3_features, crate_features = crate_features,
                            cfg_text = cfg_text, resolved = true, build_env = context.build_env,
                            build_inputs = context.build_inputs)
    end

    detail = isempty(rpath) ?
        " — and the interpreter's library directory could not be located (tried " *
        "RUSTCALL_PYTHON_LIBDIR, python3-config --ldflags and sysconfig LIBDIR)" :
        "; $(rpath) is put on the linker's search path at wrapper-build time" *
        (Sys.iswindows() ? " (Windows has no rpath: the interpreter's DLL is opened before " *
                           "the wrapper when the module loads)" :
                           " and recorded as an rpath")
    extension_note = "extension-module" in pyo3_features ?
        ". On Windows pyo3 still links the interpreter's import library with " *
        "`extension-module`, so this build is linkable where a Unix one would not be" : ""
    return PyO3LinkPlan(:link_libpython, copy(flags), rpath,
                        "with $(label), Cargo resolves pyo3, so the wrapper cdylib links " *
                        "libpython$(detail)$(extension_note)", !no_defaults;
                        pyo3_features = pyo3_features, crate_features = crate_features,
                        cfg_text = cfg_text, resolved = true, interpreter = interpreter,
                        interpreter_config = interpreter_config,
                        runtime_libraries = _python_runtime_libraries(snapshot, interpreter),
                        build_env = context.build_env, build_inputs = context.build_inputs)
end

"""
    _wrapper_probe_cfg_text(crate_path, env; features, default_features, release) -> String

`rustc --print cfg` for `crate_path` **as the dependency of a wrapper crate**,
which is how a Phase-2 wrapper compiles it.

Probing the crate as its own Cargo root (`_crate_build_cfg_text`) applied the
crate's *own* `[profile.*]` — its `debug-assertions`, its `panic`, its overflow
checks — which Cargo ignores for a dependency and which the wrapper's root
profile replaces (RustCall pins `panic = "unwind"` there, #244). A
`#[cfg(debug_assertions)]` item was therefore scanned in and compiled out, or
the reverse, and a generated call to it failed to resolve (#307 review).

The probe project has the wrapper's shape: a `cdylib` root depending on the
crate by path, with the requested feature set in its `[dependencies]` entry —
the only place a dependency's features can be named; `cargo rustc --features`
is refused for a package outside the workspace — and the profile lines the
generated wrapper carries. It lives under RustCall's cache
(`_wrapper_shaped_project`, never the crate's own `target/`, #486) with the
crate's lockfile and `[patch]` table, and Cargo runs **from the crate**,
naming the probe by `--manifest-path`, so the crate's `.cargo/config.toml`,
pins and overrides apply to the probe as to the wrapper; and it runs under the
wrapper policy's environment (`_cargo_panic_env`), so an inherited
`CARGO_PROFILE_*_PANIC` cannot make it describe a build the wrapper never
makes. Then `cargo rustc -p <crate> --lib -- --print cfg`. The build cache is
the wrapper's, `crate_target_directory(crate, :pyo3_wrapper)`, so Cargo still
reuses compiled dependencies, but the cfg answer itself is not memoized: build scripts can
observe inputs outside a stable digest (#291). `""` means Cargo did not
answer.

`interpreter`, when given, is pinned in `PYO3_PYTHON` for the probe exactly as
the wrapper build pins it (`_wrapper_probe_env`), so a crate whose build script
derives `Py_3_x` cfgs through `pyo3-build-config` is probed for the Python the
wrapper is built against, not the one pyo3 would find on its own.

`env` is the environment of the build the probe describes — a snapshot's
(`snapshot_env`) or a record's (`_record_build_subprocess_env`) — and every
Cargo command of the probe runs under it, with the wrapper policy's pins on top
(#481). The forms without it take a snapshot of `ENV` now.
"""
function _wrapper_probe_cfg_text(crate_path::AbstractString, env::AbstractDict;
                                 kwargs...)
    _wrapper_probe_context(crate_path, env; kwargs...).cfg_text
end

_wrapper_probe_cfg_text(crate_path::AbstractString; kwargs...) =
    _wrapper_probe_cfg_text(crate_path, snapshot_env(BuildEnvSnapshot()); kwargs...)

_wrapper_probe_context(crate_path::AbstractString; kwargs...) =
    _wrapper_probe_context(crate_path, snapshot_env(BuildEnvSnapshot()); kwargs...)

function _wrapper_probe_context(crate_path::AbstractString, base_env::AbstractDict;
                                 features::Vector{String} = String[],
                                 default_features::Bool = true, release::Bool = true,
                                 interpreter::AbstractString = "")
    path = abspath(String(crate_path))
    package = _cargo_package_name(path)
    isempty(package) && return (cfg_text = "", build_env = nothing, build_inputs = String[])
    probe = () -> begin
        try
            # With the crate's lockfile and `[patch]`, run from the crate, so
            # the probe resolves as the wrapper will (`_with_shaped_project`),
            # and with a lease the sweep in another process can see (#425).
            _with_shaped_project(path, "rustcall-pyo3-probe") do dir
                write(joinpath(dir, "src", "lib.rs"), "")
                write(joinpath(dir, "Cargo.toml"),
                      _probe_cargo_toml(package, path, features, default_features) *
                      _root_patch_toml(path))
                flag = release ? `--release` : ``
                # The environment the real build runs under: the wrapper policy
                # pins unwinding there (`_cargo_panic_env`), so an inherited
                # `CARGO_PROFILE_RELEASE_PANIC=abort` must not reach the probe
                # either — a `#[cfg(panic = "...")]` item would be scanned for
                # the opposite build (#307 review).
                env = _wrapper_probe_env(base_env, path, release, interpreter)
                # `--offline` under `RUSTCALL_OFFLINE` on every Cargo command
                # of the probe, as on the build it describes (#461).
                network = _cargo_network_args(env)
                # Run from the crate, naming the probe by its manifest: Cargo
                # finds `.cargo/config.toml` from its working directory, and
                # the probe project lives under RustCall's cache (#486).
                manifest = joinpath(dir, "Cargo.toml")
                cmd = cargo_command(`rustc -q $flag $network --message-format=json --manifest-path $manifest -p $package --lib -- --print cfg`,
                                    env; dir = path)
                out = read(cmd, String)
                # `pkgid` requires Cargo.lock. The successful probe first
                # resolves it, including for a fresh crate without a lockfile.
                package_id = strip(read(cargo_command(`pkgid $network --manifest-path $manifest -p $package`, env; dir = path), String))
                # Package metadata is independent of feature resolution. Ask
                # Cargo to expand workspace inheritance without traversing or
                # downloading the target's entire dependency graph.
                metadata = _cargo_package_metadata(path; env = env, dir = path)
                builtins = _cargo_package_environment(metadata, package_id)
                _cargo_probe_context(out, package_id, path; builtins = builtins)
            end
        catch e
            @debug "Could not probe the wrapper-root build cfg of $(path)" exception = e
            (cfg_text = "", build_env = nothing, build_inputs = String[])
        end
    end
    return probe()
end

function _cargo_package_metadata(path::AbstractString; env::AbstractDict, dir = path)
    manifest = abspath(joinpath(path, "Cargo.toml"))
    parse_json(read(cargo_command(`metadata $(_cargo_network_args(env)) --no-deps --format-version=1 --manifest-path $manifest`,
                                 env; dir = dir), String))
end

function _cargo_package_environment(metadata::AbstractDict, package_id::AbstractString)
    package = only(p for p in metadata["packages"] if p["id"] == package_id)
    value(key) = something(get(package, key, nothing), "")
    version = VersionNumber(package["version"])
    environment = Dict{String, String}(
        "CARGO" => first(cargo().exec),
        "CARGO_PKG_VERSION" => package["version"],
        "CARGO_PKG_VERSION_MAJOR" => string(version.major),
        "CARGO_PKG_VERSION_MINOR" => string(version.minor),
        "CARGO_PKG_VERSION_PATCH" => string(version.patch),
        "CARGO_PKG_VERSION_PRE" => join(version.prerelease, "."),
        "CARGO_PKG_AUTHORS" => join(get(package, "authors", String[]), ":"),
    )
    for (key, suffix) in (("name", "NAME"), ("description", "DESCRIPTION"),
                           ("homepage", "HOMEPAGE"), ("repository", "REPOSITORY"),
                           ("license", "LICENSE"), ("license_file", "LICENSE_FILE"),
                           ("rust_version", "RUST_VERSION"), ("readme", "README"))
        environment["CARGO_PKG_" * suffix] = String(value(key))
    end
    library_kinds = ("lib", "rlib", "dylib", "cdylib", "staticlib", "proc-macro")
    target = only(t for t in package["targets"] if any(k in library_kinds for k in t["kind"]))
    environment["CARGO_CRATE_NAME"] = replace(target["name"], "-" => "_")
    environment
end

function _cargo_probe_context(output::AbstractString, package_id::AbstractString, path::AbstractString;
                               builtins::AbstractDict = Dict{String, String}())
    environment = Dict("CARGO_MANIFEST_DIR" => String(path),
                       "CARGO_MANIFEST_PATH" => joinpath(path, "Cargo.toml"))
    merge!(environment, builtins)
    cfg_lines = String[]
    build_inputs = String[]
    for line in split(output, '\n')
        stripped = strip(line)
        if startswith(stripped, "{")
            message = parse_json(stripped)
            get(message, "reason", "") == "build-script-executed" || continue
            get(message, "package_id", "") == package_id || continue
            for pair in get(message, "env", [])
                environment[String(pair[1])] = String(pair[2])
            end
            out_dir = String(get(message, "out_dir", ""))
            if !isempty(out_dir)
                environment["OUT_DIR"] = out_dir
                append!(build_inputs, _cargo_rerun_inputs(out_dir, path))
            end
        elseif occursin(r"^[A-Za-z_][A-Za-z0-9_]*(=\".*\")?$", stripped)
            push!(cfg_lines, stripped)
        end
    end
    (cfg_text = isempty(cfg_lines) ? "" : join(cfg_lines, "\n") * "\n",
     build_env = environment, build_inputs = sort!(unique(build_inputs)))
end

function _cargo_rerun_inputs(out_dir::AbstractString, package_root::AbstractString)
    build_dir = dirname(String(out_dir))
    # Cargo 1.100 stores build-script stdout under run/; older Cargo uses output.
    output = joinpath(build_dir, "run", "stdout")
    isfile(output) || (output = joinpath(build_dir, "output"))
    isfile(output) || return String[]
    inputs = String[]
    for line in eachline(output)
        match_ = match(r"^cargo(?:::|:)rerun-if-changed=(.*)$", line)
        match_ === nothing && continue
        declared = String(only(match_.captures))
        isempty(declared) && continue
        push!(inputs, normpath(isabspath(declared) ? declared : joinpath(package_root, declared)))
    end
    sort!(unique(inputs))
end

# The environment the probe runs under — the one the real wrapper build runs
# under: the wrapper policy's panic pin (`_cargo_panic_env`), the probe's own
# build cache, and the plan's interpreter in `PYO3_PYTHON` when the plan has
# one. The wrapper build pins that interpreter (`_build_pyo3_wrapper_project`),
# and `pyo3-build-config` turns it into `Py_3_x` cfgs; a probe that inherited
# the environment instead asked whatever Python `pyo3` would find on its own —
# the system one, while the plan had chosen CondaPkg's — and scanned the crate
# for a Python the wrapper is not built against (#307 review).
function _wrapper_probe_env(base_env::AbstractDict, path::AbstractString, release::Bool,
                           interpreter::AbstractString)
    env = _cargo_panic_env(crate_wrapper_policy(), Dict{String, String}(base_env), release)
    # Claimed for the crate's full key before Cargo writes there (#504).
    env["CARGO_TARGET_DIR"] = _crate_target!(path, :pyo3_wrapper)
    isempty(interpreter) || (env["PYO3_PYTHON"] = String(interpreter))
    return env
end

_wrapper_probe_env(path::AbstractString, release::Bool, interpreter::AbstractString) =
    _wrapper_probe_env(snapshot_env(BuildEnvSnapshot()), path, release, interpreter)

# The digest of the file `PYO3_CONFIG_FILE` names in `snapshot`; "" when it is unset.
function _pyo3_config_file_digest(snapshot::BuildEnvSnapshot)
    config = get(snapshot, "PYO3_CONFIG_FILE", "")
    return isempty(config) ? "" : _file_content_digest(config)
end

# The manifest of a probe project: the generated wrapper's shape, minus the
# plan-specific comment it does not have yet.
function _probe_cargo_toml(package::AbstractString, path::AbstractString,
                           features::Vector{String}, default_features::Bool)
    io = IOBuffer()
    println(io, "[package]")
    println(io, "name = \"rustcall_pyo3_probe\"")
    println(io, "version = \"0.1.0\"")
    println(io, "edition = \"2021\"")
    println(io)
    println(io, "[lib]")
    println(io, "crate-type = [\"cdylib\"]")
    println(io)
    # A root of its own, for the same reason the wrapper's manifest is.
    println(io, "[workspace]")
    println(io)
    println(io, "[dependencies.", package, "]")
    println(io, "path = ", repr(String(path)))
    default_features || println(io, "default-features = false")
    isempty(features) ||
        println(io, "features = [", join((repr(f) for f in features), ", "), "]")
    panic_line = cargo_profile_panic_line(crate_wrapper_policy())
    for profile in ("release", "dev")
        println(io)
        println(io, "[profile.", profile, "]")
        panic_line === nothing || println(io, panic_line)
    end
    return String(take!(io))
end

"""
    extension_module_is_linkable() -> Bool

Whether a wrapper cdylib that resolves pyo3 with `extension-module` can still be
linked and loaded on this target.

On Unix it cannot: `extension-module` tells pyo3 to leave libpython's symbols
undefined for the importing interpreter to supply, which the #275 MWE confirmed
is fatal for a cdylib Julia loads — macOS does not even link it, and Linux links
it but fails `dlopen` under both `RTLD_NOW` and `RTLD_LAZY`
(`undefined symbol: _Py_Dealloc`).

**Windows has no such mode.** A DLL there must resolve every import at link
time, so pyo3 links `python3X.lib` regardless of `extension-module`, and the
resulting wrapper loads exactly like any other `:link_libpython` build as long
as the interpreter's DLL directory is on `PATH`. Classifying such a build
`:unlinkable` on Windows refused a crate that works.
"""
extension_module_is_linkable() = Sys.iswindows()

"""
    _pyo3_unresolved_cfg_plan(crate_path, flags, crate_features, pyo3_features, pyo3_active)

The plan for a build whose **feature graph** Cargo resolved but whose
configuration it would not print (`cargo rustc -- --print cfg` failed: an
offline registry, a `build.rs` that does not run here, a target without a
toolchain).

The mode is decided from the feature graph exactly as a fully resolved plan
decides it — that part *is* known — but `cfg_text` is empty and `resolved` is
`false`, so `scan_report` scans leniently and says so, and the Phase-2 wrapper
refuses any `#[cfg]`-carrying item (`cfg_undecided`) instead of generating a
call it cannot justify.
"""
_pyo3_unresolved_cfg_plan(crate_path::AbstractString, flags::Vector{String},
                          crate_features::Vector{String}, pyo3_features::Vector{String},
                          pyo3_active::Bool) =
    _pyo3_unresolved_cfg_plan(BuildEnvSnapshot(), crate_path, flags, crate_features,
                              pyo3_features, pyo3_active)

function _pyo3_unresolved_cfg_plan(snapshot::BuildEnvSnapshot, crate_path::AbstractString,
                                   flags::Vector{String},
                                   crate_features::Vector{String},
                                   pyo3_features::Vector{String}, pyo3_active::Bool)
    label = isempty(flags) ? "the crate's default features" : join(flags, " ")
    no_defaults = "--no-default-features" in flags
    note = "with $(label), Cargo resolved the feature graph but would not print the " *
           "configuration this build compiles under (`cargo rustc -- --print cfg` failed), " *
           "so every #[cfg] item is reported and none of them can be wrapped"
    mode, rpath, interpreter, interpreter_config = if !pyo3_active
        (:python_free, "", "", "")
    elseif "extension-module" in pyo3_features && !extension_module_is_linkable()
        (:unlinkable, "", "", "")
    else
        (:link_libpython, _python_link_source_or_empty(snapshot)...)
    end
    return PyO3LinkPlan(mode, copy(flags), rpath, note, !no_defaults;
                        pyo3_features = pyo3_features, crate_features = crate_features,
                        cfg_text = "", resolved = false, interpreter = interpreter,
                        interpreter_config = interpreter_config,
                        runtime_libraries = _python_runtime_libraries(snapshot, interpreter))
end

"""
    _cargo_resolved_features(crate_path; features, default_features) -> Union{Tuple, Nothing}

`(crate_features, pyo3_features, pyo3_active)` as Cargo resolves them for a
build of `crate_path` as a dependency of the generated wrapper, from

    cargo tree -e features,normal --prefix none --format "{p}|{f}" --no-dedupe -p <target>

which prints one line per package with its **resolved** feature list — the
transitive closure, with target-specific tables and renamed dependencies
already applied.

The command runs in a wrapper-shaped edition-2021 root with the requested
features on its target dependency, and the target workspace's lockfile and
root overrides. Running in the target root instead can use resolver 1 and
unify build-dependency features that the actual wrapper keeps separate.

The edge filter is `features,normal`: a wrapper crate depends on the target
crate's library, so its dev- and build-dependencies are not in the graph it
builds. Without the filter a crate whose *dev*-dependency on pyo3 enables
`extension-module` would be reported `:unlinkable` for a build that never
activates it.

`nothing` when the command fails (no cargo, an unresolvable crate, no network
for a fresh registry).
"""
_cargo_resolved_features(crate_path::AbstractString; kwargs...) =
    _cargo_resolved_features(BuildEnvSnapshot(), crate_path; kwargs...)

function _cargo_resolved_features(snapshot::BuildEnvSnapshot, crate_path::AbstractString;
                                   features::Vector{String} = String[],
                                   default_features::Bool = true)
    path = abspath(String(crate_path))
    package = _cargo_package_name(path)
    isempty(package) && return nothing
    out = try
        _with_shaped_project(path, "rustcall-pyo3-features") do dir
            write(joinpath(dir, "src", "lib.rs"), "")
            write(joinpath(dir, "Cargo.toml"),
                  _probe_cargo_toml(package, path, features, default_features) *
                  _root_patch_toml(path))
            # From the crate, naming the project by its manifest, as the cfg
            # probe runs (#486).
            args = String["tree", "-e", "features,normal", "--prefix", "none",
                          "--format", "{p}|{f}", "--no-dedupe",
                          "--manifest-path", joinpath(dir, "Cargo.toml"), "-p", package,
                          _cargo_network_args(snapshot_env(snapshot))...]
            read(pipeline(cargo_command(`$args`, snapshot_env(snapshot); dir = path);
                          stderr = devnull), String)
        end
    catch e
        @debug "Could not resolve features of $(path)" exception = e
        return nothing
    end
    isempty(strip(out)) && return nothing

    crate_features = String[]
    pyo3_features = String[]
    pyo3_active = false
    for line in split(out, '\n')
        entry = _parse_cargo_tree_features(line)
        entry === nothing && continue
        name, feats = entry
        if name == "pyo3"
            pyo3_active = true
            for f in feats
                f in pyo3_features || push!(pyo3_features, f)
            end
        elseif name == package
            for f in feats
                f in crate_features || push!(crate_features, f)
            end
        end
    end
    return (sort(crate_features), sort(pyo3_features), pyo3_active)
end

_cargo_package_name(crate_path::AbstractString) = try
    String(TOML.parsefile(joinpath(String(crate_path), "Cargo.toml"))["package"]["name"])
catch
    ""
end

# A `cargo tree --format "{p}|{f}"` line is `<name> v<version>[ (source)]|<f1,f2>`.
# The package name is the first whitespace-separated token; the features follow
# the last `|`.
function _parse_cargo_tree_features(line::AbstractString)
    s = strip(line)
    isempty(s) && return nothing
    bar = findlast('|', s)
    bar === nothing && return nothing
    head = strip(s[1:prevind(s, bar)])
    tail = strip(s[nextind(s, bar):end])
    isempty(head) && return nothing
    name = first(split(head))
    # `cargo tree -e features` also prints feature edges as `crate feature "x"`
    # lines; those have no version token and are not packages.
    occursin(r"^v[0-9]", length(split(head)) > 1 ? split(head)[2] : "") || return nothing
    feats = String[String(strip(f)) for f in split(tail, ',') if !isempty(strip(f))]
    return (String(name), feats)
end

"""
    _declaration_manifest(crate_path) -> Dict

The crate's parsed `Cargo.toml` with `{ workspace = true }` dependency
inheritance expanded from the workspace root's `[workspace.dependencies]`
table.

Cargo expands that inheritance before it resolves a build, and the
declaration-only plan must see the same table: with the unexpanded member
manifest, a dependency inherited under an alias (the root writes
`[workspace.dependencies.python] package = "pyo3"` and the member
`python = { workspace = true }`) has no local `package` field, looks like an
unknown crate, and the plan wrongly says `:python_free` (#425 review). Pure
manifest reads: no Cargo.
"""
function _declaration_manifest(crate_path::AbstractString)
    cargo_toml = TOML.parsefile(joinpath(String(crate_path), "Cargo.toml"))
    root = _workspace_root_dir(crate_path)
    root === nothing && return cargo_toml
    root_manifest = joinpath(root, "Cargo.toml")
    isfile(root_manifest) || return cargo_toml
    parsed = _parse_manifest_or_nothing(root_manifest)
    parsed isa AbstractDict || return cargo_toml
    workspace = get(parsed, "workspace", nothing)
    workspace isa AbstractDict || return cargo_toml
    inherited = get(workspace, "dependencies", nothing)
    inherited isa AbstractDict || return cargo_toml
    _expand_inherited_dependencies!(get(cargo_toml, "dependencies", nothing), inherited)
    targets = get(cargo_toml, "target", nothing)
    if targets isa AbstractDict
        for (_, cfg) in targets
            cfg isa AbstractDict || continue
            _expand_inherited_dependencies!(get(cfg, "dependencies", nothing), inherited)
        end
    end
    return cargo_toml
end

# Replace each `key = { workspace = true }` entry of `deps` with the matching
# `[workspace.dependencies.key]` table; the member's own keys (extra `features`,
# `optional`) sit on top, and `features` is the union Cargo makes of the two.
function _expand_inherited_dependencies!(deps, inherited::AbstractDict)
    deps isa AbstractDict || return deps
    for (key, spec) in deps
        spec isa AbstractDict || continue
        get(spec, "workspace", false) === true || continue
        base = get(inherited, key, nothing)
        base isa AbstractDict || continue
        merged = Dict{String, Any}(String(k) => v for (k, v) in base)
        for (k, v) in spec
            k = String(k)
            k == "workspace" && continue
            if k == "features" && v isa AbstractVector &&
               get(merged, "features", nothing) isa AbstractVector
                merged["features"] = vcat(collect(Any, merged["features"]), collect(Any, v))
            else
                merged[k] = v
            end
        end
        deps[key] = merged
    end
    return deps
end

"""
    _pyo3_conservative_plan(cargo_toml) -> PyO3LinkPlan

The plan when Cargo could not resolve the crate. It performs **no** feature
resolution — that is exactly what got this wrong repeatedly — and reads only
whether a pyo3 dependency is declared at all:

* no pyo3 declaration anywhere (including `[target.'cfg(...)'.dependencies]`
  and renamed entries) -> `:python_free`;
* any declaration listing `extension-module` -> `:unlinkable`;
* otherwise -> `:link_libpython`, because without Cargo nothing here can show
  that the optional dependency is off in the build the wrapper would make.

The feature selection the caller asked for (`flags`, `features`,
`default_features`) travels with the plan even though its resolved closure is
unknown: the wrapper's dependency entry is written from the plan, and a plan
that dropped them would build the crate's default configuration — not the one
requested, and possibly one that re-enables a default the caller switched off
(#307 review). `crate_features` is the *requested* list here, not Cargo's
transitive closure.
"""
function _pyo3_conservative_plan(cargo_toml::AbstractDict; flags::Vector{String} = String[],
                                 features::Vector{String} = String[],
                                 default_features::Bool = true,
                                 resolution::Symbol = :unavailable,
                                 snapshot::BuildEnvSnapshot = BuildEnvSnapshot())
    found = _pyo3_dependencies(cargo_toml)
    # `:skipped` is a deliberate `scan_report(...; resolve = false)`, not a
    # failed Cargo: the plan is the same declaration-only reading, but the
    # reason must not blame a Cargo run that never happened (#425).
    note = resolution === :skipped ?
        " (feature resolution was skipped (`resolve = false`), so the features were not " *
        "resolved; this is the conservative reading of Cargo.toml)" :
        " (Cargo could not resolve this crate, so the features were not resolved; " *
        "this is the conservative reading of Cargo.toml)"
    if isempty(found)
        return PyO3LinkPlan(:python_free, copy(flags), "",
                            "the crate declares no pyo3 dependency" * note, default_features;
                            crate_features = copy(features))
    end
    for dep in found
        feats = String[String(f) for f in get(dep.spec, "features", String[])]
        if "extension-module" in feats && !extension_module_is_linkable()
            return PyO3LinkPlan(:unlinkable, copy(flags), "",
                                "[dependencies.$(dep.key)] lists the `extension-module` feature, " *
                                "and a wrapper cdylib that resolves pyo3 with it cannot be loaded" *
                                note, default_features; crate_features = copy(features))
        end
    end
    # Same rule as the resolved path: on Windows a DLL resolves every import at
    # link time, so pyo3 links the interpreter's import library whether or not
    # `extension-module` is on, and the build is linkable. The two paths must
    # not disagree about one crate.
    extension = any(dep -> "extension-module" in
                        String[String(f) for f in get(dep.spec, "features", String[])], found)
    rpath, interpreter, interpreter_config = _python_link_source_or_empty(snapshot)
    return PyO3LinkPlan(:link_libpython, copy(flags), rpath,
                        "the crate declares a pyo3 dependency, so the wrapper cdylib may link " *
                        "libpython" *
                        (extension ?
                         ". On Windows pyo3 still links the interpreter's import library with " *
                         "`extension-module`, so this build is linkable where a Unix one would " *
                         "not be" : "") * note, default_features;
                        crate_features = copy(features),
                        interpreter = interpreter, interpreter_config = interpreter_config,
                        runtime_libraries = _python_runtime_libraries(snapshot, interpreter))
end

# One pyo3 dependency declaration: the (possibly renamed) key it is declared
# under, its table, and the `[target.'...']` selector it sits behind ("" for a
# plain `[dependencies]` entry). Used only by the conservative fallback: when
# Cargo answers, none of this matters.
struct _PyO3Dependency
    key::String
    spec::Dict{String, Any}
    target::String
end

"""
    _pyo3_dependencies(cargo) -> Vector{_PyO3Dependency}

Every declaration of pyo3 in the crate's manifest: the plain `[dependencies]`
entry and each `[target.'cfg(...)'.dependencies]` one, matched on the `package`
field so a renamed dependency (`python = { package = "pyo3" }`) is found too.
The shorthand `pyo3 = "0.29"` is normalized to `Dict("version" => "0.29")`.
"""
function _pyo3_dependencies(cargo::AbstractDict)
    out = _PyO3Dependency[]
    _collect_pyo3_dependencies!(out, get(cargo, "dependencies", nothing), "")
    targets = get(cargo, "target", Dict{String, Any}())
    if targets isa AbstractDict
        for selector in sort(collect(keys(targets)))
            cfg = targets[selector]
            cfg isa AbstractDict || continue
            _collect_pyo3_dependencies!(out, get(cfg, "dependencies", nothing), String(selector))
        end
    end
    return out
end

function _collect_pyo3_dependencies!(out::Vector{_PyO3Dependency}, table, target::String)
    table isa AbstractDict || return out
    for key in sort(collect(keys(table)))
        name = String(key)
        spec = table[key]
        if spec isa AbstractDict
            String(get(spec, "package", name)) == "pyo3" || continue
            push!(out, _PyO3Dependency(name, Dict{String, Any}(spec), target))
        elseif name == "pyo3"
            push!(out, _PyO3Dependency(name, Dict{String, Any}("version" => String(spec)), target))
        end
    end
    return out
end

"""
    python_library_dir() -> String

The directory holding the Python interpreter's shared library, or `""` when it
cannot be found. Consulted in order:

1. `ENV["RUSTCALL_PYTHON_LIBDIR"]` — an explicit override always wins;
2. CondaPkg's environment, when `CondaPkg` is already loaded (PythonCall users);
3. macOS only: `sysconfig.get_config_var("PYTHONFRAMEWORKPREFIX")`, the
   directory *containing* `Python.framework` or `Python3.framework`;
4. `python3-config --ldflags`, taking its `-L` directory;
5. `sysconfig.get_config_var("LIBDIR")` of `python3`.

On Windows the import library comes from `sys.base_prefix/libs` for the
selected interpreter. A venv shares that directory with its base Python.
Only an existing directory is returned.

This is the directory half of `python_link_source`, which decides the
directory and the interpreter (`PYO3_PYTHON`) together; an explicit
`PYO3_PYTHON` changes which interpreter steps 3–5 ask.

# Why the framework prefix comes first on macOS

A framework build of Python is linked as
`@rpath/Python3.framework/Versions/3.x/Python3`, so the rpath the wrapper needs
is the directory holding the `.framework`, not `LIBDIR` (which is
`…/Versions/3.x/lib`, one level *inside* it). Handing the linker `LIBDIR`
produces a cdylib whose `@rpath` reference cannot be resolved and which then
fails to load — with a message about a missing `Python3.framework`, not about
the directory that was wrong.
"""
python_library_dir() = python_link_source()[1]
python_library_dir(snapshot::BuildEnvSnapshot) = python_link_source(snapshot)[1]

"""
    python_link_source([snapshot::BuildEnvSnapshot]) -> (libdir::String, interpreter::String, config::String)

The library directory a `:link_libpython` wrapper links against **and the
interpreter it pins `PYO3_PYTHON` to**, decided together so the two cannot
name different Pythons: pyo3's build script configures itself for
`PYO3_PYTHON` while the linker searches `libdir`, and a pair taken from two
sources is a cdylib configured for one ABI and linked against another (#307
review). The third value is what that interpreter reports about itself
(`_python_interpreter_fingerprint`), the identity the artifact key records
alongside the path. Any of the three is `""` when it cannot be identified.

In order:

1. `RUSTCALL_PYTHON_LIBDIR`, when set, is the directory whatever else says —
   the RustCall-level override.
2. pyo3's own configuration, when it names the directory: a cross-compilation
   `PYO3_CROSS_LIB_DIR`, or the `lib_dir` of a `PYO3_CONFIG_FILE`. pyo3
   consults no interpreter in either case, so the plan does not invent one: the
   interpreter is `PYO3_PYTHON` if set and `""` otherwise, and the fingerprint
   is empty (the configuration itself is in the artifact key). A directory
   derived from `PYO3_PYTHON` or `PATH` here would be one pyo3 never links, and
   the wrapper would carry an rpath to a library it is not linked against
   (#307 review).
3. `PYO3_PYTHON`, when set, is the interpreter — an explicit choice, a virtual
   environment or a Conda interpreter, is never replaced by the first `python3`
   on `PATH` — and the directory is what **that** interpreter reports (its
   base prefix plus `libs` on Windows, framework prefix on macOS, and
   `sysconfig` `LIBDIR` elsewhere).
4. `RUSTCALL_PYTHON_LIBDIR` alone leaves the interpreter to `PATH`, the
   `python3` / `python` that `python3-config` describes.
5. A loaded CondaPkg names both the environment's Python and its library
   directory (`libs` on Windows, `lib` elsewhere).
6. Otherwise the `python3` / `python` on `PATH` supplies `sys.executable`.
   Windows uses its base prefix plus `libs`. Other platforms try the framework
   prefix (macOS), `python3-config --ldflags` and `sysconfig` `LIBDIR` in order.

Every variable is read from `snapshot`, and every interpreter and
`python3-config` is run under it (#481); without one, a snapshot of `ENV` is
taken now.
"""
python_link_source() = python_link_source(BuildEnvSnapshot())

function python_link_source(snapshot::BuildEnvSnapshot)
    override = get(snapshot, "RUSTCALL_PYTHON_LIBDIR", "")
    override_dir = isempty(override) ? "" : (isdir(override) ? String(override) : "")

    configured = _pyo3_configured_lib_dir(snapshot)
    if !isempty(configured)
        dir = isempty(override) ? (isdir(configured) ? configured : "") : override_dir
        return (dir, String(get(snapshot, "PYO3_PYTHON", "")), "")
    end

    pinned = get(snapshot, "PYO3_PYTHON", "")
    if !isempty(pinned)
        dir = isempty(override) ? _python_library_dir_of(snapshot, pinned) : override_dir
        return (dir, String(pinned), _python_interpreter_fingerprint(snapshot, pinned))
    end
    if !isempty(override)
        interpreter = _python_executable_on_path(snapshot)
        return (override_dir, interpreter, _python_interpreter_fingerprint(snapshot, interpreter))
    end

    conda = _condapkg_link_source(snapshot)
    conda === nothing || return conda

    for exe in ("python3", "python")
        interpreter = _python_executable(snapshot, exe)
        isempty(interpreter) && continue
        dir = _python_library_dir_of(snapshot, exe; from_path = true)
        return (dir, interpreter, _python_interpreter_fingerprint(snapshot, exe))
    end
    return ("", "", "")
end

_python_link_source_or_empty(snapshot::BuildEnvSnapshot) = try
    python_link_source(snapshot)
catch
    ("", "", "")
end

# The library directory pyo3's own configuration names, when it does:
# `PYO3_CROSS_LIB_DIR` (a cross-compilation), else the `lib_dir` key of a
# `PYO3_CONFIG_FILE`. "" when neither is set or the file names none.
_pyo3_configured_lib_dir() = _pyo3_configured_lib_dir(BuildEnvSnapshot())

function _pyo3_configured_lib_dir(snapshot::BuildEnvSnapshot)
    cross = get(snapshot, "PYO3_CROSS_LIB_DIR", "")
    isempty(cross) || return String(cross)
    config = get(snapshot, "PYO3_CONFIG_FILE", "")
    isempty(config) && return ""
    try
        for line in eachline(config)
            parts = split(line, '='; limit = 2)
            length(parts) == 2 || continue
            strip(parts[1]) == "lib_dir" && return String(strip(parts[2]))
        end
    catch
    end
    return ""
end

# What pyo3's build script decides from an interpreter, as one line the
# interpreter reports about itself: implementation, version, ABI tag, the
# library it links, its `LIBDIR`, pointer width. Recording this next to the
# path makes a Python upgraded in place — same `sys.executable`, different
# Python — a different artifact, the way `artifact_compiler_identity` records
# what `rustc` *is* rather than where it lives (#307 review, #278). "" when
# the interpreter cannot be run.
# The Python expression behind `_python_interpreter_fingerprint`, shared with
# the host path's one-start probe (`_pyo3_extension_interpreter_probe`, #449):
# both must spell one interpreter the same way, because the fingerprint is in
# the artifact key. `platform.machine()` is the last field: a universal macOS
# Python reports the same implementation, version, SOABI, library and word
# size under arm64 and under Rosetta x86_64, and an extension built under one
# does not load under the other (#449 review).
const _PYTHON_FINGERPRINT_EXPR =
    "'|'.join([platform.python_implementation(), sys.version.split()[0], " *
    "sysconfig.get_config_var('SOABI') or '', sysconfig.get_config_var('LDLIBRARY') or '', " *
    "sysconfig.get_config_var('LIBDIR') or '', str(sys.maxsize > 2**32), platform.machine()])"

_python_interpreter_fingerprint(exe::AbstractString) =
    _python_interpreter_fingerprint(BuildEnvSnapshot(), exe)

function _python_interpreter_fingerprint(snapshot::BuildEnvSnapshot, exe::AbstractString)
    isempty(exe) && return ""
    code = "import platform, sys, sysconfig; print($(_PYTHON_FINGERPRINT_EXPR))"
    try
        return String(strip(read(snapshot_cmd(snapshot, `$exe -c $code`), String)))
    catch
        return ""
    end
end

"""
    _python_runtime_libraries(interpreter) -> Vector{String}

The shared libraries a `:link_libpython` wrapper needs at **load** time that the
platform's loader would not find on its own — on Windows, the interpreter's own
`python3xy.dll`.

The wrapper links the import library in `sys.base_prefix\\libs`, but the DLL it
then imports by name lives beside the interpreter (`sys.base_prefix`), and
Windows has no rpath: the loader searches the application directory, the system
directories and `PATH`, so a wrapper built against a virtual-environment or
Conda `PYO3_PYTHON` that is not on the Julia process's `PATH` linked fine and
failed to `dlopen` (#307 review). The Windows loader does, however, satisfy an
import by name from a module the process has **already loaded**, whatever
directory it came from — so the generated module opens this library, by full
path, before the wrapper (`load_artifact!`'s `preload`), through the one load
path of the package (#277).

The path is the interpreter's own answer — `GetModuleFileNameW(sys.dllhandle)`,
the DLL the running interpreter is executing — not a guess from its version and
prefix, so a venv (whose `Scripts\\python.exe` is a launcher beside no DLL) and
a Conda environment report the right file. Empty on every other platform, where
the rpath does this, when `interpreter` is `""` (a `PYO3_CONFIG_FILE` or
`PYO3_CROSS_LIB_DIR` configuration names no interpreter — put the DLL directory
on `PATH` yourself), or when the interpreter cannot answer.
"""
_python_runtime_libraries(interpreter::AbstractString) =
    _python_runtime_libraries(BuildEnvSnapshot(), interpreter)

function _python_runtime_libraries(snapshot::BuildEnvSnapshot, interpreter::AbstractString)
    (Sys.iswindows() && !isempty(interpreter)) || return String[]
    code = "import ctypes, sys; " *
           "buf = ctypes.create_unicode_buffer(32768); " *
           "n = ctypes.windll.kernel32.GetModuleFileNameW(ctypes.c_void_p(sys.dllhandle), buf, 32768); " *
           "print(buf.value if n else '')"
    try
        path = String(strip(read(snapshot_cmd(snapshot, `$interpreter -c $code`), String)))
        return (!isempty(path) && isfile(path)) ? [path] : String[]
    catch
        return String[]
    end
end

# `sys.executable` of `exe`, run under `snapshot` (a bare name is found on its
# `PATH`); "" when it cannot be run.
function _python_executable(snapshot::BuildEnvSnapshot, exe::AbstractString)
    try
        path = strip(read(snapshot_cmd(snapshot, `$exe -c "import sys; print(sys.executable)"`),
                          String))
        return isempty(path) ? "" : String(path)
    catch
        return ""
    end
end

_python_executable_on_path() = _python_executable_on_path(BuildEnvSnapshot())

function _python_executable_on_path(snapshot::BuildEnvSnapshot)
    for exe in ("python3", "python")
        path = _python_executable(snapshot, exe)
        isempty(path) || return path
    end
    return ""
end

# PyO3 uses the base interpreter's import libraries on Windows. The adjacent
# Lib directory is the standard library and cannot satisfy the linker.
function _windows_import_dir(prefix::AbstractString)
    isempty(prefix) && return ""
    libs = joinpath(prefix, "libs")
    return isdir(libs) ? String(libs) : ""
end

# Only a Python found on PATH can be paired with python3-config on PATH.
function _python_library_dir_of(snapshot::BuildEnvSnapshot, exe::AbstractString;
                                from_path::Bool = false)
    if Sys.iswindows()
        prefix = try
            cmd = `$exe -c "import sys; print(sys.base_prefix)"`
            strip(read(snapshot_cmd(snapshot, cmd), String))
        catch
            return ""
        end
        return _windows_import_dir(prefix)
    elseif Sys.isapple()
        prefix = _python_framework_prefix(snapshot, exe)
        isempty(prefix) || return prefix
    end
    if from_path
        dir = _python_config_libdir(snapshot)
        isempty(dir) || return dir
    end
    return _python_sysconfig_libdir(snapshot, exe)
end

# The directory holding `<name>.framework` for a macOS framework build of
# Python; "" for a non-framework build or when the interpreter cannot be asked.
function _python_framework_prefix(snapshot::BuildEnvSnapshot, exe::AbstractString)
    try
        code = "import sysconfig; " *
               "print(sysconfig.get_config_var('PYTHONFRAMEWORKPREFIX') or '')"
        dir = strip(read(snapshot_cmd(snapshot, `$exe -c $code`), String))
        return !isempty(dir) && isdir(dir) ? String(dir) : ""
    catch
        return ""
    end
end

# CondaPkg is not a dependency of RustCall; it is used only when the user's
# session already loaded it (PythonCall), in which case its environment holds
# the interpreter the wrapper should link against — every part of the answer.
# `nothing` when CondaPkg is absent or its library directory is missing.
function _condapkg_link_source(snapshot::BuildEnvSnapshot)
    for (id, mod) in Base.loaded_modules
        id.name == "CondaPkg" || continue
        try
            env = String(Base.invokelatest(getfield(mod, :envdir)))
            exe = Sys.iswindows() ? joinpath(env, "python.exe") : joinpath(env, "bin", "python")
            interpreter = isfile(exe) ? exe : ""
            dir = Sys.iswindows() ? _windows_import_dir(env) : joinpath(env, "lib")
            !isempty(dir) && isdir(dir) || break
            return (dir, interpreter, _python_interpreter_fingerprint(snapshot, interpreter))
        catch
        end
        break
    end
    return nothing
end

function _python_config_libdir(snapshot::BuildEnvSnapshot)
    for exe in ("python3-config", "python-config")
        try
            flags = read(snapshot_cmd(snapshot, `$exe --ldflags`), String)
            for token in split(flags)
                startswith(token, "-L") || continue
                dir = String(token[3:end])
                isdir(dir) && return dir
            end
        catch
        end
    end
    return ""
end

function _python_sysconfig_libdir(snapshot::BuildEnvSnapshot, exe::AbstractString)
    try
        code = "import sysconfig; print(sysconfig.get_config_var('LIBDIR') or '')"
        dir = strip(read(snapshot_cmd(snapshot, `$exe -c $code`), String))
        return isdir(dir) ? String(dir) : ""
    catch
        return ""
    end
end

abstract type AbstractPyO3LinkMode end
struct _PythonFreeLinkMode <: AbstractPyO3LinkMode end
struct _LinkLibPythonMode <: AbstractPyO3LinkMode end
struct _UnlinkableMode <: AbstractPyO3LinkMode end

function _pyo3_link_mode(mode::Symbol)::AbstractPyO3LinkMode
    mode === :python_free && return _PythonFreeLinkMode()
    mode === :link_libpython && return _LinkLibPythonMode()
    mode === :unlinkable && return _UnlinkableMode()
    throw(ArgumentError("invalid PyO3LinkPlan mode :$mode; expected :python_free, :link_libpython or :unlinkable"))
end

_pyo3_link_mode(plan::PyO3LinkPlan) = _pyo3_link_mode(plan.mode)

_pyo3_link_rustflags(::_PythonFreeLinkMode, ::PyO3LinkPlan) = String[]

function _pyo3_link_rustflags(::_UnlinkableMode, plan::PyO3LinkPlan)
    throw(RustError("this crate cannot be wrapped: $(plan.reason)"))
end

function _pyo3_link_rustflags(::_LinkLibPythonMode, plan::PyO3LinkPlan)
    if isempty(plan.rpath)
        throw(RustError("""
        the wrapper cdylib will link libpython, but the interpreter's library directory
        was not found. $(plan.reason).

        Set RUSTCALL_PYTHON_LIBDIR to the directory holding libpython (the one
        `python3-config --ldflags` names), install a Python whose `python3-config` is on
        PATH, or make the crate's pyo3 dependency optional so the wrapper can be built
        without it.
        """))
    end
    # `-L native=` is the search path the *linker* uses, and is portable.
    # The runtime search path is not: `-Wl,-rpath` is a GNU/Apple ld option
    # that link.exe rejects outright, and Windows has no rpath concept at all —
    # the loader finds a DLL through the executable's directory and `PATH`. So
    # on Windows only the search path is emitted, and the caller is responsible
    # for making the interpreter's DLL directory reachable at load time (#294
    # review).
    Sys.iswindows() && return String["-L", "native=$(plan.rpath)"]
    return String["-L", "native=$(plan.rpath)",
                  "-C", "link-arg=-Wl,-rpath,$(plan.rpath)"]
end

"""
    pyo3_link_rustflags(plan::PyO3LinkPlan) -> Vector{String}

The link options a wrapper build carries for `plan`, in `rustc`'s spelling:
nothing for `:python_free`, and `-L <dir>` plus an rpath link argument for
`:link_libpython`. They are part of the wrapper's artifact identity and what
`scan_report` shows; the build itself emits the same options from a generated
`build.rs` (`_pyo3_wrapper_build_script`) rather than through `RUSTFLAGS`.

Raises `RustError` when the plan cannot be built: `:unlinkable`, or
`:link_libpython` with no interpreter library directory. This is the point
where Phase 2 fails loudly rather than producing a cdylib nothing can load;
`pyo3_link_plan` itself never raises, so a caller can inspect and report a
crate without committing to building it.
"""
pyo3_link_rustflags(plan::PyO3LinkPlan) = _pyo3_link_rustflags(_pyo3_link_mode(plan), plan)
