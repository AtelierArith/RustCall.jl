# FFI manifest consumption.
#
# Julia never parses Rust source. Every signature it needs comes from the
# manifest produced by the `rustcall-extract` CLI (deps/rustcall_extract), which
# shares its `syn`-based core with the `rustcall_julia_macros` proc-macro. This module
# locates the CLI, runs it, validates the manifest schema, and converts the
# manifest into the `RustFunctionSignature` / `RustStructInfo` values the code
# emitters consume.

using TOML
using SHA: sha256

"""
    MANIFEST_SCHEMA_VERSION

The manifest compatibility identifier this RustCall.jl accepts: the
**`MAJOR.MINOR` of its own release**, read from `Project.toml` — `"0.9"` for
every v0.9.x. `rustcall_julia_core::manifest::SCHEMA_VERSION` is the same string, kept
as a literal in Rust because the crates' crates.io versions move independently
of the release, and `test/test_schema_version.jl` keeps the two from drifting by
comparing the extractor's `schema-version` output with it (#372).

What that buys, and what it costs:

  * A **patch** release never changes the identifier. An installed extractor
    and every cached artifact stay valid across it — the identifier is part of
    `toolchain_fingerprint`, so this is what decides whether the cache survives.
  * A **minor** release always changes it. Every consumer rebuilds the
    extractor once (`Pkg.build("RustCall")`), every cache key moves, and the
    manifest may change shape freely inside that release without a per-edit
    bump. A manifest change that has to ship in a *patch* release therefore
    cannot break compatibility; it must be additive and optional.
  * A pre-v0.4 extractor reports the integer `13`, which never equals a
    release string, so the mismatch below names both and says to rebuild.

Through v0.3.x this was that integer, bumped on every manifest edit; the
history is kept here because the fields it introduced are all still present
(2: string ABI columns `abi`,
`return_abi` and the string helper flags, #242; 3: `#[julia]` is additive, so
`symbol` differs from `name` for every wrapped function and method, #279;
4: one vocabulary for the type contract — `Function.return_abi`, `Field.abi`
and `Method.returns_boxed_struct`, #276; 5: the PyO3 crate scan — a `py_*`
attribute origin, `vis`, `skip_reason` and the `py_result` return kind, #275;
6: `Result`/`Option` on struct methods — a method wrapper now returns
`CResult_<Struct>_<method>` / `COption_<Struct>_<method>` where it used to
return the type as written, and `ok_abi`/`err_abi`/`inner_abi` say whether a
payload travels as an owned string buffer, #268 — bumped together with the
PyO3 wrapper crate, since neither shipped on its own: a `py_*` entry can now be
`exported` with a `return_abi`, a lowered `PyResult` reports the `i32` code in
`err_type`, and the skip-reason vocabulary gains the four the *generator*
uses, #275 Phase 2. Additive within 6: `Method.attribute`, the attribute of the
impl block a method came from — serialized only when there is one — so the
dual-binding attribute deprecated by #275 Phase 3 was reported even on a
`#[julia]` struct; 7, two changes landing in one breaking release: (a) that
attribute is removed, and with it its value of the `attribute` origin — a
schema-6 consumer could still meet that origin and bind the item under its
as-written, non-lowered signature, #312; (b) module-qualified symbols, #300 —
`Function.ffi_name` / `Struct.ffi_name` carry the stem every exported symbol
hangs off (`a::run` -> `a__run`), `symbol` and the field accessors are
qualified by it, and crate mode records `module_path` for `#[julia]` items; a
schema-6 consumer would derive `<Struct>_free` / `<owner>_free_rust_string`
from the bare name). Schema 8 adds `Method.string_owner`, the stem a method's
string buffers hang off: since #342 one inline manifest can hold both shapes —
a method sharing its struct's buffers and a cross-module method carrying its
own — so a schema-7 consumer, which derives the owner from the flavour, would
release a cross-module method's `String` through a symbol the library does not
export, and leak it. The version is what makes such a consumer refuse the
manifest rather than get the owner wrong (#342 review). Schema 9 adds the
externally callable re-export path used for items defined behind private
modules (#303). Schema 10 adds the `vec` field ABI, its `vec_element`, and its
allocator-matched `free_symbol`; a schema-9 consumer would call the returned
owned buffer as a Rust `Vec<T>` value and could not release it (#303). Schema
11 widens the `PyResult` ABI: `String` / `&str` success payloads use `ok_abi`
to select an owned buffer, and `PyResult<Self>` carries an owned class pointer;
a schema-10 consumer would decode either aggregate with the wrong slot type
(#303). Schema 12 records PyO3 class object shape and callable defaults so the
wrapper can select Python-owned dispatch. Schema 13 adds the wrapper's
authoritative `python_owned_handle` decision: a consumer that re-infers it
after filtering unsupported methods can unload an image whose drain thread is
still running (#371). v0.4.0 replaced the integer with the release identifier
(#372).
"""
const MANIFEST_SCHEMA_VERSION = let
    project = TOML.parsefile(joinpath(dirname(dirname(@__DIR__)), "Project.toml"))
    v = VersionNumber(project["version"])
    "$(v.major).$(v.minor)"
end

"""
    RELEASE_FORMAT_IDENTIFIER

The `MAJOR.MINOR` of this release, read from `Project.toml` when the package is
loaded — the one identifier every versioned format RustCall emits is named by:
the manifest schema (`MANIFEST_SCHEMA_VERSION`) and the bindings-file format
(`BINDINGS_FORMAT_VERSION`, #489). Both are this value, so a format cannot move
without the release moving with it.
"""
const RELEASE_FORMAT_IDENTIFIER = MANIFEST_SCHEMA_VERSION

"""
    _schema_mismatch_message(what, produced) -> String

The refusal for a manifest whose `schema_version` is not this release's. An
integer is what a pre-v0.4 extractor writes, and the message says so rather
than comparing a number with a release.
"""
function _schema_mismatch_message(what::AbstractString, produced)
    origin = produced isa Integer ?
        "schema $(produced) — the integer scheme of RustCall ≤ v0.3.x" :
        "schema $(repr(produced))"
    return "$(what) schema version mismatch: the rustcall-extract binary produced " *
           "$(origin), but this RustCall.jl (v$(pkgversion(@__MODULE__))) expects " *
           "$(repr(MANIFEST_SCHEMA_VERSION)), the MAJOR.MINOR of its release. " *
           "Rebuild with `Pkg.build(\"RustCall\")`."
end

"""
    ExtractorError <: Exception

Raised when the `rustcall-extract` CLI is missing, fails, or produces a manifest
with an unsupported schema version.
"""
struct ExtractorError <: Exception
    msg::String
end
Base.showerror(io::IO, e::ExtractorError) = print(io, "ExtractorError: ", e.msg)

# ----------------------------------------------------------------------------
# Locating and fingerprinting the extractor
# ----------------------------------------------------------------------------

const _EXTRACTOR_PATH = _state_view(:extractor_path, Ref{String}(""))
const _EXTRACTOR_DIGEST = _state_view(:extractor_digest, Ref{String}(""))
const _EXTRACTOR_SOURCE_DIGEST = _state_view(:extractor_source_digest, Ref{String}(""))
const _TOOLCHAIN_FINGERPRINT = _state_view(:toolchain_fingerprint, Ref{String}(""))
const _EXTRACTOR_LOCK = ReentrantLock()

"""
    extractor_path() -> String

Path to the `rustcall-extract` binary. Honors the `RUSTCALL_EXTRACT` environment
variable, otherwise uses the binary built by `Pkg.build("RustCall")`, whose
location `native_product_candidates(:extractor)` decides (#258).
"""
function extractor_path()
    lock(_EXTRACTOR_LOCK) do
        if !isempty(_EXTRACTOR_PATH[]) && isfile(_EXTRACTOR_PATH[])
            return _EXTRACTOR_PATH[]
        end
        candidates = native_product_candidates(:extractor)
        for c in candidates
            if isfile(c)
                _EXTRACTOR_PATH[] = c
                return c
            end
        end
        throw(ExtractorError("""
        rustcall-extract binary not found. Looked at:
        $(join("  " .* candidates, "\n"))

        Run `using Pkg; Pkg.build("RustCall")` to build it, or set the
        RUSTCALL_EXTRACT environment variable to an existing binary.
        """))
    end
end

"""
    extractor_digest() -> String

SHA-256 of the extractor binary's bytes. **Not** part of a cache key on its
own since #372: a patch release rebuilds the binary from unchanged sources and
these bytes move with it, against the promise that a patch keeps the cache.
`extractor_source_digest` is what every key folds in; this digest is its
fallback identity (`binary:<sha256>`) for a selected binary without a trusted
identity record, and a diagnostic otherwise.
"""
function extractor_digest()
    lock(_EXTRACTOR_LOCK) do
        if isempty(_EXTRACTOR_DIGEST[])
            _EXTRACTOR_DIGEST[] = bytes2hex(open(sha256, extractor_path()))
        end
        return _EXTRACTOR_DIGEST[]
    end
end

"""
    extractor_source_digest() -> String

How a cache key identifies the **selected** extractor (#372, #409): the source
digest `deps/build.jl` computed from Cargo's own view of the build and stored
beside the binary (`EXTRACTOR_IDENTITY_FILENAME`, `write_extractor_identity!`),
trusted only while the binary still has the SHA-256 the record names and only
when that build was one the identity describes (a plain build of this tree's
own layout: the closed rule of #413). Any other binary — one `RUSTCALL_EXTRACT`
points at, one built from another layout or under flags, a wrapper or a
source replacement, one whose record is missing or stale — is identified by its **bytes**
(`binary:<sha256>`, `extractor_digest`): exact for that executable, and a
namespace a source digest cannot collide with.

Not by the binary's bytes alone, which a patch release changes (`-C metadata`
folds the crate version in) although nothing it emits did; not by this
checkout's sources, which describe the tree and not the executable that runs;
and no longer by anything the binary says about itself — a build script can
enumerate the manifests but not what Cargo honours beyond them.
"""
function extractor_source_digest()
    lock(_EXTRACTOR_LOCK) do
        if isempty(_EXTRACTOR_SOURCE_DIGEST[])
            path = extractor_path()
            record = read_extractor_identity(path)
            reported = if record !== nothing && get(record, "canonical", false) === true
                String(get(record, "source_digest", ""))
            else
                ""
            end
            if !occursin(r"^[0-9a-f]{64}$", reported)
                reported = "binary:" * bytes2hex(open(sha256, path))
            end
            _EXTRACTOR_SOURCE_DIGEST[] = String(reported)
        end
        return _EXTRACTOR_SOURCE_DIGEST[]
    end
end

"""
    _rust_sources_digest(dirs...) -> String

SHA-256 over the `src/*.rs` and `Cargo.toml` files of the given crate
directories, sorted by path. Used so that editing `rustcall_julia_macros` or
`rustcall_julia_core` invalidates artifacts built through Cargo.
"""
function _rust_sources_digest(dirs::AbstractString...)
    ctx = IOBuffer()
    for dir in dirs
        files = String[]
        manifest = joinpath(dir, "Cargo.toml")
        isfile(manifest) && push!(files, manifest)
        source = joinpath(dir, "src")
        for (root, _, names) in (isdir(source) ? walkdir(source) : ())
            for n in names
                if endswith(n, ".rs")
                    push!(files, joinpath(root, n))
                end
            end
        end
        for f in sort(files)
            print(ctx, relpath(f, dir), "\0")
            # A manifest enters without its `[package] version` or the
            # exact requirement it puts on a sibling release crate
            # (`_identity_file_bytes`, #372, #451): the crates hashed here
            # are bumped as a set — `rustcall_extract` with the release, the
            # published three on their own semver — and a version-only bump
            # must not move every cache key by rewriting those lines.
            write(ctx, _identity_file_bytes(String(f)))
            print(ctx, "\0")
        end
    end
    return bytes2hex(sha256(take!(ctx)))
end


# The crates a user's build compiles from *this tree*: `rustcall_julia_macros`
# and its proc-macro implementation, which carry `rustcall_julia_core` into every
# `#[julia]` crate's build and the runtime module `rt.rs`. The extractor is
# identified separately, by the binary that actually runs
# (`extractor_source_digest`).
const _FINGERPRINT_CRATES = ("rustcall_julia_core", "rustcall_julia_macros", "rustcall_julia_macros_impl")

# The lines `toolchain_fingerprint` hashes, and whether the compiler in them
# was actually identified. Separate so a test can assert what is — and is
# not — in a cache key.
function _toolchain_fingerprint_inputs()
    deps = joinpath(dirname(dirname(@__DIR__)), "deps")
    compiler, identified = _toolchain_compiler_identity()
    # A probe that failed answers `""` and is not memoized (#649); a
    # fingerprint hashing that answer describes no configuration the compiler
    # has, so it counts as unidentified and is not memoized either.
    cfg = _rustc_cfg_text()
    parts = String[
        "schema=$(MANIFEST_SCHEMA_VERSION)",
        "extractor=$(extractor_source_digest())",
        "sources=$(_rust_sources_digest((joinpath(deps, c) for c in _FINGERPRINT_CRATES)...))",
        "compiler=$(compiler)",
        "target=$(Sys.MACHINE)",
        "cfg=$(bytes2hex(sha256(cfg)))",
    ]
    return parts, identified && !isempty(cfg)
end

"""
    toolchain_fingerprint() -> String

Fingerprint of everything that influences generated code besides the user's
source. The lines hashed are `_toolchain_fingerprint_inputs()`, so a test can
see them:

- `schema=` — the manifest schema identifier;
- `extractor=` — the identity of the selected extractor
  (`extractor_source_digest`);
- `sources=` — the sources of `rustcall_julia_core`, `rustcall_julia_macros`
  and `rustcall_julia_macros_impl` in this tree, with each crate's
  `[package] version` left out (`_identity_file_bytes`), because a user's
  `#[julia]` build compiles them from here;
- `compiler=` — the compiler that actually runs (`artifact_compiler_identity`);
- `target=` — the host target (`Sys.MACHINE`);
- `cfg=` — a digest of `rustc --print cfg` under the default compiler's flags.

Included in all cache keys.

# What identifies the extractor (#372, #409, #417)

Through v0.3.x the extractor entered as a digest of its executable. A patch
release bumps `rustcall_extract`'s package version, and Cargo folds the version
into `-C metadata`, so the same sources produce a byte-different binary —
every cache key would have moved on a release that promises to keep them. The
extractor therefore enters as the source digest `deps/build.jl` recorded beside
the binary it built (`extractor_source_digest`), trusted only while that binary
is unchanged and was a plain build of this tree's layout; any other binary —
including whatever `RUSTCALL_EXTRACT` names without such a record — enters by
its bytes (`binary:<sha256>`). The binary reports nothing about itself: the
`source-digest` subcommand it answered through v0.4.x was removed in v0.5
(#417).

# Missing toolchain (#252)

`artifact_compiler_identity` throws when `rustc`/`cargo` cannot be identified,
because an unidentifiable compiler cannot be part of a trustworthy key. This
function then records `_TOOLCHAIN_COMPILER_UNIDENTIFIED` instead and does not
memoize the result, so callers that only need *a* fingerprint (`ArtifactId`'s
default, test skipping, `_reset_extractor_state!` round-trips) keep working
without a compiler, and a compiler appearing later is picked up.

It is **not** total, though: the `extractor=` line needs the extractor, so
without one this raises the `ExtractorError` of `extractor_path`.

Paths that are about to compile are the ones that must refuse: they go through
`ArtifactId`, whose `compiler` field calls `artifact_compiler_identity` directly
and raises `RustError`.
"""
function toolchain_fingerprint()
    lock(_EXTRACTOR_LOCK) do
        if isempty(_TOOLCHAIN_FINGERPRINT[])
            parts, identified = _toolchain_fingerprint_inputs()
            fingerprint = bytes2hex(sha256(join(parts, "\n")))
            @debug "Computed RustCall toolchain fingerprint" fingerprint components = join(parts, "\n")
            # A fingerprint computed without a usable toolchain describes
            # nothing that could have been compiled; never memoize it.
            identified || return fingerprint
            _TOOLCHAIN_FINGERPRINT[] = fingerprint
        end
        return _TOOLCHAIN_FINGERPRINT[]
    end
end

"""
    _TOOLCHAIN_COMPILER_UNIDENTIFIED

Placeholder recorded in `toolchain_fingerprint` when no `rustc`/`cargo` can be
identified. Deliberately not a version string, and never `"unknown"`: nothing
compiled can carry it, because every compile path resolves the compiler through
`artifact_compiler_identity`, which raises instead (#252).
"""
const _TOOLCHAIN_COMPILER_UNIDENTIFIED = "unidentified-toolchain"

function _toolchain_compiler_identity()
    try
        return artifact_compiler_identity(), true
    catch e
        e isa RustError || rethrow()
        return _TOOLCHAIN_COMPILER_UNIDENTIFIED, false
    end
end

"""
    _reset_extractor_state!()

Forget the cached extractor path/digest, the fingerprint and the memoized
`rustc` / Cargo cfg probes (used by tests after rebuilding or swapping the
extractor or the toolchain).
"""
function _reset_extractor_state!()
    lock(_EXTRACTOR_LOCK) do
        _EXTRACTOR_PATH[] = ""
        _EXTRACTOR_DIGEST[] = ""
        _EXTRACTOR_SOURCE_DIGEST[] = ""
        _TOOLCHAIN_FINGERPRINT[] = ""
        # The cfg probes answer for the toolchain the fingerprint names; a
        # fingerprint recomputed after a swap must not hash a stale answer.
        empty!(_RUSTC_CFG_TEXT)
        empty!(_CARGO_CFG_TEXT)
    end
    lock(_EXPANSION_LOCK) do
        empty!(_EXPANSION_CACHE)
    end
    return nothing
end

# ----------------------------------------------------------------------------
# Running the extractor
# ----------------------------------------------------------------------------

function _run_extractor(args::Vector{String}; stdin_data::Union{Nothing, String} = nothing)
    # `::String` so the spawn below is inferred from here: `extractor_path()`
    # reads a registry under a lock and returns `Any`, and behind an `Any` the
    # command construction and the spawn are dynamic calls the image cannot keep
    # (#449).
    exe = extractor_path()::String
    out = IOBuffer()
    err = IOBuffer()
    cmd = `$exe $args`
    proc = if stdin_data === nothing
        run(pipeline(cmd; stdout = out, stderr = err); wait = false)
    else
        run(pipeline(cmd; stdin = IOBuffer(stdin_data), stdout = out, stderr = err); wait = false)
    end
    wait(proc)
    if !success(proc)
        throw(ExtractorError("rustcall-extract $(join(args, " ")) failed:\n$(String(take!(err)))"))
    end
    return String(take!(out))
end

function _parse_manifest(text::AbstractString)
    dict = try
        TOML.parse(String(text))
    catch e
        throw(ExtractorError("failed to parse manifest TOML: $e"))
    end
    version = get(dict, "schema_version", nothing)
    version == MANIFEST_SCHEMA_VERSION ||
        throw(ExtractorError(_schema_mismatch_message("manifest", version)))
    return dict
end

"""
    ExpandedInline

Result of expanding an inline `rust\"\"\"` block: the transformed source that goes
to `rustc` and the manifest describing it.
"""
struct ExpandedInline
    source::String
    manifest::Dict{String, Any}
end

# Keyed by source, cfg mode and a digest of the cfg set actually used, so a
# later `set_default_compiler` (other target / opt-level) re-expands.
const _EXPANSION_CACHE = _state_view(:expansion_cache,
    Dict{Tuple{String, Symbol, String}, ExpandedInline}())
const _EXPANSION_LOCK = ReentrantLock()

# `rustc --print cfg` output and the file handed to the extractor, keyed by the
# rustc flags that decide the configuration.
const _RUSTC_CFG_TEXT = _state_view(:rustc_cfg_text, Dict{Vector{String}, String}())
# cfg files handed to the extractor, keyed by the digest of their content.
const _RUSTC_CFG_FILE = _state_view(:rustc_cfg_file, Dict{String, String}())

"""
    _cfg_rustc_flags(compiler = get_default_compiler()) -> Vector{String}

The rustc flags that decide `#[cfg]` predicates for direct `rustc` builds:
the same target and codegen options `compile_rust_to_shared_lib` passes, so
`debug_assertions`, `panic = "..."` and `target_*` agree with the library that
is actually built.

The panic flag comes from `inline_rustc_policy()` — the same policy the compile
path reads — rather than being written out again here. When the two disagreed,
the probe said `panic = "abort"` while the build unwound, so a
`#[cfg(panic = "unwind")]` item was pruned from the manifest and never reported
even though rustc compiled it, and a `#[cfg(panic = "abort")]` item was
reported and then did not exist (#244, #277 Phase B).
"""
function _cfg_rustc_flags(compiler = get_default_compiler())
    panic_flags = rustc_panic_flags(inline_rustc_policy())
    return String[
        "--target=$(compiler.target_triple)",
        "-C", "opt-level=$(compiler.optimization_level)",
        (panic_flags === missing ? String[] : panic_flags)...,
    ]
end

# Cargo-side cfg: obtained from Cargo itself so profile overrides
# (`CARGO_PROFILE_RELEASE_*`), `RUSTFLAGS` / `CARGO_ENCODED_RUSTFLAGS` and
# `.cargo/config` settings are reflected. Cached per session and environment.
const _CARGO_CFG_TEXT = _state_view(:cargo_cfg_text, Dict{String, String}())

"""
    _cargo_probe_profile() -> String

The `[profile.release]` section RustCall writes into every Cargo project it
generates (`// cargo-deps:` blocks, `@rust_crate` wrapper crates).
"""
_cargo_probe_profile() = "[profile.release]\nopt-level = 3\nlto = true\n"

"""
    _cargo_cfg_env_key() -> String

The environment that can change Cargo's effective rustc configuration.
"""
# Environment variables that change rustc's configuration for a Cargo build.
# Deliberately an allowlist: `CARGO_*` also holds registry credentials
# (`CARGO_REGISTRIES_<name>_TOKEN`, `CARGO_REGISTRY_TOKEN`), which must never
# end up in a snapshot embedded in generated code or a precompile cache.
const _CARGO_CFG_ENV_PREFIXES = ("CARGO_PROFILE_", "CARGO_BUILD_", "CARGO_CFG_",
                                 "CARGO_ENCODED_RUSTFLAGS")
# `CARGO_HOME` is a path, not a secret: it selects the Cargo configuration
# (`$CARGO_HOME/config.toml`, e.g. `[build] rustflags`) the cfg probe observes.
const _CARGO_CFG_ENV_NAMES = ("RUSTFLAGS", "RUSTC", "RUSTC_WRAPPER", "RUSTDOCFLAGS",
                              "RUSTUP_TOOLCHAIN", "CARGO_HOME")
# Per-target settings, `CARGO_TARGET_<TRIPLE>_<SETTING>`: `_RUSTFLAGS` carries
# `--cfg` and codegen flags like `RUSTFLAGS` does, `_LINKER` decides what links
# the cdylib. `_RUNNER` only wraps `cargo run`/`cargo test` and cannot change
# the artifact, so it is not tracked; neither is `CARGO_TARGET_DIR`.
const _CARGO_TARGET_ENV_SUFFIXES = ("_RUSTFLAGS", "_LINKER")
const _SECRET_ENV_FRAGMENTS = ("TOKEN", "SECRET", "PASSWORD", "CREDENTIAL", "AUTH", "KEY")

function _is_cargo_env_key(k::AbstractString)
    up = uppercase(String(k))
    any(f -> occursin(f, up), _SECRET_ENV_FRAGMENTS) && return false
    up in _CARGO_CFG_ENV_NAMES && return true
    any(p -> startswith(up, p), _CARGO_CFG_ENV_PREFIXES) && return true
    return startswith(up, "CARGO_TARGET_") && any(s -> endswith(up, s), _CARGO_TARGET_ENV_SUFFIXES)
end

"""
    _cargo_config_digest(env = ENV; dir = nothing) -> String

Digest of the **effective** Cargo configuration, or `"absent"` when there is
none: the file can set `[build] rustflags` and friends, which the cfg probe
observes and which change what is produced, so its content belongs in the
environment snapshot — the same `CARGO_HOME` with an edited config is a
different configuration.

Two sources, in Cargo's own order:

1. the project-local chain, when `dir` names the directory a build runs in:
   `<dir>/.cargo/config.toml`, then the same file in every ancestor directory,
   as Cargo searches it (#278, deferred from #272);
2. the Cargo home file (`\$CARGO_HOME/config.toml`, falling back to `config`;
   `~/.cargo` when `CARGO_HOME` is unset).

Only the *depth* of a project-local file and its content reach the digest,
never its absolute path, so moving a checkout does not invalidate anything.
With `dir = nothing` (the default, used by `_cargo_cfg_env_key`, which runs
before any project directory exists) only the home file is considered.
"""
function _cargo_config_digest(env = ENV; dir::Union{Nothing, AbstractString} = nothing)
    io = IOBuffer()
    found = false

    if dir !== nothing
        for (depth, d) in enumerate(_cargo_config_search_dirs(dir))
            for name in ("config.toml", "config")
                path = joinpath(d, ".cargo", name)
                isfile(path) || continue
                print(io, "project:", depth, "=", bytes2hex(sha256(read(path))), "\n")
                found = true
                break
            end
        end
    end

    home = get(env, "CARGO_HOME", joinpath(homedir(), ".cargo"))
    for name in ("config.toml", "config")
        path = joinpath(home, name)
        isfile(path) || continue
        home_digest = bytes2hex(sha256(read(path)))
        # With no project-local file this is the whole digest, which keeps the
        # pre-#278 value shape for the `#cargo-config=` snapshot line.
        found || return home_digest
        print(io, "home=", home_digest, "\n")
        found = true
        break
    end

    found || return "absent"
    return bytes2hex(sha256(take!(io)))
end

"""
    _cargo_config_files(env = ENV; dir = nothing) -> Vector{String}

The Cargo configuration files that are in effect for a build under `dir`, in
the order `_cargo_config_digest` reads them: the nearest `.cargo/config.toml`
(or `.cargo/config`) of `dir` and each ancestor, then `CARGO_HOME`'s.

The same files, so a caller that must *track* them cannot drift from the
digest that decides the artifact key. A generated crate module declares them as
precompile dependencies (#339 review): they can change the compiler flags and
therefore the binary, without any file of the crate changing.
"""
function _cargo_config_files(env = ENV; dir::Union{Nothing, AbstractString} = nothing)
    files = String[]
    if dir !== nothing
        for d in _cargo_config_search_dirs(dir)
            for name in ("config.toml", "config")
                path = joinpath(d, ".cargo", name)
                if isfile(path)
                    push!(files, path)
                    break
                end
            end
        end
    end
    home = get(env, "CARGO_HOME", joinpath(homedir(), ".cargo"))
    for name in ("config.toml", "config")
        path = joinpath(home, name)
        if isfile(path)
            push!(files, path)
            break
        end
    end
    return files
end

# `dir` and each of its ancestors, nearest first — where Cargo looks for
# `.cargo/config.toml`.
function _cargo_config_search_dirs(dir::AbstractString)
    out = String[]
    current = try
        abspath(String(dir))
    catch
        String(dir)
    end
    while true
        push!(out, current)
        parent = dirname(current)
        (isempty(parent) || parent == current) && break
        current = parent
    end
    return out
end

# The environment snapshot is `NAME=value` lines; lines starting with `#` are
# metadata that describes the environment without being a variable.
const _CARGO_CONFIG_LINE = "#cargo-config="

function _cargo_cfg_env_key(env::AbstractDict = ENV)
    keys = sort!(filter(_is_cargo_env_key, collect(String, Base.keys(env))))
    lines = String["$k=$(env[k])" for k in keys]
    push!(lines, _CARGO_CONFIG_LINE * _cargo_config_digest(env))
    return join(lines, "\n")
end

"""
    _cargo_build_env(snapshot::AbstractString) -> Dict{String, String}

The process environment with the Cargo/RUSTFLAGS settings replaced by those
recorded in `snapshot` (a `_cargo_cfg_env_key` text): variables
absent from the snapshot are removed, recorded ones restored. Used to build a
`// cargo-deps:` block under the configuration its wrappers were generated for.
"""
function _cargo_build_env(snapshot::AbstractString)
    env = Dict{String, String}(k => v for (k, v) in ENV if !_is_cargo_env_key(k))
    for line in split(snapshot, '\n'; keepempty = false)
        startswith(line, '#') && continue   # metadata, not a variable
        k, v = split(line, '='; limit = 2)
        env[String(k)] = String(v)
    end
    return env
end

"""
    _cargo_build_env_for(cargo_env) -> (env, key)

The environment a Cargo-backed block is built under and the snapshot text that
identifies it. `cargo_env === nothing` means no snapshot was recorded (a
reload of a block stored by an older RustCall): build under the current
environment. A `String` is the snapshot recorded at macro-expansion time and
is authoritative even when empty: `""` means *no* tracked Cargo variable was
set then, so any `RUSTFLAGS` / profile override present now is cleared rather
than inherited — the wrappers were generated for the configuration without it.
"""
function _cargo_build_env_for(cargo_env::Union{Nothing, AbstractString})
    cargo_env === nothing && return (nothing, _cargo_cfg_env_key())
    snapshot = String(cargo_env)
    return (_cargo_build_env(snapshot), snapshot)
end

"""
    _cargo_cfg_text() -> String

`rustc --print cfg` as Cargo runs rustc for the release builds RustCall
performs: a dependency-free probe crate with the same `[profile.release]`
is built once per session (and per Cargo/RUSTFLAGS environment) with
`cargo rustc --release --lib -- --print cfg`, so `debug_assertions`,
`panic`, `overflow_checks` and `target_*` match the real Cargo build. Empty
when cargo is unavailable or the probe fails; that answer is not cached, so the
next call probes again (#649).
"""
function _cargo_cfg_text(env::AbstractDict = ENV)
    # The pinned panic strategy is part of the key: it is part of the
    # environment the probe runs under, so it decides the answer. `env` is the
    # environment the probe runs under and is keyed by — a crate build passes
    # its snapshot's (#481).
    key = _cargo_probe_profile() * "\n" * _cargo_cfg_env_key(env) * "\n" *
          string(inline_cargo_policy().panic_strategy)
    lock(_EXTRACTOR_LOCK) do
        cached = get(_CARGO_CFG_TEXT, key, nothing)
        cached === nothing || return cached
        # Probed outside STATE (the view's lock is taken only to read and to
        # publish), and published only when it answered: a failed probe is
        # `""` for this call, never for the session (#649).
        text = try
            mktempdir() do dir
                mkpath(joinpath(dir, "src"))
                write(joinpath(dir, "src", "lib.rs"), "")
                write(joinpath(dir, "Cargo.toml"),
                      "[package]\nname = \"rustcall_cfg_probe\"\nversion = \"0.0.0\"\nedition = \"2021\"\n\n" *
                      "[lib]\npath = \"src/lib.rs\"\n\n" * _cargo_probe_profile())
                # The probe must run under the same environment the
                # build does, or it decides `#[cfg(panic = ...)]` against a
                # different profile than the artifact is compiled with:
                # RustCall pins `unwind` for the builds it drives (#244),
                # while an inherited `CARGO_PROFILE_RELEASE_PANIC` would
                # otherwise reach only the probe.
                probe_env = something(_cargo_panic_env(inline_cargo_policy(), env, true),
                                      env)
                cmd = setenv(`$(cargo()) rustc -q --release --lib -- --print cfg`,
                             Dict{String, String}(probe_env); dir = dir)
                out = read(cmd, String)
                # Keep only cfg lines (`name` or `name="value"`).
                join(filter(l -> occursin(r"^[A-Za-z_][A-Za-z0-9_]*(=\".*\")?$", l), split(out, '\n')), "\n") * "\n"
            end
        catch e
            e isa InterruptException && rethrow()
            @debug "The Cargo cfg probe failed" exception = e
            nothing
        end
        text === nothing && return ""
        return get!(_CARGO_CFG_TEXT, key, text)
    end
end

"""
    _rustc_cfg_text(flags = _cfg_rustc_flags()) -> String

Output of `rustc --print cfg` under `flags` (cached per session and flag set).
Empty when rustc is unavailable or the probe fails — an answer that is not
cached, so the next call probes again; the extractor then treats every item as
active, which is the pre-#264 behaviour.
"""
function _rustc_cfg_text(flags::Vector{String} = _cfg_rustc_flags())
    lock(_EXTRACTOR_LOCK) do
        cached = get(_RUSTC_CFG_TEXT, flags, nothing)
        cached === nothing || return cached
        # As `_cargo_cfg_text`: probed outside STATE, memoized only when it
        # answered (#649).
        text = try
            read(rustc_command(["--print", "cfg", flags...]), String)
        catch e
            e isa InterruptException && rethrow()
            @debug "The rustc cfg probe failed" flags exception = e
            nothing
        end
        text === nothing && return ""
        return get!(_RUSTC_CFG_TEXT, copy(flags), text)
    end
end

"""
    _crate_build_cfg_text(crate_path; profile = "release") -> String

`rustc --print cfg` **as Cargo runs it for that crate**: the crate's own
features (its defaults and whatever its manifest enables), its build script's
`cargo:rustc-cfg` output, its `[profile]` settings and the `.cargo/config.toml`
chain above it all decide the result, because the probe runs Cargo *in the
crate directory*:

    cargo rustc -q --release --lib -- --print cfg

That is the difference from `_cargo_cfg_text`, which probes a dependency-free
crate RustCall generates and therefore knows nothing about another crate's
features. It is what lets an external crate be scanned under the configuration
it is actually built with, so two mutually exclusive `#[cfg(feature = ...)]`
variants of one `#[julia] fn` collapse to the one that exists instead of
staying ambiguous (`_manifest_registry_entries`, #279 / #277 Phase B).

Empty when cargo is unavailable or the probe fails — a crate that does not
build, or a workspace member Cargo refuses to probe. The caller must treat an
empty result as "unknown" and fall back to the lenient scan; guessing a
configuration is worse than not deciding one.

The probe is intentionally **not memoized**. A digest can cover the manifest,
`build.rs` and Cargo config, but a build script may read an environment
variable, a generated file, or a sibling crate and emit a different
`cargo::rustc-cfg` with its own source unchanged. Reusing a probe in that case
can register the wrong ABI for the functions the new build exports (#255,
#291). The extra Cargo invocation is deliberate; correctness is more
important than the probe's small amount of wall time.

`features` passes extra Cargo feature flags (`--no-default-features`,
`--all-features`, `--features x`) so a caller can ask what the configuration
looks like under a *different* feature set than the crate's default — which is
how #275 scans a PyO3 crate under the feature set its wrapper would be built
with. They are passed directly to each probe.

`--print cfg` still resolves and builds the crate's dependencies, but every
caller today has just built the crate anyway. It builds them into
`target_directory`: by default `crate_target_directory(crate_path)`, the
directory the direct build of the same crate uses, so the two share that work
and neither writes into the crate (#445). Hot reload rebuilds the direct build,
so it probes there too; a caller that builds elsewhere passes that directory
instead.
"""
# The cfg lines of `rustc --print cfg` output (`name` or `name="value"`), without
# Cargo's own chatter: the one reader of that output for every probe.
_printed_cfg_lines(out::AbstractString) =
    join(filter(l -> occursin(r"^[A-Za-z_][A-Za-z0-9_]*(=\".*\")?$", l), split(out, '\n')), "\n") * "\n"

function _crate_build_cfg_text(crate_path::AbstractString; profile::AbstractString = "release",
                               memo::Bool = true, features::Vector{String} = String[],
                               target_directory::Union{Nothing, AbstractString} = nothing,
                               env::Union{Nothing, AbstractDict} = nothing)
    path = abspath(String(crate_path))
    target = target_directory === nothing ? _crate_target!(path) :
             abspath(String(target_directory))
    probe = () -> begin
            try
                flag = profile == "release" ? `--release` : ``
                # The probe compiles the crate's dependencies. They go where
                # the build of the same crate puts them — by default the direct
                # build's directory under RustCall's cache, never the crate's
                # own `target/` (#445) — so the two share that work and a build
                # script sees one OUT_DIR.
                # `env`, when given, is the whole environment of the probe —
                # a hot reload passes the one its record prescribes, so the
                # cfg set is decided by the recorded build, not by whatever
                # `ENV` holds at this moment (#474 review).
                network = env === nothing ? _cargo_network_args() : _cargo_network_args(env)
                probe_cmd = `$(cargo()) rustc -q $flag $network $features --lib -- --print cfg`
                cmd = env === nothing ? setenv(probe_cmd; dir = path) :
                      setenv(probe_cmd, Dict{String, String}(env); dir = path)
                cmd = addenv(cmd, "CARGO_TARGET_DIR" => target)
                _printed_cfg_lines(read(cmd, String))
            catch e
                @debug "Could not probe the build cfg of $(path)" exception = e
                ""
            end
    end
    # `memo` remains as a source-compatible keyword for callers that used the
    # old API; both values now mean "probe the crate that is actually being
    # built".
    _ = memo
    return probe()
end

"""
    _cfg_mode(cfg) -> Symbol

Normalize the `cfg` keyword: `:strict` (direct `rustc` builds: the full
configuration of the actual compiler invocation), `:cargo` (a full evaluation
of Cargo's effective configuration: for the projects RustCall generates for
`// cargo-deps:` blocks the text is `_cargo_cfg_text` — RustCall writes that
project itself, so it has no build script and declares no features and the
probe is authoritative — and for an external crate it is the text its caller
probed from the crate's own build, `_crate_build_cfg_text` or
`_wrapper_probe_cfg_text`), `:lenient` (`scan_crate`'s default for an external
crate whose build configuration is not known: only target predicates are
decided, against `_cargo_cfg_text` unless a `cfg_text` is passed) or `:none`
(report everything, used for the platform-independent golden corpus).
`true`/`false` map to `:strict`/`:none`.
"""
_cfg_mode(cfg::Symbol) = cfg in (:strict, :cargo, :lenient, :none) ? cfg :
    throw(ArgumentError("cfg must be :strict, :cargo, :lenient or :none"))
_cfg_mode(cfg::Bool) = cfg ? :strict : :none

"""
    _cfg_snapshot(cfg) -> String

The cfg text (`rustc --print cfg` under the current default compiler's flags)
that expansion under `cfg` uses; empty for `:none`. The `rust` string macro captures it at
macro-expansion time and hands the same snapshot to the run-time compile step,
so the Julia wrappers emitted by the macro and the source compiled later are
derived from one configuration even if `set_default_compiler` ran in between.
"""
function _cfg_snapshot(cfg)
    mode = _cfg_mode(cfg)
    mode === :none && return ""
    mode === :strict && return _rustc_cfg_text()
    return _cargo_cfg_text()
end

"""
    _cfg_file_args(cfg; cfg_text = _cfg_snapshot(cfg)) -> Vector{String}

`--cfg-file FILE [--cfg-lenient]` for the extractor, so `#[cfg]`-disabled
items are dropped from manifests and expanded sources (see [`_cfg_mode`]).
The file holds `cfg_text` and is written once per distinct text. Empty for
`:none`, or when rustc is unavailable (empty text).
"""
function _cfg_file_args(cfg; cfg_text::AbstractString = _cfg_snapshot(cfg))
    mode = _cfg_mode(cfg)
    mode === :none && return String[]
    # `::String`: with an `AbstractString` argument the conversion is a
    # dynamic call and the digest below is compiled on `Any`, an invalidation
    # root (#449).
    text = String(cfg_text)::String
    isempty(text) && return String[]
    digest = bytes2hex(sha256(text))
    path = lock(_EXTRACTOR_LOCK) do
        existing = get(_RUSTC_CFG_FILE, digest, "")
        if isempty(existing) || !isfile(existing)
            existing, io = mktemp()
            write(io, text)
            close(io)
            _RUSTC_CFG_FILE[digest] = existing
        end
        existing
    end
    args = ["--cfg-file", path]
    # Only an external crate (`@rust_crate`) needs lenient evaluation; for a
    # Cargo project RustCall generates the probe text is the whole truth.
    mode === :lenient && push!(args, "--cfg-lenient")
    return args
end

"""
    expand_inline(code::String) -> ExpandedInline

Expand `#[julia]` items of an inline block ahead of `rustc` and return the
manifest. Results are memoized per source text so macro expansion and the later
compile step spawn the extractor only once.

`cfg` selects how `#[cfg(...)]` predicates are evaluated (see [`_cfg_mode`]):
`:strict` (default) drops every item the direct `rustc` build would not
compile, `:cargo` evaluates against Cargo's configuration (blocks built by
Cargo), `:lenient` decides only target predicates, and `:none` keeps
everything (golden corpus comparison). `cfg_text` is the cfg
snapshot to evaluate against (default: the current compiler's, see
[`_cfg_snapshot`]); the memo key is `(code, mode, digest(cfg_text))`.
"""
function expand_inline(code::String; cfg = :strict, cfg_text::Union{Nothing, AbstractString} = nothing)
    mode = _cfg_mode(cfg)
    text = cfg_text === nothing ? _cfg_snapshot(mode) : String(cfg_text)
    mode === :none && (text = "")
    key = (code, mode, isempty(text) ? "" : bytes2hex(sha256(text)))
    cached = lock(_EXPANSION_LOCK) do
        get(_EXPANSION_CACHE, key, nothing)
    end
    cached === nothing || return cached

    result = mktempdir() do dir
        src = joinpath(dir, "block.rs")
        manifest_path = joinpath(dir, "manifest.toml")
        write(src, code)
        args = vcat(["expand", "--manifest", manifest_path], _cfg_file_args(mode; cfg_text = text), [src])
        source = _run_extractor(args)
        manifest = _parse_manifest(read(manifest_path, String))
        ExpandedInline(source, manifest)
    end
    lock(_EXPANSION_LOCK) do
        _EXPANSION_CACHE[key] = result
    end
    return result
end

"""
    extract_manifest(files::Vector{String}; mode::String, skip_unparsable=false,
                     crate_root=nothing) -> Dict

Run the extractor over source files (`mode` is `"inline"` or `"crate"`).
With `skip_unparsable`, files that are not complete Rust modules (for example
`include!("table.rs")` fragments) are skipped with a warning instead of failing.

`crate_root` (crate mode only) names the crate's root source file, usually
`src/lib.rs`. The extractor then scans the crate by following its module tree
from there — recording each item's real `module_path`, whether every enclosing
`mod` is `pub` (#275), and marrying a `#[julia] impl` block to a struct declared
in another file (#315) — instead of treating every file as a root. The tree *is*
the file list then: `files` is not passed on, because a file no `mod` reaches is
not compiled by rustc and exports nothing. The walk follows a literal
`include!("api.rs")` as well, since that file's items are compiled into the
including module (#315 review) — and the out-of-line `mod` declarations *inside*
such a fragment, resolved against the fragment's own directory the way rustc
resolves them (#343). An include whose path is not a literal, or that holds a
fragment rather than items, is left to the compiler.
"""
function extract_manifest(files::Vector{String}; mode::String, skip_unparsable::Bool = false,
                          cfg = :strict, cfg_text::Union{Nothing, AbstractString} = nothing,
                          crate_root::Union{Nothing, AbstractString} = nothing,
                          edition::AbstractString = "2021",
                          build_env::Union{Nothing, AbstractDict} = nothing)
    mode in ("inline", "crate") || throw(ArgumentError("mode must be \"inline\" or \"crate\""))
    isempty(files) && crate_root === nothing && return Dict{String, Any}(
        "schema_version" => MANIFEST_SCHEMA_VERSION, "mode" => mode,
        "functions" => Any[], "structs" => Any[])
    args = ["manifest", "--mode", mode, "--edition", String(edition)]
    skip_unparsable && push!(args, "--skip-unparsable")
    if cfg_text === nothing
        append!(args, _cfg_file_args(cfg))
    else
        append!(args, _cfg_file_args(cfg; cfg_text = cfg_text))
    end
    text = _run_extractor_with_build_env(vcat(args, _scan_inputs(files, crate_root)), build_env)
    return _parse_manifest(text)
end

function _run_extractor_with_build_env(args::Vector{String}, build_env; source_inputs = nothing)
    build_env === nothing && source_inputs === nothing && return _run_extractor(args)
    mktempdir() do dir
        command = copy(args)
        if build_env !== nothing
            environment = Dict{String, String}(String(k) => String(v) for (k, v) in build_env)
            path = joinpath(dir, "build-environment.toml")
            open(path, "w") do io
                TOML.print(io, environment; sorted = true)
            end
            append!(command, ["--build-env-file", path])
        end
        inputs_path = joinpath(dir, "inputs.toml")
        source_inputs === nothing || append!(command, ["--inputs-out", inputs_path])
        text = _run_extractor(command)
        source_inputs === nothing || append!(source_inputs, String.(TOML.parsefile(inputs_path)["files"]))
        text
    end
end

"""
    _scan_inputs(files, crate_root) -> Vector{String}

What a crate-mode scan reads: the module tree below `crate_root` when there is
one (`--crate-root`, which the extractor does not accept FILE arguments with),
otherwise every file, each as its own root.
"""
function _scan_inputs(files::Vector{String}, crate_root::Union{Nothing, AbstractString})
    crate_root === nothing && return files
    return ["--crate-root", String(crate_root)]
end

"""
    WrapperCrateSource

The `src/lib.rs` of a generated PyO3 wrapper crate and the manifest describing
what it exports (#275 Phase 2).

`manifest` is **not** the scan that went in: every emitted item is `exported`
with its `return_abi` filled in, and every item the generator refused carries a
`skip_reason` from the `unsupported_arg` / `unsupported_return` /
`py_result_payload` / `cfg_undecided` vocabulary. Binding the wrapper from this
manifest is what keeps the Julia definitions and the exported symbols from
drifting apart.
"""
struct WrapperCrateSource
    crate_name::String
    lib_rs::String
    manifest::Dict{String, Any}
    source_files::Vector{String}
    """
    Whether the generated `lib_rs` names `::rustcall_pyo3`, as reported by the
    generator (`rustcall_julia_core::wrap::WrapperCrate`).

    Not inferred here: Julia does not parse Rust (#264), and every proxy is wrong
    in one direction or the other — a refused defaulted callable leaves a
    `python_default` in the manifest and no dispatcher in the source, while a
    class made Python-owned by such a method has a `Py<PyAny>` handle and no
    emitted default to infer from (#371, #392 review).
    """
    uses_python_dispatch::Bool
end

WrapperCrateSource(name::String, source::String, manifest::Dict{String, Any},
                   files::Vector{String} = String[]) =
    WrapperCrateSource(name, source, manifest, files, true)

"""
    wrap_crate(files; crate_name, cfg=:strict, cfg_text=nothing,
               crate_root=nothing, skip_unparsable=false) -> WrapperCrateSource

Generate the wrapper crate for the PyO3 items of the crate scanned from `files`
(#275 Phase 2). The arguments mirror `extract_manifest` in crate mode, because
the extractor runs the *same* scan and then generates from it: what `scan_crate`
reports and what the wrapper exports cannot disagree.

`cfg` / `cfg_text` decide more than which items are reported. When the
configuration is fully resolved, an item carrying a `#[cfg]` predicate is known
to exist in the build the wrapper links against; when it is not, such an item is
refused with `cfg_undecided` rather than compiled into a call to something that
may not be there. An item marked only through
`#[cfg_attr(feature = "python", pyfunction)]` has no predicate of its own and is
unaffected — the marker is conditional, the item is not, which is what makes a
Python-free wrapper build possible at all.
"""
function wrap_crate(files::Vector{String}; crate_name::AbstractString,
                    cfg = :strict, cfg_text::Union{Nothing, AbstractString} = nothing,
                    crate_root::Union{Nothing, AbstractString} = nothing,
                    edition::AbstractString = "2021",
                    skip_unparsable::Bool = false,
                    build_env::Union{Nothing, AbstractDict} = nothing)
    isempty(files) && crate_root === nothing &&
        throw(ArgumentError("wrap_crate needs at least one source file"))
    args = ["wrap", "--crate-name", String(crate_name), "--edition", String(edition)]
    skip_unparsable && push!(args, "--skip-unparsable")
    if cfg_text === nothing
        append!(args, _cfg_file_args(cfg))
    else
        append!(args, _cfg_file_args(cfg; cfg_text = cfg_text))
    end
    source_inputs = crate_root === nothing ? nothing : String[]
    text = _run_extractor_with_build_env(vcat(args, _scan_inputs(files, crate_root)), build_env;
                                         source_inputs = source_inputs)
    doc = try
        TOML.parse(text)
    catch e
        throw(ExtractorError("failed to parse wrapper crate TOML: $e"))
    end
    version = get(doc, "schema_version", nothing)
    version == MANIFEST_SCHEMA_VERSION ||
        throw(ExtractorError(_schema_mismatch_message("wrapper crate", version)))
    manifest = get(doc, "manifest", nothing)
    manifest isa AbstractDict ||
        throw(ExtractorError("wrapper crate output has no [manifest] table"))
    return WrapperCrateSource(String(get(doc, "crate_name", String(crate_name))),
                              String(get(doc, "lib_rs", "")),
                              Dict{String, Any}(manifest),
                              source_inputs === nothing ? copy(files) : source_inputs,
                              # Declaring an alias that is not needed only adds a
                              # dependency; omitting a needed one does not compile.
                              Bool(get(doc, "uses_python_dispatch", true)))
end

"""
    extract_manifest(code::String; mode::String) -> Dict

Run the extractor over a single source string.
"""
function extract_manifest(code::String; mode::String, cfg = :strict)
    mktempdir() do dir
        src = joinpath(dir, "source.rs")
        write(src, code)
        extract_manifest([src]; mode = mode, cfg = cfg)
    end
end

"""
    SpecializedFunction

Result of instantiating a generic function via `rustcall-extract specialize`.
"""
struct SpecializedFunction
    source::String
    name::String
    symbol::String                    # exported C symbol, `rustcall_<ffi_name>` (#279, #300)
    arg_types::Vector{String}
    return_type::String
    arg_abis::Vector{String}          # manifest `abi` per argument ("string", "str", "option_str", ... or "")
    has_owned_string_helper::Bool     # returns `<ffi_name>_RustCallOwnedString`, freed by `<ffi_name>_free_rust_string`
    has_borrowed_string_helper::Bool  # returns `<ffi_name>_RustCallBorrowedString`
    ffi_name::String                  # the stem of those symbols: `name`, module-qualified (#300)
end

"""
    specialize_generic(source, fn_name, bindings, new_name) -> SpecializedFunction

Instantiate generic function `fn_name` found in `source` with the given
`param => rust_type` bindings under the name `new_name`. The returned source
contains the original items plus the exported specialized function.
"""
function specialize_generic(source::String, fn_name::String,
                            bindings::Vector{Pair{String, String}}, new_name::String)
    mktempdir() do dir
        src = joinpath(dir, "generic.rs")
        manifest_path = joinpath(dir, "manifest.toml")
        write(src, source)
        args = ["specialize", "--fn", fn_name, "--new-name", new_name, "--manifest", manifest_path]
        for (p, t) in bindings
            push!(args, "--bind")
            push!(args, "$p=$t")
        end
        push!(args, src)
        out = _run_extractor(args)
        manifest = _parse_manifest(read(manifest_path, String))
        fn = only(manifest["functions"])
        args = get(fn, "args", Any[])
        SpecializedFunction(
            out,
            String(fn["name"]),
            _mstr(fn, "symbol"),
            String[String(a["rust_type"]) for a in args],
            String(fn["return_type"]),
            String[_mstr(a, "abi") for a in args],
            _mbool(fn, "has_owned_string_helper"),
            _mbool(fn, "has_borrowed_string_helper"),
            _ffi_name_of(fn),
        )
    end
end

"""
    specialize_generic_group(source, specs) -> (source, functions)

Instantiate several generic wrappers into one source file. `specs` is a
vector of named tuples `(fn, bindings, new_name)`, where `bindings` is the
same `Pair{String,String}` vector accepted by `specialize_generic`. This is
used by generic structs so constructor, methods, accessors, and destructor
share one cdylib and therefore one allocator.
"""
function specialize_generic_group(source::String, specs)
    isempty(specs) && throw(ArgumentError("a generic specialization group cannot be empty"))
    mktempdir() do dir
        src = joinpath(dir, "generic.rs")
        spec_path = joinpath(dir, "specializations.toml")
        manifest_path = joinpath(dir, "manifest.toml")
        write(src, source)
        entries = Dict{String, Any}[]
        for spec in specs
            push!(entries, Dict(
                "fn" => String(spec.fn),
                "new_name" => String(spec.new_name),
                "bindings" => Dict(String(first(p)) => String(last(p)) for p in spec.bindings),
            ))
        end
        open(spec_path, "w") do io
            TOML.print(io, Dict("specializations" => entries))
        end
        out = _run_extractor(["specialize-many", "--spec", spec_path,
                              "--manifest", manifest_path, src])
        manifest = _parse_manifest(read(manifest_path, String))
        functions = SpecializedFunction[]
        for fn in _mvec(manifest, "functions")
            args = get(fn, "args", Any[])
            push!(functions, SpecializedFunction(
                out,
                String(fn["name"]),
                _mstr(fn, "symbol"),
                String[String(a["rust_type"]) for a in args],
                String(fn["return_type"]),
                String[_mstr(a, "abi") for a in args],
                _mbool(fn, "has_owned_string_helper"),
                _mbool(fn, "has_borrowed_string_helper"),
                _ffi_name_of(fn),
            ))
        end
        return (source = out, functions = functions)
    end
end

# ----------------------------------------------------------------------------
# Persisting a specialization beside its compiled library (#254)
# ----------------------------------------------------------------------------

"""
    SPECIALIZATION_RECORD_SCHEMA

Version of the sidecar record `save_specialization_record` writes next to a
cached monomorphization (`<artifact key>.spec.toml` in `get_metadata_dir()`).

A record older or newer than this reads as *no record at all*, so the only
consequence of a format change is that the extractor and `rustc` run once more.
Bump it whenever the meaning of a field changes.
"""
const SPECIALIZATION_RECORD_SCHEMA = 1

"""
    SpecializationRecord

What an earlier session learned about one compiled monomorphization artifact:
the cache key of the **library** that holds it (not necessarily the key the
record itself is filed under — a batched build files several records against one
library) and, per member, the registered generic name and the
`SpecializedFunction` the extractor produced for it.

`SpecializedFunction.source` is *not* persisted: the record exists precisely so
that the source never has to be produced again. It reads back as `""`.
"""
struct SpecializationRecord
    library_key::String
    members::Vector{Pair{String, SpecializedFunction}}
end

_specialization_record_path(cache_key::AbstractString) =
    joinpath(get_metadata_dir(), "$(cache_key).spec.toml")

"""
    save_specialization_record(cache_key, record)

Write `record` for `cache_key` atomically (temp file plus rename), so a reader
never sees a half-written record. Called under `CACHE_LOCK`, like every other
cache write.
"""
function save_specialization_record(cache_key::AbstractString, record::SpecializationRecord)
    lock(CACHE_LOCK) do
        path = _specialization_record_path(cache_key)
        doc = Dict{String, Any}(
            "schema_version" => SPECIALIZATION_RECORD_SCHEMA,
            "library_key" => String(record.library_key),
            "functions" => [Dict{String, Any}(
                "member" => member,
                "name" => fn.name,
                "symbol" => fn.symbol,
                "ffi_name" => fn.ffi_name,
                "return_type" => fn.return_type,
                "arg_types" => fn.arg_types,
                "arg_abis" => fn.arg_abis,
                "has_owned_string_helper" => fn.has_owned_string_helper,
                "has_borrowed_string_helper" => fn.has_borrowed_string_helper,
            ) for (member, fn) in record.members],
        )
        # A unique name: `CACHE_LOCK` serializes this process only, and a
        # fixed `path * ".tmp"` let two sessions saving one key truncate each
        # other's file (#394, #460).
        tmp = _publish_temp_path(path)
        try
            open(io -> TOML.print(io, doc), tmp, "w")
            mv(tmp, path, force = true)
        catch
            rm(tmp; force = true)
            rethrow()
        end
        return path
    end
end

"""
    load_specialization_record(cache_key) -> Union{SpecializationRecord, Nothing}

The record filed under `cache_key`, or `nothing` when there is none, it is
unreadable, or it was written by another format version. Never throws: a
damaged record is a cache miss, and a cache miss only costs a rebuild.

"Damaged" includes a file that parses as TOML but says something a record
cannot mean — `arg_types = [1]`, a string where a list belongs. Every field is
checked for its type rather than converted and hoped for, because the callers
in `src/macros/generics.jl` treat this as a lookup: a throw here would abort a
monomorphization that the cache exists only to *speed up* (#254 review).
"""
function load_specialization_record(cache_key::AbstractString)
    path = _specialization_record_path(cache_key)
    isfile(path) || return nothing
    doc = try
        TOML.parsefile(path)
    catch e
        @debug "Ignoring an unreadable specialization record" path exception = e
        return nothing
    end
    get(doc, "schema_version", nothing) == SPECIALIZATION_RECORD_SCHEMA || return nothing
    library_key = get(doc, "library_key", nothing)
    library_key isa AbstractString || return nothing
    entries = get(doc, "functions", nothing)
    entries isa AbstractVector && !isempty(entries) || return nothing
    members = Pair{String, SpecializedFunction}[]
    for entry in entries
        entry isa AbstractDict || return nothing
        member = _record_string(entry, "member")
        member === nothing && return nothing
        symbol = _record_string(entry, "symbol")
        (symbol === nothing || isempty(symbol)) && return nothing
        name = _record_string(entry, "name", "")
        return_type = _record_string(entry, "return_type", "")
        ffi_name = _record_string(entry, "ffi_name", "")
        (name === nothing || return_type === nothing || ffi_name === nothing) && return nothing
        arg_types = _record_strings(entry, "arg_types")
        arg_abis = _record_strings(entry, "arg_abis")
        (arg_types === nothing || arg_abis === nothing) && return nothing
        length(arg_types) == length(arg_abis) || return nothing
        owned = get(entry, "has_owned_string_helper", false)
        borrowed = get(entry, "has_borrowed_string_helper", false)
        (owned isa Bool && borrowed isa Bool) || return nothing
        push!(members, member => SpecializedFunction(
            "", name, symbol, arg_types, return_type, arg_abis, owned, borrowed, ffi_name))
    end
    return SpecializationRecord(String(library_key), members)
end

# A record field that must be a string, or `nothing` when it is anything else.
# `default` is returned for an absent key; pass none to require the key.
function _record_string(entry::AbstractDict, key::AbstractString,
                        default::Union{String, Nothing} = nothing)
    value = get(entry, key, nothing)
    value === nothing && return default
    value isa AbstractString || return nothing
    return String(value)
end

# ...and a field that must be a list of strings. An absent key is an empty list;
# a list with one non-string element is a damaged record, not an empty one.
function _record_strings(entry::AbstractDict, key::AbstractString)
    value = get(entry, key, nothing)
    value === nothing && return String[]
    value isa AbstractVector || return nothing
    all(v -> v isa AbstractString, value) || return nothing
    return String[String(v) for v in value]
end

# ----------------------------------------------------------------------------
# Conversion to the emitter-facing types
# ----------------------------------------------------------------------------

_mstr(d, k) = String(get(d, k, ""))
_mbool(d, k) = Bool(get(d, k, false))
_mvec(d, k) = get(d, k, Any[])

"""
    _ffi_name_of(entry) -> String

The `ffi_name` of a manifest function or struct entry (schema 7, #300): the
stem every exported symbol of the item hangs off. A schema-7 manifest always
carries it; the fallback to `name` is for entries built by hand in tests.
"""
_ffi_name_of(entry) = (v = _mstr(entry, "ffi_name"); isempty(v) ? _mstr(entry, "name") : v)

"""
    manifest_type_params(entry) -> Vector{String}

Names of the type parameters recorded for a manifest function or struct entry.
"""
manifest_type_params(entry) = String[String(tp["name"]) for tp in _mvec(entry, "type_params")]

"""
    manifest_constraints(entry) -> Dict{Symbol, TypeConstraints}

Trait bounds recorded for a manifest function or struct entry.
"""
function manifest_constraints(entry)
    out = Dict{Symbol, TypeConstraints}()
    for tp in _mvec(entry, "type_params")
        bounds = TraitBound[TraitBound(String(b["trait_name"]),
                                       String[String(x) for x in _mvec(b, "type_params")])
                            for b in _mvec(tp, "bounds")]
        out[Symbol(tp["name"])] = TypeConstraints(bounds)
    end
    return out
end

"""
    constraints_from_strings(bounds::Dict{Symbol, String}) -> Dict{Symbol, TypeConstraints}

Convert `Dict(:T => "Copy + Add<Output = T>")` style bounds to `TypeConstraints`.
The strings are parsed by the Rust-side parser: they are placed on a synthetic
generic function and read back from its manifest.
"""
function constraints_from_strings(bounds::Dict{Symbol, String})
    isempty(bounds) && return Dict{Symbol, TypeConstraints}()
    params = join(("$(p): $(strip(b))" for (p, b) in bounds), ", ")
    snippet = "fn __rustcall_bounds<$(params)>() {}"
    sigs = manifest_function_signatures(extract_manifest(snippet; mode = "inline"); only_attributed = false)
    sig = only(sigs)
    out = Dict{Symbol, TypeConstraints}()
    for p in keys(bounds)
        out[p] = get(sig.constraints, p, TypeConstraints())
    end
    return out
end

"""
    RUSTCALL_ATTRIBUTE_ORIGINS

Manifest `attribute` values that come from a RustCall attribute, i.e. the
functions that get a Julia wrapper today. Since schema 5 the column doubles as
the *origin* of the entry and can also name a PyO3 one (`py_function`,
`py_class`, `py_methods`, `py_module`), which `@rust_crate` reports but does
not wrap (#275).
"""
const RUSTCALL_ATTRIBUTE_ORIGINS = ("julia",)

"""
    PYO3_ATTRIBUTE_ORIGINS

Manifest `attribute` values produced by the PyO3 scan of #275.
"""
const PYO3_ATTRIBUTE_ORIGINS = ("py_function", "py_class", "py_methods", "py_module")

"""
    manifest_function_signatures(manifest; only_attributed=true, origins=RUSTCALL_ATTRIBUTE_ORIGINS) -> Vector{RustFunctionSignature}

Signatures of the free functions in a manifest. With `only_attributed`, only
functions whose `attribute` origin is in `origins` are returned — by default the
`#[julia]` ones that get Julia wrappers. Pass
`origins = PYO3_ATTRIBUTE_ORIGINS` for the PyO3-scanned items instead (#275).
"""
function manifest_function_signatures(manifest::Dict; only_attributed::Bool = true,
                                      origins = RUSTCALL_ATTRIBUTE_ORIGINS)
    sigs = RustFunctionSignature[]
    handles = _manifest_handle_table(manifest)
    for f in _mvec(manifest, "functions")
        attr = _mstr(f, "attribute")
        if only_attributed && !(attr in origins)
            continue
        end
        args = _mvec(f, "args")
        push!(sigs, RustFunctionSignature(
            _mstr(f, "name"),
            String[_mstr(a, "name") for a in args],
            String[_mstr(a, "rust_type") for a in args],
            _mstr(f, "return_type"),
            _mbool(f, "is_generic"),
            manifest_type_params(f);
            symbol = _mstr(f, "symbol"),
            attribute = Symbol(attr),
            exported = _mbool(f, "exported"),
            return_kind = Symbol(_mstr(f, "return_kind")),
            ok_type = _mstr(f, "ok_type"),
            err_type = _mstr(f, "err_type"),
            inner_type = _mstr(f, "inner_type"),
            ok_abi = _mstr(f, "ok_abi"),
            err_abi = _mstr(f, "err_abi"),
            inner_abi = _mstr(f, "inner_abi"),
            ffi_name = _ffi_name_of(f),
            source = _mstr(f, "source"),
            constraints = manifest_constraints(f),
            module_path = String[String(m) for m in _mvec(f, "module_path")],
            body_has_cfg = _mbool(f, "body_has_cfg"),
            has_owned_string_helper = _mbool(f, "has_owned_string_helper"),
            has_borrowed_string_helper = _mbool(f, "has_borrowed_string_helper"),
            arg_abis = String[_mstr(a, "abi") for a in args],
            python_defaults = String[_mstr(a, "python_default") for a in args],
            python_kinds = String[_mstr(a, "python_kind") for a in args],
            callback_args = Vector{String}[String[String(t) for t in _mvec(a, "callback_args")] for a in args],
            callback_returns = String[_mstr(a, "callback_return") for a in args],
            return_abi = _mstr(f, "return_abi"),
            vis = _mstr(f, "vis"),
            skip_reason = _mstr(f, "skip_reason"),
            python_name = _mstr(f, "python_name"),
            python_path = String[String(p) for p in _mvec(f, "python_path")],
            cfg_features = String[String(c) for c in _mvec(f, "cfg_features")],
            py_arg_shapes = Union{Nothing, PyO3Shape}[_manifest_py_shape(a, "py_shape")
                                                      for a in args],
            py_return_shape = _manifest_py_shape(f, "py_return"),
            arg_handles = _manifest_arg_handles(args, handles),
            arg_slice_elements = String[_mstr(a, "slice_element") for a in args],
            arg_slice_lengths = String[_mstr(a, "slice_length") for a in args],
            return_handle = _manifest_return_handle(f, handles),
            arg_borrow_reasons = String[_mstr(a, "borrow_reason") for a in args],
        ))
    end
    return sigs
end

"""
    _is_handle_abi(abi) -> Bool

Whether an argument borrows a `#[julia]` struct (`Arg.abi` `"handle"` /
`"handle_mut"`, #565); `_is_mut_handle_abi` for the mutable borrow.
"""
_is_handle_abi(abi::AbstractString) = abi in ("handle", "handle_mut", "handle_optional", "handle_optional_mut")
_is_optional_handle_abi(abi::AbstractString) = abi in ("handle_optional", "handle_optional_mut")
_is_mut_handle_abi(abi::AbstractString) = abi in ("handle_mut", "handle_optional_mut")

"""
    _manifest_handle_table(manifest) -> Dict{String, RustHandleArg}

Every struct of the manifest by `ffi_name`, as an argument borrowing it is
described (#565). Read once per conversion.
"""
function _manifest_handle_table(manifest::Dict)
    table = Dict{String, RustHandleArg}()
    for s in _mvec(manifest, "structs")
        # A handle that stores a Python object rather than a boxed Rust value
        # (`Struct.python_owned_handle`) lends no Rust pointer.
        _mbool(s, "python_owned_handle") && continue
        ffi = _ffi_name_of(s)
        table[ffi] = RustHandleArg(ffi, String[String(m) for m in _mvec(s, "module_path")],
                                   _mstr(s, "name"))
    end
    return table
end

"""
    _manifest_arg_handles(args, handles) -> Vector{Union{Nothing, RustHandleArg}}

The borrowed struct of each argument (#565): its entry in `handles`, or
`nothing` — for an argument that borrows none, and for a handle naming no
Rust-owned struct of the manifest, which the argument plan then passes as it
always did.
"""
function _manifest_arg_handles(args, handles::Dict{String, RustHandleArg})
    return Union{Nothing, RustHandleArg}[
        _is_handle_abi(_mstr(a, "abi")) ? get(handles, _mstr(a, "handle"), nothing) : nothing
        for a in args]
end

"""
    _manifest_py_shape(entry, key) -> Union{Nothing, PyO3Shape}

The PyO3-host shape the extractor recorded under `key` (`py_shape` of an
argument or field, `py_return` of a function or method), or `nothing` when it
recorded none: a `#[julia]` item, or a manifest from an extractor that predates
the field (additive within schema 0.7; PR #525 review).
"""
function _manifest_py_shape(entry, key::AbstractString)
    table = get(entry, key, nothing)
    table isa AbstractDict || return nothing
    inner = _manifest_py_shape(table, "inner")
    kind = get(table, "kind", "opaque")
    return PyO3Shape(Symbol(isempty(kind) ? "opaque" : kind), String(get(table, "name", "")),
                     Int(get(table, "rank", 0)), inner)
end

function _manifest_method(m, handles::Dict{String, RustHandleArg} = Dict{String, RustHandleArg}())
    args = _mvec(m, "args")
    RustMethod(
        _mstr(m, "name"),
        _mbool(m, "is_static"),
        _mbool(m, "is_mutable"),
        String[_mstr(a, "name") for a in args],
        String[_mstr(a, "rust_type") for a in args],
        _mstr(m, "return_type");
        symbol = _mstr(m, "symbol"),
        is_constructor = _mbool(m, "is_constructor"),
        generic_wrapper = _mstr(m, "generic_wrapper"),
        arg_abis = String[_mstr(a, "abi") for a in args],
        python_defaults = String[_mstr(a, "python_default") for a in args],
        python_kinds = String[_mstr(a, "python_kind") for a in args],
        callback_args = Vector{String}[String[String(t) for t in _mvec(a, "callback_args")] for a in args],
        callback_returns = String[_mstr(a, "callback_return") for a in args],
        return_abi = _mstr(m, "return_abi"),
        returns_boxed_struct = _mbool(m, "returns_boxed_struct"),
        vis = _mstr(m, "vis"),
        skip_reason = _mstr(m, "skip_reason"),
        python_name = _mstr(m, "python_name"),
        accessor = _mstr(m, "accessor"),
        return_kind = Symbol(isempty(_mstr(m, "return_kind")) ?
                             (_mstr(m, "return_type") == "()" ? "unit" : "plain") :
                             _mstr(m, "return_kind")),
        ok_type = _mstr(m, "ok_type"),
        err_type = _mstr(m, "err_type"),
        inner_type = _mstr(m, "inner_type"),
        ok_abi = _mstr(m, "ok_abi"),
        err_abi = _mstr(m, "err_abi"),
        inner_abi = _mstr(m, "inner_abi"),
        # The stem the wrapper's string buffers hang off; omitted by the
        # extractor when the method has no wrapper of its own, additive within
        # schema 7 (#342). Nothing downstream re-derives it from the flavour.
        string_owner = _mstr(m, "string_owner"),
        # The impl block's attribute; omitted by the extractor when there is
        # none (an inline-mode impl), additive within schema 6 (#275 Phase 3).
        attribute = Symbol(something(_mstr_or_nothing(m, "attribute"), "none")),
        is_classmethod = _mbool(m, "is_classmethod"),
        # A trait impl's method, by its trait (additive within schema 0.7, #503).
        trait_path = _mstr(m, "trait_path"),
        # The Julia name of a trait method whose name another method of the
        # struct shares (additive within schema 0.7, #506).
        julia_name = _mstr(m, "julia_name"),
        # A generic struct's method wrapper, by the name the extractor gave it
        # (module-qualified, #462); omitted for every other method.
        generic_wrapper_name = _mstr(m, "generic_wrapper_name"),
        py_arg_shapes = Union{Nothing, PyO3Shape}[_manifest_py_shape(a, "py_shape")
                                                  for a in args],
        py_return_shape = _manifest_py_shape(m, "py_return"),
        arg_handles = _manifest_arg_handles(args, handles),
        arg_slice_elements = String[_mstr(a, "slice_element") for a in args],
        arg_slice_lengths = String[_mstr(a, "slice_length") for a in args],
        return_handle = _manifest_return_handle(m, handles),
        arg_borrow_reasons = String[_mstr(a, "borrow_reason") for a in args],
    )
end

_mstr_or_nothing(d, k) = (v = get(d, k, nothing); v === nothing || isempty(v) ? nothing : String(v))

"""
    manifest_struct_infos(manifest; origins=nothing) -> Vector{RustStructInfo}

Struct descriptions of a manifest, in the shape the Julia emitters consume.

`origins` filters on the `attribute` column: the default keeps everything a
RustCall attribute produced (`julia`, `derive_julia_struct`) and drops the
`#[pyclass]` entries the PyO3 scan adds, because nothing generates Julia types
for them yet (#275). Pass `PYO3_ATTRIBUTE_ORIGINS` to get exactly those, or an
empty tuple for no filtering at all.
"""
function manifest_struct_infos(manifest::Dict; origins = nothing)
    keep = origins === nothing ? ("julia", "derive_julia_struct", "none", "") : origins
    infos = RustStructInfo[]
    handles = _manifest_handle_table(manifest)
    for s in _mvec(manifest, "structs")
        isempty(keep) || _mstr(s, "attribute") in keep || continue
        fields = Tuple{String, String}[]
        field_abis = Dict{String, String}()
        field_vec_elements = Dict{String, String}()
        field_free_symbols = Dict{String, String}()
        getters = Dict{String, String}()
        setters = Dict{String, String}()
        pyo3_get = Dict{String, Bool}()
        pyo3_set = Dict{String, Bool}()
        python_names = Dict{String, String}()
        py_shapes = Dict{String, PyO3Shape}()
        # The extractor omits the column when it is false, so an all-read-only
        # struct and a legacy manifest both look "empty"; the presence of the
        # key anywhere says the column exists and every field gets an explicit
        # entry (#424).
        field_list = _mvec(s, "fields")
        access_column = any(f -> haskey(f, "pyo3_get") || haskey(f, "pyo3_set"), field_list)
        for f in field_list
            name = _mstr(f, "name")
            push!(fields, (name, _mstr(f, "rust_type")))
            field_abis[name] = _mstr(f, "abi")
            isempty(_mstr(f, "vec_element")) ||
                (field_vec_elements[name] = _mstr(f, "vec_element"))
            isempty(_mstr(f, "free_symbol")) ||
                (field_free_symbols[name] = _mstr(f, "free_symbol"))
            # What PyO3 itself exposes, whether or not a wrapper crate can name
            # it; the Python-host path reads through the object (#424).
            if access_column
                pyo3_get[name] = _mbool(f, "pyo3_get")
                pyo3_set[name] = _mbool(f, "pyo3_set")
            end
            # The attribute PyO3 exposes the field as (`#[pyo3(get, name =
            # "...")]`, or a raw `r#let` as `let`); the host's property (#524).
            isempty(_mstr(f, "python_name")) ||
                (python_names[name] = _mstr(f, "python_name"))
            field_shape = _manifest_py_shape(f, "py_shape")
            field_shape === nothing || (py_shapes[name] = field_shape)
            # Each accessor on its own: a `#[julia]` struct carries both, a
            # `#[pyclass]` field carries what `#[pyo3(get)]` / `#[pyo3(set)]`
            # declared, and a `set`-only field is a setter with no getter
            # rather than nothing (#307 review).
            if _mbool(f, "ffi_compatible")
                isempty(_mstr(f, "getter")) || (getters[name] = _mstr(f, "getter"))
                isempty(_mstr(f, "setter")) || (setters[name] = _mstr(f, "setter"))
            end
        end
        derives = String[String(d) for d in _mvec(s, "derives")]
        derive_options = Dict{String, Bool}("JuliaStruct" => true)
        for d in derives
            derive_options[d] = true
        end
        push!(infos, RustStructInfo(
            _mstr(s, "name"),
            manifest_type_params(s),
            RustMethod[_manifest_method(m, handles) for m in _mvec(s, "methods")],
            _mstr(s, "context_source"),
            fields,
            true,
            derive_options;
            field_abis = field_abis,
            field_vec_elements = field_vec_elements,
            field_free_symbols = field_free_symbols,
            field_getters = getters,
            field_setters = setters,
            field_pyo3_get = pyo3_get,
            field_pyo3_set = pyo3_set,
            field_python_names = python_names,
            field_py_shapes = py_shapes,
            has_clone = _mbool(s, "has_clone"),
            has_owned_string_helper = _mbool(s, "has_owned_string_helper"),
            has_borrowed_string_helper = _mbool(s, "has_borrowed_string_helper"),
            generic_wrappers = Tuple{String, String, Vector{String}}[
                (_mstr(w, "name"), _mstr(w, "source"), String[String(p) for p in _mvec(w, "type_params")])
                for w in _mvec(s, "generic_wrappers")],
            constraints = manifest_constraints(s),
            module_path = String[String(m) for m in _mvec(s, "module_path")],
            attribute = Symbol(_mstr(s, "attribute")),
            vis = _mstr(s, "vis"),
            skip_reason = _mstr(s, "skip_reason"),
            python_name = _mstr(s, "python_name"),
            python_path = String[String(p) for p in _mvec(s, "python_path")],
            pyo3_extends = _mstr(s, "pyo3_extends"),
            pyo3_options = String[String(o) for o in _mvec(s, "pyo3_options")],
            python_owned_handle = _mbool(s, "python_owned_handle"),
            cfg_features = String[String(c) for c in _mvec(s, "cfg_features")],
            ffi_name = _ffi_name_of(s),
        ))
    end
    return infos
end

function _manifest_return_handle(item, handles::Dict{String, RustHandleArg})
    name = _mstr(item, "return_handle")
    isempty(name) && return nothing
    owner = get(handles, name, nothing)
    owner === nothing && throw(ExtractorError(
        "unresolved owned return_handle `$name` for `$(_mstr(item, "name"))`: expected a concrete #[julia] owner in the manifest"))
    return owner
end
