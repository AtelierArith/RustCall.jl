# Artifact identity — one record, one hash function.
#
# Background: issue #278. "Which compiled artifact corresponds to this request?"
# used to be answered independently at twelve call sites, each with its own
# component list, its own concatenation format and its own truncation. That was
# the structural cause of #247 (lossy monomorphization key), #252 (the `rustc`
# in the key is not the `rustc` that compiles) and of the repeated Cargo cache
# patches (dependency set, then build environment).
#
# Since Phase B this file is the only place identity is computed. Every key,
# library name and temporary project name in the package comes from
# `artifact_key` / `artifact_short_id`:
#
#   direct rustc    `generate_cache_key`, `_rustc_block_identity` (src/artifacts/cache.jl,
#                   src/macros/ruststr.jl) — one value for the disk key and the name
#   Cargo           `_cargo_block_id`, `build_cargo_project_cached`
#   generics        `_monomorphization_id` (src/macros/generics.jl)
#   crate bindings  `compute_crate_hash` (src/crate_bindings/crate_bindings.jl)
#
# `scripts/lint_artifact_identity.sh` keeps it that way: no other file in src/
# may concatenate key material, truncate a digest, or name an artifact with
# Julia's session-randomized `hash()`.
#
# Design rules encoded here:
#
# 1. Exhaustive record. `ArtifactId` names every input that can change the
#    produced binary. Adding an input means adding a field, once.
# 2. Order preserving. Type parameters are a `Vector{Pair}` in declaration
#    order, never a sorted set of values, so `pair<i32,i64>` and
#    `pair<i64,i32>` can never share a key (#247).
# 3. The compiler in the key is the compiler that runs. Versions come from
#    `RustToolChain.rustc()` / `RustToolChain.cargo()`, not from a bare `rustc`
#    on `PATH`, and a version that cannot be determined is an error rather than
#    the string `"unknown"` (#252).
# 4. Injective encoding. Every field is netstring-encoded (`<byte length>:<bytes>,`)
#    so no two distinct records can produce the same byte stream. Naive
#    concatenation ("a" * "bc" == "ab" * "c") is impossible by construction.
# 5. One truncation rule, in one place. `artifact_key` is never truncated;
#    `artifact_short_id` is the only truncation in the design, and it exists
#    solely for human-readable names (library names, temp project directories).

using SHA: sha256
using TOML
using RustToolChain: rustc, cargo

"""
    ARTIFACT_ID_SCHEMA_VERSION

Version of the `ArtifactId` encoding itself. Bumping it invalidates every key
produced by `artifact_key`, which is what you want whenever a field is added,
removed or re-ordered.
"""
const ARTIFACT_ID_SCHEMA_VERSION = 1

"""
    ARTIFACT_SHORT_ID_LEN

The single truncation rule of the artifact-identity design: `artifact_short_id`
keeps this many leading hex characters (64 bits of the SHA-256 digest).

Truncation is for human-readable names only — library names, temporary Cargo
project directories, debug output. Lookup keys (`artifact_key`) are never
truncated.
"""
const ARTIFACT_SHORT_ID_LEN = 16

"""
    ArtifactId

Exhaustive record of everything that can change the binary produced for one
compilation request. Construct it with keyword arguments; every field has a
neutral default so a caller only names what applies to it.

# Fields
- `kind::String`: which pipeline produced the artifact (`"rustc"`, `"cargo"`,
  `"crate"`, `"monomorphization"`, …). Keeps otherwise-identical inputs from
  different pipelines apart.
- `source::String`: the Rust source *after* `#[julia]` expansion and wrapping —
  the text actually handed to the compiler.
- `type_params::Vector{Pair{String, String}}`: generic parameter bindings in
  **declaration order**, e.g. `["T" => "i32", "U" => "i64"]`. Order is part of
  the identity (#247).
- `target_triple::String`: target triple.
- `codegen::Vector{Pair{String, String}}`: codegen options (optimization level,
  debug info, release/debug profile, LTO, …), in a caller-fixed order.
- `cfg::Vector{String}`: `--cfg` snapshot / feature-gate state.
- `dependencies::Vector{String}`: canonical, sorted description of the
  dependency set (see `artifact_dependency_strings`).
- `features::Vector{String}`: crate features enabled for the build.
- `build_env::Vector{Pair{String, String}}`: build environment that reaches the
  compiler (`RUSTFLAGS`, `CARGO_*`, …), sorted by name.
- `toolchain::String`: `toolchain_fingerprint` — extractor digest,
  manifest schema, `rustcall_julia_core` / `rustcall_julia_macros` sources.
- `compiler::String`: identity of the compiler that actually runs, from
  `RustToolChain` (see `artifact_compiler_identity`).
- `extra::Vector{Pair{String, String}}`: escape hatch for pipeline-specific
  inputs that do not yet deserve a field of their own.

Two `ArtifactId`s are `==` exactly when they encode identically, which is
exactly when `artifact_key` agrees.
"""
struct ArtifactId
    kind::String
    source::String
    type_params::Vector{Pair{String, String}}
    target_triple::String
    codegen::Vector{Pair{String, String}}
    cfg::Vector{String}
    dependencies::Vector{String}
    features::Vector{String}
    build_env::Vector{Pair{String, String}}
    toolchain::String
    compiler::String
    extra::Vector{Pair{String, String}}
end

"""
    ArtifactId(; kind, source, ...) -> ArtifactId

Keyword constructor. `toolchain` defaults to `toolchain_fingerprint` and
`compiler` to `artifact_compiler_identity`; pass them explicitly only in
tests that need to vary them.
"""
function ArtifactId(;
    kind::AbstractString,
    source::AbstractString = "",
    type_params = Pair{String, String}[],
    target_triple::AbstractString = "",
    codegen = Pair{String, String}[],
    cfg = String[],
    dependencies = String[],
    features = String[],
    build_env = Pair{String, String}[],
    toolchain::AbstractString = toolchain_fingerprint(),
    compiler::AbstractString = artifact_compiler_identity(),
    extra = Pair{String, String}[],
)
    return ArtifactId(
        String(kind),
        String(source),
        _pairs(type_params),
        String(target_triple),
        _pairs(codegen),
        _strings(cfg),
        _strings(dependencies),
        _strings(features),
        _pairs(build_env),
        String(toolchain),
        String(compiler),
        _pairs(extra),
    )
end

_strings(xs) = String[string(x) for x in xs]

function _pairs(xs)
    out = Pair{String, String}[]
    for x in xs
        if x isa Pair
            push!(out, string(first(x)) => string(last(x)))
        else
            throw(ArgumentError("expected a Pair, got $(typeof(x))"))
        end
    end
    return out
end

function Base.:(==)(a::ArtifactId, b::ArtifactId)
    return artifact_encoding(a) == artifact_encoding(b)
end

Base.hash(id::ArtifactId, h::UInt) = hash(artifact_encoding(id), h)

function Base.show(io::IO, id::ArtifactId)
    print(io, "ArtifactId(", id.kind, ", ", artifact_short_id(id), ")")
end

# ----------------------------------------------------------------------------
# Compiler identity (#252)
# ----------------------------------------------------------------------------

const _ARTIFACT_COMPILER_IDENTITY = _state_view(:artifact_compiler_identity, Ref{String}(""))

"""
    artifact_compiler_identity() -> String

Identity of the toolchain that actually compiles: the `--version` strings of
`RustToolChain.rustc()` and `RustToolChain.cargo()` — the very commands
`src/build/compiler.jl` and `src/build/cargobuild.jl` invoke — together with any
`RUSTC_WRAPPER` / `RUSTC_WORKSPACE_WRAPPER` standing between Cargo and rustc,
since a wrapper changes what is produced.

This deliberately replaced `_get_rustc_version()` (deleted from `src/artifacts/cache.jl`
in #278 Phase B), which shelled out to a bare `rustc` from `PATH` and degraded
to the string `"unknown"`, so upgrading the real toolchain need not invalidate
anything (#252). Here a version that cannot be determined throws a `RustError`
instead, because an unidentifiable compiler cannot produce a trustworthy cache
key. `toolchain_fingerprint` catches that and stays total; the paths about to
compile do not.

The result is memoized for the session.
"""
function artifact_compiler_identity()::String
    cached = _ARTIFACT_COMPILER_IDENTITY[]
    isempty(cached) || return cached
    # Processes and toolchain callbacks run outside STATE. Racing first
    # callers may compute a candidate, but publish only one session identity.
    rustc_ver = _tool_version(rustc, "rustc")
    cargo_ver = _tool_version(cargo, "cargo")
    wrapper = get(ENV, "RUSTC_WRAPPER", "")
    ws_wrapper = get(ENV, "RUSTC_WORKSPACE_WRAPPER", "")
    candidate = string("rustc=", rustc_ver, "\ncargo=", cargo_ver,
                       "\nrustc_wrapper=", wrapper,
                       "\nrustc_workspace_wrapper=", ws_wrapper)
    return _state_read(_ARTIFACT_COMPILER_IDENTITY) do value
        isempty(value[]) && (value[] = candidate)
        value[]
    end
end

function _tool_version(getcmd, name::AbstractString)::String
    local out
    try
        out = strip(read(`$(getcmd()) --version`, String))
    catch e
        throw(RustError(
            "Cannot determine the version of `$(name)` via RustToolChain; " *
            "an unidentifiable compiler cannot be part of an artifact key (#252).",
            Int32(0), e))
    end
    if isempty(out)
        throw(RustError(
            "`$(name) --version` produced no output; an unidentifiable compiler " *
            "cannot be part of an artifact key (#252)."))
    end
    return String(out)
end

# ----------------------------------------------------------------------------
# Injective encoding
# ----------------------------------------------------------------------------

# Netstring: `<byte length>:<bytes>,`. Self-delimiting, so a stream of them is
# uniquely decodable and the encoding is injective. This is what makes
# `"a" * "bc"` and `"ab" * "c"` distinguishable ("1:a,2:bc," vs "2:ab,1:c,").
function _netstring!(io::IO, s::AbstractString)
    bytes = codeunits(String(s))
    print(io, length(bytes))
    write(io, UInt8(':'))
    write(io, bytes)
    write(io, UInt8(','))
    return nothing
end

# Same framing for raw bytes (file contents), which need not be valid UTF-8.
function _netstring_bytes!(io::IO, bytes::AbstractVector{UInt8})
    print(io, length(bytes))
    write(io, UInt8(':'))
    write(io, bytes)
    write(io, UInt8(','))
    return nothing
end

function _netstrings!(io::IO, xs::Vector{String})
    _netstring!(io, string(length(xs)))
    for x in xs
        _netstring!(io, x)
    end
    return nothing
end

function _netpairs!(io::IO, xs::Vector{Pair{String, String}})
    _netstring!(io, string(length(xs)))
    for (k, v) in xs
        _netstring!(io, k)
        _netstring!(io, v)
    end
    return nothing
end

"""
    artifact_encoding(id::ArtifactId) -> Vector{UInt8}

Canonical, injective byte encoding of `id`: a fixed field order, every field
netstring-framed, prefixed by `ARTIFACT_ID_SCHEMA_VERSION`. Distinct
records always encode to distinct bytes.

Exposed mainly so tests can assert injectivity directly; production code wants
`artifact_key`.
"""
function artifact_encoding(id::ArtifactId)::Vector{UInt8}
    io = IOBuffer()
    _netstring!(io, "rustcall.artifact_id/v$(ARTIFACT_ID_SCHEMA_VERSION)")
    _netstring!(io, id.kind)
    _netstring!(io, id.source)
    _netpairs!(io, id.type_params)
    _netstring!(io, id.target_triple)
    _netpairs!(io, id.codegen)
    _netstrings!(io, id.cfg)
    _netstrings!(io, id.dependencies)
    _netstrings!(io, id.features)
    _netpairs!(io, id.build_env)
    _netstring!(io, id.toolchain)
    _netstring!(io, id.compiler)
    _netpairs!(io, id.extra)
    return take!(io)
end

"""
    artifact_key(id::ArtifactId) -> String

**The** artifact-identity function: the SHA-256 of the canonical encoding of
`id`, as 64 lowercase hex characters.

Never truncated — the lookup key carries the full digest. Use
`artifact_short_id` when you need a name a human will read.

```julia
id = RustCall.ArtifactId(kind = "rustc", source = code, target_triple = triple)
key = RustCall.artifact_key(id)
```
"""
artifact_key(id::ArtifactId)::String = bytes2hex(sha256(artifact_encoding(id)))

"""
    artifact_key(; kwargs...) -> String

Convenience form: build an `ArtifactId` from the keyword arguments and
hash it.
"""
artifact_key(; kwargs...) = artifact_key(ArtifactId(; kwargs...))

"""
    artifact_short_id(id::ArtifactId, n::Int = ARTIFACT_SHORT_ID_LEN) -> String
    artifact_short_id(key::AbstractString, n::Int = ARTIFACT_SHORT_ID_LEN) -> String

The one place in the design where a key is truncated: the first `n` hex
characters of `artifact_key`, for human-readable names (library names, Rust
symbols inside their own library, log lines).

Never use the result as a cache lookup key: correctness must depend on the full
digest. Where a short id has to be a *location* — a path, or a Cargo package
whose output lands in a shared directory — it is spelled and owned by the full
key in `src/artifacts/short_name.jl` (`short_name_path`, `claim_short_name!`,
`with_short_name`, `with_owned_short_name`; #504), and
`scripts/lint_artifact_identity.sh` rejects any other use not marked as a label.
"""
artifact_short_id(id::ArtifactId, n::Int = ARTIFACT_SHORT_ID_LEN) =
    artifact_short_id(artifact_key(id), n)

function artifact_short_id(key::AbstractString, n::Int = ARTIFACT_SHORT_ID_LEN)
    n > 0 || throw(ArgumentError("short id length must be positive, got $(n)"))
    n <= length(key) || throw(ArgumentError(
        "short id length $(n) exceeds key length $(length(key))"))
    return String(first(key, n))
end

# ----------------------------------------------------------------------------
# Canonicalization helpers for the record's collection fields
# ----------------------------------------------------------------------------

"""
    artifact_dependency_strings(deps) -> Vector{String}

Canonical, sorted string form of a dependency set, suitable for the
`dependencies` field of `ArtifactId`.

Accepts anything with the `DependencySpec` shape (`name`, `version`, `features`,
`git`, `path`) as well as plain strings, so it can be used before
`dependencies.jl` types are in scope. Every component is netstring-framed, so
distinct specs can never collapse onto the same string.

# How each kind of dependency is identified

- **Registry** dependencies: name, version requirement and feature set — the
  *requested* range. The *resolved* version is not in the string on purpose:
  the strings name a dependency set, and `cargo_lockfile_id` uses exactly them
  to name the `Cargo.lock` persisted for that set, which must be the same file
  on every machine. The resolution reaches a **build's** key as the content
  digest of that lockfile (`_cargo_block_id`'s `cargo_lock`, #256).
- **Git** dependencies: name and the git URL (plus rev/branch/tag when the spec
  carries them). A floating branch is resolved to a commit in the same
  lockfile.
- **Local path** dependencies: a content digest of the crate's inputs (see
  `artifact_path_dependency_digest`), **not** the path text. Editing a
  local dependency's sources therefore changes the key, while moving the
  checkout to a different directory does not — cache hits survive a move,
  which is the point of hashing content rather than location.
"""
function artifact_dependency_strings(deps)::Vector{String}
    out = String[]
    for d in deps
        io = IOBuffer()
        if d isa AbstractString
            _netstring!(io, "raw")
            _netstring!(io, String(d))
        elseif hasproperty(d, :name)
            version = hasproperty(d, :version) ? getproperty(d, :version) : nothing
            git = hasproperty(d, :git) ? getproperty(d, :git) : nothing
            path = hasproperty(d, :path) ? getproperty(d, :path) : nothing
            feats = hasproperty(d, :features) ? collect(String.(getproperty(d, :features))) : String[]
            # Older manifests dropped version requirements for path and git
            # sources even though their keys included the requirement. Keep
            # those unchecked resolutions and builds out of this cache (#675).
            constrained = version !== nothing && (git !== nothing || path !== nothing)
            _netstring!(io, constrained ? "versioned-source" : "dep")
            _netstring!(io, string(getproperty(d, :name)))
            _netstring!(io, version === nothing ? "" : string(version))
            _netstrings!(io, sort(feats))
            _netstring!(io, git === nothing ? "" : string(git))
            # Local paths contribute their content, never their location.
            _netstring!(io, path === nothing ? "" : artifact_path_dependency_digest(string(path)))
        else
            _netstring!(io, "other")
            _netstring!(io, string(d))
        end
        push!(out, String(take!(io)))
    end
    return sort!(out)
end

"""
    cargo_lockfile_id(deps) -> ArtifactId

The identity of the **resolution** of a dependency set: what names the
`Cargo.lock` RustCall persists for a `// cargo-deps:` block (`lockfile_path`,
#256). Deliberately narrower than a build's identity — the dependency strings
of `artifact_dependency_strings` and nothing else, with the toolchain and
compiler fields empty — because the point of the persisted lockfile is to be
the same file on every machine that declares the same dependencies, whatever
`rustc` each of them runs; the *build* key then folds the lockfile's content
in (`_cargo_block_id`'s `cargo_lock`), so the resolved versions, not the
requested ranges, decide a cache hit.

A `path =` dependency contributes its content digest, as in every dependency
string, so editing a local crate re-resolves rather than replaying a lockfile
that pins the old graph.

The root package's naming scheme (`CARGO_BLOCK_PACKAGE_PREFIX`) is in the key
too: the root appears in `Cargo.lock` by name, so a lockfile written under one
scheme does not fit a project named under another. A scheme change therefore
names a new store entry rather than replaying a file `--locked` would reject —
which is what a CI cache that carries the scratch space across runs would
otherwise do (#313 review).
"""
function cargo_lockfile_id(deps)::ArtifactId
    return ArtifactId(
        kind = "cargo-lockfile",
        dependencies = artifact_dependency_strings(deps),
        toolchain = "",
        compiler = "",
        extra = Pair{String, String}["root-package-prefix" => CARGO_BLOCK_PACKAGE_PREFIX],
    )
end

"""
    crate_target_id(crate_path) -> ArtifactId

The identity of the Cargo target directory RustCall uses for a crate it runs
Cargo on **in place**: a `cdylib` crate `@rust_crate` builds directly, and the
`--print cfg` probe of such a crate (#445). It names the crate (its canonical
path) and nothing else. The directory holds no artifact RustCall looks up by
content; Cargo's own fingerprint decides what inside it is reused, so the
toolchain and compiler are left out, exactly as `cargo_lockfile_id` leaves
them out.
"""
function crate_target_id(crate_path::AbstractString)::ArtifactId
    return ArtifactId(
        kind = "crate-target",
        source = _canonical_dir(crate_path),
        toolchain = "",
        compiler = "",
    )
end

# ----------------------------------------------------------------------------
# Memoization (issue #278 §8)
#
# `artifact_path_dependency_digest` is on the hot path of every Cargo-backed
# `rust"""` evaluation, and it spawns `cargo tree`. A warm no-op re-evaluation
# must not pay for that.
#
# Exactly one thing is cached, and it is the process spawn: the resolved
# dependency *graph*. File contents are **never** cached — every call reads and
# hashes every input byte.
#
# That asymmetry is deliberate. A `(mtime, size)` stamp is a fine invalidation
# hint and a terrible identity: a coarse-timestamp filesystem, a tool that
# preserves metadata, or a same-length edit inside one timestamp tick all alias
# distinct contents, and the consequence here is not a slow rebuild but running
# machine code compiled from source that no longer exists. Measured on the
# largest real crate tree to hand (142 files, 6 MB), reading and hashing every
# byte costs ~13 ms against ~0.3 ms to stat them — nothing next to the hundreds
# of milliseconds a `cargo tree` spawn costs, which is what §8 of #278 was
# actually about.
#
# The graph cache is validated against every manifest that can *decide* the
# graph, and by content rather than by stat:
#
#   * every crate in the cached graph, not only the root's — a transitive local
#     crate that grows a path dependency changes its own manifest while the
#     root's files stay untouched, and missing that drops a crate from the key
#     permanently;
#   * the **workspace root** each of those crates belongs to — a member inherits
#     `dep = { workspace = true }` from `[workspace.dependencies]` in a manifest
#     that is not in the package list at all, and for a *virtual* workspace that
#     manifest is not a package to begin with;
#   * hashed, not stat'd. A `(mtime, size)` pair aliases a same-length
#     `Cargo.toml` edit under a preserved timestamp — exactly the failure this
#     file refuses to accept for sources, and a manifest is a few hundred bytes,
#     so there is nothing to trade.
#
# A stamp is only ever a *rebuild trigger* here: re-resolving a graph that had
# not really changed costs one process spawn.
#
# The whole computation is skipped when a block declares no `path =` dependency:
# `artifact_dependency_strings` only asks for a digest when a spec carries one.
# ----------------------------------------------------------------------------

const _ARTIFACT_DIGEST_LOCK = ReentrantLock()

# canonical crate dir => (manifest stamps of every crate in the graph,
#                          (strategy, dirs))
# The stamps are typed as `_graph_stamps` returns them rather than as `Any`: a
# concrete value type is what lets `src/macros/precompile.jl` derive the registry's
# `setindex!` directive, and this write is on the first crate scan (#449).
const _PATH_DEP_GRAPH_CACHE = _state_view(:path_dep_graph_cache,
    Dict{String, Tuple{Vector{Pair{String, Any}}, Tuple{String, Vector{String}}}}())

"""
    CARGO_TREE_INVOCATIONS

How many times `cargo tree` has been spawned this session. A test hook for the
performance requirement of #278.
"""
const CARGO_TREE_INVOCATIONS = _state_view(:cargo_tree_invocations, Ref(0))

"""
    _artifact_reset_digest_caches!()

Forget the memoized dependency graphs. Nothing else is memoized, so this only
ever forces a re-resolution.
"""
function _artifact_reset_digest_caches!()
    lock(_ARTIFACT_DIGEST_LOCK) do
        empty!(_PATH_DEP_GRAPH_CACHE)
    end
    return nothing
end

# Content digest of one manifest, or a marker when it is not there. Hashed
# rather than stat'd: see the note above on same-length edits.
_manifest_digest(path::AbstractString) =
    isfile(path) ? _file_content_digest(path) : "absent"

# What decides one crate's contribution to a resolved local-dependency graph.
_graph_stamp(dir::AbstractString) =
    (_manifest_digest(joinpath(String(dir), "Cargo.toml")),
     _manifest_digest(joinpath(String(dir), "Cargo.lock")))

"""
    _workspace_root_dir(dir) -> Union{String, Nothing}

The directory of the workspace `dir` belongs to, or `nothing` when it belongs to
none.

That manifest decides the graph without appearing in it: a member writing
`dep = { workspace = true }` takes the path from `[workspace.dependencies]`
there, and a *virtual* workspace root is not a package at all, so it can never
show up in the package list `cargo tree` reports.

Cargo resolves the root two ways, and so does this:

1. an explicit `[package] workspace = "../elsewhere"` in the crate's own
   manifest, relative to that manifest's directory. It need not be an ancestor —
   a sibling is legal — so an ancestor-only search misses it entirely;
2. otherwise, the nearest manifest at or above `dir` declaring a `[workspace]`
   table.

The explicit key is only consulted on the crate's own manifest, which is where
Cargo reads it; an ancestor's `package.workspace` describes that ancestor, not
this crate.
"""
function _workspace_root_dir(dir::AbstractString)
    start = try
        abspath(String(dir))
    catch
        String(dir)
    end

    explicit = _explicit_workspace_root(start)
    explicit === nothing || return explicit

    current = start
    while true
        manifest = joinpath(current, "Cargo.toml")
        if isfile(manifest)
            parsed = _parse_manifest_or_nothing(manifest)
            if parsed isa AbstractDict && get(parsed, "workspace", nothing) isa AbstractDict
                # The nearest `[workspace]` is Cargo's one candidate. A package
                # it lists in `exclude` is not a member and is its own root —
                # Cargo does not keep searching upwards, and gives it none of
                # the root's inputs (#307 review).
                _workspace_excludes(parsed["workspace"], current, start) && return nothing
                return current
            end
        end
        parent = dirname(current)
        (isempty(parent) || parent == current) && return nothing
        current = parent
    end
end

# Whether the `[workspace]` table at `root` excludes `dir`, with Cargo's own
# rule (`WorkspaceRootConfig::is_excluded`): an `exclude` entry naming `dir`
# itself or a directory it lies under excludes it — *unless* a `members` entry
# names `dir` or a directory it lies under, in which case the explicit listing
# wins and the package stays a member (`members = ["crates/foo/bar"]` next to
# `exclude = ["crates/foo"]`, #307 review). Only a literal `members` entry
# counts: Cargo compares the raw list, so a glob (`crates/*`) rescues nothing.
function _workspace_excludes(workspace::AbstractDict, root::AbstractString, dir::AbstractString)
    target = abspath(String(dir))
    _workspace_lists(get(workspace, "exclude", nothing), root, target) || return false
    return !_workspace_lists(get(workspace, "members", nothing), root, target)
end

# Whether one of `entries` (paths relative to `root`) is `target` or a
# directory `target` lies under. Entries that are not strings, or that do not
# resolve, are skipped.
function _workspace_lists(entries, root::AbstractString, target::AbstractString)
    entries isa AbstractVector || return false
    for entry in entries
        entry isa AbstractString || continue
        path = try
            abspath(joinpath(String(root), String(entry)))
        catch
            continue
        end
        (target == path || startswith(target, joinpath(path, ""))) && return true
    end
    return false
end

# `[package] workspace = "../ws"` in this crate's own manifest, resolved against
# the manifest's directory. Cargo allows any path, ancestor or not.
function _explicit_workspace_root(dir::AbstractString)
    manifest = joinpath(String(dir), "Cargo.toml")
    isfile(manifest) || return nothing
    parsed = _parse_manifest_or_nothing(manifest)
    parsed isa AbstractDict || return nothing
    package = get(parsed, "package", nothing)
    package isa AbstractDict || return nothing
    declared = get(package, "workspace", nothing)
    declared isa AbstractString || return nothing
    root = try
        abspath(joinpath(String(dir), String(declared)))
    catch
        return nothing
    end
    return isdir(root) ? root : nothing
end

function _parse_manifest_or_nothing(manifest::AbstractString)
    return try
        TOML.parsefile(String(manifest))
    catch
        nothing
    end
end

# The manifest stamps of every crate in a resolved graph *and* of the workspace
# root each one belongs to, canonical-keyed and sorted so the comparison ignores
# the order Cargo reported them in. See the note at the top of this section for
# why both halves are needed.
function _graph_stamps(dirs)
    out = Pair{String, Any}[]
    seen = Set{String}()
    for d in dirs
        for candidate in (String(d), _workspace_root_dir(d))
            candidate === nothing && continue
            canonical = _canonical_dir(candidate)
            canonical in seen && continue
            push!(seen, canonical)
            push!(out, canonical => _graph_stamp(candidate))
        end
    end
    sort!(out; by = first)
    return out
end

# SHA-256 of one file's contents: streamed, so hashing a large crate builds no
# large intermediate buffer, and never memoized (see the section note above on
# why a `(mtime, size)` stamp must not stand in for content). An unreadable file
# gets a marker digest rather than an exception, so a crate whose permissions
# changed still produces a different key.
#
# Byte for byte, on purpose: the persisted-lockfile store (#256) compares this
# digest of a replayed `Cargo.lock` with the one taken when the block's
# identity was computed, and that equality means "exactly the same file". The
# release-insensitive view an *artifact identity* wants is
# `_identity_file_digest`, which the identity paths call instead.
function _file_content_digest(path::AbstractString)::String
    return try
        bytes2hex(open(sha256, String(path)))
    catch
        "unreadable"
    end
end

"""
    RUSTCALL_RELEASE_CRATES

The crates this package builds from its own `deps/` — the **only** packages
whose `[package] version` is left out of an artifact identity
(`_identity_file_bytes`). Their version moves on its own — a crates.io release
for the published three, the package's for the internal ones — while their
behaviour is their sources, which the identity hashes separately; a
version-only bump must move nothing (#372, #409). A user's crate, or any other
path dependency, keeps its version in the key: a crate can read
`env!("CARGO_PKG_VERSION")` in its source or build script, so a bump of its
version alone can change what it compiles to.

A name is not provenance. The exception applies to a manifest only when it
*is* this package's `deps/<name>/Cargo.toml`, and to a lockfile entry only when
the lockfile's own crate takes that dependency by path from this package's
`deps/` — `_rustcall_release_crate_dir`, `_rustcall_release_names_in`. A fork
or an unrelated crate that happens to be called `rustcall_julia_core` keeps its
version like any other.
"""
# The same tuple `src/artifacts/extractor_identity.jl` defines (included first,
# and alone by `deps/build.jl`), so the two lists cannot drift apart (#649).
const RUSTCALL_RELEASE_CRATES = EXTRACTOR_RELEASE_CRATES

# This package's own directory for one of `RUSTCALL_RELEASE_CRATES`, canonical.
_rustcall_release_crate_dir(name::AbstractString) =
    _canonical_dir(joinpath(dirname(dirname(@__DIR__)), "deps", String(name)))

# Whether the crate at `dir` is one of this package's release crates: its name
# is on the list *and* it lives where that crate lives. A copy of the tree is
# still the tree (`realpath` on both sides); a fork elsewhere is not.
function _is_rustcall_release_crate(dir::AbstractString, name)
    name isa AbstractString && name in RUSTCALL_RELEASE_CRATES || return false
    return _canonical_dir(dir) == _rustcall_release_crate_dir(name)
end

# The release crates that the crate at `dir` takes as **path** dependencies
# from this package's `deps/` — and the release crates *those* take by path in
# turn: a `#[julia]` crate names only `rustcall_julia_macros`, and its lockfile
# records `rustcall_julia_macros_impl` and `rustcall_julia_core` behind it, all
# three bumped by a patch release. Read from the manifests, not the lockfile:
# these are the only lockfile entries whose `version` may be left out. A
# dependency inherited from a workspace (`workspace = true`) carries no path
# here and is left alone — the key then moves on a patch release for that
# layout, which is the safe side.
function _rustcall_release_names_in(dir::AbstractString)
    names = Set{String}()
    pending = [String(dir)]
    seen = Set{String}()
    while !isempty(pending)
        here = pop!(pending)
        canonical = _canonical_dir(here)
        canonical in seen && continue
        push!(seen, canonical)
        doc = try
            TOML.parsefile(joinpath(here, "Cargo.toml"))
        catch
            continue
        end
        # The three dependency tables at the top level and under every
        # `[target.'cfg(...)']`: a path dependency declared for one platform
        # is a path dependency. And `[workspace.dependencies]` of a workspace
        # root: a member that takes a release crate as `{ workspace = true }`
        # has its path here, and the lockfile is the root's (#372 review).
        scopes = Any[doc]
        targets = get(doc, "target", nothing)
        targets isa AbstractDict && append!(scopes, (t for t in values(targets) if t isa AbstractDict))
        workspace = get(doc, "workspace", nothing)
        workspace isa AbstractDict && push!(scopes, workspace)
        for scope in scopes, table in ("dependencies", "dev-dependencies", "build-dependencies")
            deps = get(scope, table, nothing)
            deps isa AbstractDict || continue
            for (dep, spec) in deps
                spec isa AbstractDict || continue
                path = get(spec, "path", nothing)
                path isa AbstractString || continue
                # `package = "..."` renames a dependency; the lockfile carries
                # the package name, so that is the one to match.
                package = get(spec, "package", dep)
                target = joinpath(here, path)
                _is_rustcall_release_crate(target, package) || continue
                # `::String` before the membership test, for the reason given
                # in `_pathed_release_versions` (#449).
                package_name = String(package)::String
                package_name in names && continue
                push!(names, package_name)
                push!(pending, target)
            end
        end
    end
    return names
end

# SHA-256 of one file as it enters an **artifact identity** (#372): a
# `Cargo.toml` of one of `RUSTCALL_RELEASE_CRATES` without its `[package]
# version` line, a `Cargo.lock` without the `version` line of any of those
# crates resolved as a path dependency (no `source`), and every other byte of
# either — and every other file, and every other package's version — exactly
# as it is. Those keys are what a *bump* rewrites: `rustcall_extract` is
# versioned as the RustCall release and moves with every patch, and the three
# published crates share a semver of their own (#451) that moves together —
# with the exact `version = "=x.y.z"` requirement each puts on the one below
# it, which leaves the identity too — and every lockfile that resolves a path
# dependency on them records those numbers. Without this, `@rust_crate` and
# PyO3 wrapper keys moved on every patch release, against the promise the
# schema identifier makes (`MANIFEST_SCHEMA_VERSION`). Everything else in
# either file still counts.
function _identity_file_digest(path::AbstractString; release_names = nothing)::String
    return try
        bytes2hex(sha256(_identity_file_bytes(String(path); release_names)))
    catch
        "unreadable"
    end
end

"""
    _release_names_for_dependencies(deps) -> Set{String}

The release crates a `// cargo-deps:` block resolves by path — each `path =`
dependency that is one of this package's release crates (provenance-checked),
and the release crates those take by path in turn — which is what a lockfile
persisted for that set records without a manifest beside it to read
(`_identity_file_bytes`, `_refresh_stored_lockfile!`).
"""
function _release_names_for_dependencies(deps)
    names = Set{String}()
    for dep in deps
        path = hasproperty(dep, :path) ? getproperty(dep, :path) : nothing
        path isa AbstractString || continue
        name = String(getproperty(dep, :name))
        _is_rustcall_release_crate(path, name) || continue
        push!(names, name)
        union!(names, _rustcall_release_names_in(path))
    end
    return names
end

"""
    _identity_file_bytes(path) -> Vector{UInt8}

The bytes of `path` as they enter an artifact identity: `Cargo.toml` and
`Cargo.lock` with the release-coupled `version` lines described at
`_identity_file_digest` removed and nothing else touched, every other file as
it is. For a lockfile, the release crates whose lines go are read from the
manifest beside it, or given as `release_names` when there is none (a file in
the lockfile store). A manifest or lockfile that does not parse is hashed as it is; the
build that follows fails on it anyway.
"""
function _identity_file_bytes(path::String; release_names = nothing)::Vector{UInt8}
    name = basename(path)
    # A caller that names the release crates is hashing a lockfile, whatever
    # the file is called: the store keeps them as `<key>.lock`.
    is_lockfile = name == "Cargo.lock" || release_names !== nothing
    name == "Cargo.toml" || is_lockfile || return read(path)
    raw = read(path)
    doc = try
        TOML.parse(String(copy(raw)))
    catch
        return raw
    end
    # What to remove is decided on the parsed document — the name, its
    # provenance, the resolved path dependencies — and removed from the raw
    # text one `version = ...` line at a time, every other byte kept: a crate
    # can read its own manifest or lockfile (`include_str!`, a `build.rs`), so
    # a comment, an ordering, a blank line is part of what it compiles to and
    # must stay in the key (#372 review).
    if name == "Cargo.toml" && !is_lockfile
        package = get(doc, "package", nothing)
        package isa AbstractDict && haskey(package, "version") &&
            _is_rustcall_release_crate(dirname(path), get(package, "name", nothing)) || return raw
        # The requirement a release crate puts on a sibling it takes by path —
        # `rustcall_julia_core = { path = "...", version = "0.1.0" }` — is bumped
        # together with the crates' own versions (#451), so it leaves the
        # identity with the `[package] version`; only for a dependency resolved
        # by path into this package's `deps/`, never for a registry pin.
        pinned = _release_path_dependency_keys(doc, dirname(path))
        return _without_version_lines(raw,
            (header, body) -> header == "[package]" || _release_dependency_table(header, pinned);
            rewrite = line -> _without_inline_version(line, pinned))
    end
    packages = get(doc, "package", nothing)
    packages isa AbstractVector || return raw
    # The entries whose version may go: the release crates this crate resolves
    # by path into this package's `deps/` — never a same-named stranger, never
    # a registry package (one with a `source`).
    # A lockfile in the store has no manifest beside it; its caller says
    # which release crates the set resolves by path (`release_names`).
    strip_names = release_names === nothing ? _rustcall_release_names_in(dirname(path)) :
                  Set{String}(release_names)
    isempty(strip_names) && return raw
    # A graph holding two packages of one name — this package's crate and a
    # fork — has Cargo qualify its references, `"rustcall_julia_core 0.4.0"` in a
    # `dependencies = [...]` list; the one naming this package's crate enters
    # as the bare name, so it reads the same before and after a bump. Which
    # version that is comes from *this lockfile* — the source-less entry of
    # the name, whose version line is the one being left out — not from the
    # manifest installed now: a lockfile written under the previous release
    # must hash as it did then (#372 review). A path package is unique by
    # (name, version), so the qualified form names exactly one of the two;
    # a name with two source-less entries is left alone.
    versions = _pathed_release_versions(doc, strip_names)
    return _without_version_lines(raw, (header, body) ->
            header == "[[package]]" && _toml_line_value(body, "name") in strip_names &&
            _toml_line_value(body, "source") === nothing;
        rewrite = line -> _unqualified_reference(line, versions))
end

# The dependency keys of `doc` (the parsed manifest at `dir`) that name one of
# this package's release crates by path and pin its `version`: the keys whose
# requirement is bumped with the crates (#451). Every dependency table is
# read, including the per-target ones; `package = "..."` renames are honoured
# — the provenance test is on the crate the path reaches, the key is what the
# manifest line starts with.
function _release_path_dependency_keys(doc, dir::AbstractString)::Set{String}
    keys_ = Set{String}()
    scopes = Any[doc]
    targets = get(doc, "target", nothing)
    targets isa AbstractDict && append!(scopes, (t for t in values(targets) if t isa AbstractDict))
    for scope in scopes, table in ("dependencies", "dev-dependencies", "build-dependencies")
        deps = get(scope, table, nothing)
        deps isa AbstractDict || continue
        for (dep, spec) in deps
            spec isa AbstractDict || continue
            path = get(spec, "path", nothing)
            path isa AbstractString || continue
            haskey(spec, "version") || continue
            _is_rustcall_release_crate(joinpath(dir, path), get(spec, "package", dep)) || continue
            push!(keys_, String(dep)::String)
        end
    end
    return keys_
end

# Whether a TOML table header names one of `pinned` as a dependency table of
# its own — `[dependencies.x]`, `[dev-dependencies.x]`, `[target.T.build-dependencies.x]`
# — so that the `version = ...` line inside it goes the way an inline
# `version` does.
function _release_dependency_table(header::AbstractString, pinned::Set{String})
    isempty(pinned) && return false
    inner = strip(strip(header), ['[', ']'])
    parts = split(inner, '.')
    length(parts) >= 2 || return false
    last_ = strip(String(parts[end]), '"')
    table = String(parts[end - 1])
    return last_ in pinned && table in ("dependencies", "dev-dependencies", "build-dependencies")
end

# A dependency line `key = { path = "...", version = "...", ... }` for a key in
# `pinned`, with the `version` element and one separating comma removed and
# every other byte kept; any other line unchanged.
function _without_inline_version(line::AbstractString, pinned::Set{String})
    isempty(pinned) && return line
    any(key -> _is_toml_key_line(line, key), pinned) || return line
    open_ = findfirst('{', line)
    close_ = findlast('}', line)
    (open_ === nothing || close_ === nothing || open_ > close_) && return line
    inner = line[nextind(line, open_):prevind(line, close_)]
    parts = split(inner, ',')
    kept = String[p for p in parts if !_is_toml_key_line(p, "version")]
    length(kept) == length(parts) && return line
    # The last element's trailing whitespace sits before the `}`; when that
    # element is the one removed, hand its tail to the new last element so
    # `{ a = 1, version = "2" }` becomes `{ a = 1 }`, not `{ a = 1}`.
    if !isempty(kept) && _is_toml_key_line(parts[end], "version")
        tail_start = findlast(!isspace, parts[end])
        trailing = tail_start === nothing ? String(parts[end]) :
                   String(parts[end][nextind(parts[end], tail_start):end])
        kept[end] = rstrip(kept[end]) * trailing
    end
    return line[1:open_] * join(kept, ',') * line[close_:end]
end

# `name => version` of the one source-less `[[package]]` entry per release
# crate in a parsed lockfile; a name with two such entries is omitted.
function _pathed_release_versions(doc, strip_names)
    seen = Dict{String, Vector{String}}()
    for entry in get(doc, "package", Any[])
        entry isa AbstractDict || continue
        name = get(entry, "name", nothing)
        # Typed before the membership test: `in(::Any, ::Set{String})` is
        # compiled through `isequal(::Any, ::String)`, an invalidation root for
        # the whole hash path (#449).
        name isa AbstractString || continue
        name = String(name)::String
        name in strip_names && !haskey(entry, "source") || continue
        version = get(entry, "version", nothing)
        version isa AbstractString && push!(get!(seen, String(name), String[]), String(version))
    end
    return Dict{String, String}(n => only(v) for (n, v) in seen if length(v) == 1)
end

# The `[package] version` of one of this package's release crates, or
# `nothing` when its manifest cannot be read.
function _rustcall_release_crate_version(name::AbstractString)
    doc = try
        TOML.parsefile(joinpath(_rustcall_release_crate_dir(name), "Cargo.toml"))
    catch
        return nothing
    end
    package = get(doc, "package", nothing)
    version = package isa AbstractDict ? get(package, "version", nothing) : nothing
    return version isa AbstractString ? String(version) : nothing
end

# A lockfile reference line `"name version",` for a `name => version` in
# `versions` becomes `"name",`; any other line is returned as it is. Only the
# two-word form: a three-word `"name version (source)"` is a registry or git
# package, whose version pins its content.
function _unqualified_reference(line::AbstractString, versions::AbstractDict)
    stripped = strip(line)
    startswith(stripped, "\"") || return line
    quoted = strip(rstrip(stripped, ','), '"')
    parts = split(quoted, ' ')
    length(parts) == 2 && get(versions, parts[1], nothing) == parts[2] || return line
    return replace(line, "\"$(quoted)\"" => "\"$(parts[1])\""; count = 1)
end

# Whether `line` is `key = ...` (not `key.sub = ...`, not a key that merely
# begins with `key`).
function _is_toml_key_line(line::AbstractString, key::AbstractString)
    stripped = lstrip(line)
    startswith(stripped, key) || return false
    rest = lstrip(SubString(stripped, ncodeunits(key) + 1))
    return startswith(rest, "=")
end

# The unquoted value of the first `key = "..."` line in `body`, or `nothing`.
function _toml_line_value(body, key::AbstractString)
    for line in body
        _is_toml_key_line(line, key) || continue
        value = strip(split(line, '='; limit = 2)[2])
        return String(strip(value, '"'))
    end
    return nothing
end

# `raw` with the `version = ...` line removed from every table whose header
# line (stripped) and body lines `select` picks, and byte for byte otherwise.
# Line oriented on purpose: Cargo writes a lockfile one key per line, and a
# release crate's manifest is this package's own; a document reprinted from
# its parse would lose exactly the bytes a crate reading the file can see.
# `rewrite` is applied to every kept line; the file is returned as it is when
# nothing was dropped and nothing was rewritten.
function _without_version_lines(raw::Vector{UInt8}, select::Function;
                                rewrite::Function = identity)::Vector{UInt8}
    text = String(copy(raw))
    lines = split(text, '\n'; keepempty = true)
    headers = [i for (i, line) in enumerate(lines) if startswith(lstrip(line), "[")]
    drop = falses(length(lines))
    for (k, start) in enumerate(headers)
        stop = k < length(headers) ? headers[k + 1] - 1 : length(lines)
        body = view(lines, start + 1:stop)
        select(strip(lines[start]), body) || continue
        for j in start + 1:stop
            _is_toml_key_line(lines[j], "version") && (drop[j] = true)
        end
    end
    kept = [rewrite(line) for line in lines[.!drop]]
    any(drop) || kept != lines || return raw
    return Vector{UInt8}(join(kept, '\n'))
end

"""
    _hashed_relative_path(rel::AbstractString) -> String

A crate-relative path in the form that goes into a digest: forward slashes
always, case-folded on Windows. Used only for hashed bytes;
`crate_input_files` still reports the real relative names.
"""
function _hashed_relative_path(rel::AbstractString)::String
    normalized = replace(String(rel), '\\' => '/')
    return Sys.iswindows() ? lowercase(normalized) : normalized
end

"""
    artifact_path_dependency_digest(path::AbstractString) -> String

Deterministic SHA-256 digest of the *inputs* of a local path dependency: the
contents of the crate directory, plus the contents of every other local crate
reachable from it through Cargo's resolved dependency graph.

Only content is hashed — never the absolute location — so an identical crate in
a differently named directory yields the same digest and a checkout move does
not invalidate the cache. Crates are folded in as a sorted set of per-crate
digests for the same reason: the order Cargo happens to report them in, and the
directory names they happen to live under, must not reach the key.

The file set of each crate comes from `crate_input_files` (a directory walk),
and the set of local crates from `local_path_dependency_dirs` (Cargo's resolved
graph). Both name the strategy they used, and both strategy names are hashed, so
results obtained different ways can never collide.

!!! warning "The remaining gap is unfixable here by construction"
    Only inputs that live *inside* a package directory are captured. A
    `#[path = "../../elsewhere/mod.rs"]` module, an `include_str!("../data")` or
    an `include_bytes!` of a file above the package root is compiled into the
    binary and will **not** change this digest. The only complete answer is
    Cargo's own fingerprint, which this cannot reimplement. This digest is
    therefore a *rebuild* trigger and never a proof of freshness: a change means
    stale, but no change does not by itself license reuse.

A path that does not exist is recorded as such rather than silently ignored, and
the function never throws.
"""
function artifact_path_dependency_digest(path::AbstractString;
                                         env::Union{Nothing, AbstractDict} = nothing)::String
    io = IOBuffer()
    root = try
        abspath(String(path))
    catch
        String(path)
    end

    if !isdir(root)
        _netstring!(io, "missing-crate")
        _netstring!(io, String(path))
        return bytes2hex(sha256(take!(io)))
    end

    graph_strategy, dirs = local_path_dependency_dirs(root; env = env)
    _netstring!(io, "graph-strategy")
    _netstring!(io, graph_strategy)

    root_canonical = _canonical_dir(root)
    _netstring!(io, "root")
    _netstring!(io, crate_content_digest(root))

    # Every other local crate contributes its content digest. Sorting the
    # digests keeps the result independent of both report order and location.
    others = String[]
    for d in dirs
        _canonical_dir(d) == root_canonical && continue
        push!(others, crate_content_digest(d))
    end
    unique!(others)
    sort!(others)
    _netstring!(io, "local-deps")
    _netstrings!(io, others)

    return bytes2hex(sha256(take!(io)))
end

# Two methods rather than one `AbstractString` method with a `::String` return:
# the abstract instance converted its result through `convert(String, ::Any)`,
# and everything above it in the hash path was invalidated when a later package
# added such a method (#449).
_canonical_dir(dir::AbstractString) = _canonical_dir(String(dir)::String)
function _canonical_dir(dir::String)::String
    try
        return realpath(dir)
    catch
        return dir
    end
end

function _scan_input_relative(path::AbstractString, root::AbstractString)
    isempty(root) && return nothing
    relative = try
        relpath(abspath(path), abspath(root))
    catch
        return nothing
    end
    parts = splitpath(normpath(relative))
    (!isempty(parts) && first(parts) == "..") && return nothing
    replace(relative, '\\' => '/')
end

function artifact_scan_inputs(files::Vector{String}; crate_root::AbstractString = "",
                              generated_root::AbstractString = "",
                              external_roots::Vector{Pair{String, String}} = Pair{String, String}[])
    # The one-argument form predates generated PyO3 wrappers and retains its
    # path-sensitive labels for callers that have no stable root to name roles
    # against. Wrapper identities always pass both roots below.
    if isempty(crate_root) && isempty(generated_root) && isempty(external_roots)
        return Pair{String, String}["rustcall-scan-input:" * path => _file_content_digest(path)
                                    for path in sort!(unique(abspath.(files)))]
    end
    inputs = Pair{String, String}[]
    external_index = 0
    for path in unique(abspath.(files))
        # OUT_DIR normally lives under `<crate>/target`; test the more specific
        # generated root first or Cargo's checkout-specific build hash leaks
        # into a nominally crate-relative role.
        relative = _scan_input_relative(path, generated_root)
        role = if relative !== nothing
            "generated:" * relative
        else
            relative = _scan_input_relative(path, crate_root)
            if relative !== nothing
                "crate:" * relative
            else
                external_index += 1
                external_role = nothing
                for (name, root) in external_roots
                    isabspath(root) || continue
                    if normpath(abspath(root)) == normpath(path)
                        external_role = "env:" * name
                        break
                    end
                    candidate = _scan_input_relative(path, root)
                    if candidate !== nothing
                        external_role = "env:" * name * ":" * candidate
                        break
                    end
                end
                external_role === nothing ?
                    "external:" * string(external_index) * ":" * basename(path) : external_role
            end
        end
        push!(inputs, "rustcall-scan-input:" * role => _file_content_digest(path))
    end
    unique!(inputs)
    sort!(inputs; by = pair -> (first(pair), last(pair)))
end

"""
    crate_content_digest(dir::AbstractString) -> String

SHA-256 over one crate directory: the sorted relative path and a content digest
of every file `crate_input_files` reports, netstring-framed. Location
independent; see `artifact_path_dependency_digest`.

Per-file *digests* rather than raw bytes, netstring-framed exactly as the
contents were, so the encoding stays injective and the intermediate buffer stays
small. Every byte is read on every call; file contents are never memoized.
"""
function crate_content_digest(dir::AbstractString)::String
    io = IOBuffer()
    dir = String(dir)
    if !isdir(dir)
        _netstring!(io, "missing-crate")
        return bytes2hex(sha256(take!(io)))
    end
    strategy, files = crate_input_files(dir)
    _netstring!(io, "file-strategy")
    _netstring!(io, strategy)
    _netstring!(io, string(length(files)))
    for rel in files
        # Normalized only *inside the digest*: `crate_input_files` keeps
        # returning the real relative names, which is what callers read.
        _netstring!(io, _hashed_relative_path(rel))
        f = joinpath(dir, rel)
        if isfile(f)
            _netstring!(io, "content")
            _netstring!(io, _identity_file_digest(f))
        else
            _netstring!(io, "not-on-disk")
        end
    end
    return bytes2hex(sha256(take!(io)))
end

"""
    external_lib_tree_digest(crate_dir, lib_root) -> Union{String, Nothing}

The digest of a library root that lives **outside** its package directory —
`[lib] path = "../shared/lib.rs"`, a layout Cargo allows and the crate scan
follows (`crate_lib_root`) — and of everything beside it: every file under the
root's directory that `crate_input_files` reports (the same walk and the same
exclusions as the package directory), by sorted relative path and content
digest, netstring-framed like `crate_content_digest`. `nothing` when `lib_root`
is `nothing` or lies inside `crate_dir`, where `crate_content_digest` already
covers it.

`crate_content_digest` hashes the package directory, so an edit to such an
external root — or to a `mod foo;` file next to it — left the artifact key
unchanged and the cache answered with the previous wrapper while the fresh
manifest described the new source (#307 review). Every file counts, not only
`.rs`: an `include_str!` / `include_bytes!` of a data file beside the root
compiles different bytes when that file changes, exactly as inside the package
directory.
"""
function external_lib_tree_digest(crate_dir::AbstractString, lib_root)
    lib_root === nothing && return nothing
    root = normpath(abspath(String(lib_root)))
    inside = normpath(abspath(String(crate_dir)))
    (root == inside || startswith(root, joinpath(inside, ""))) && return nothing
    tree = dirname(root)
    strategy, files = crate_input_files(tree)
    io = IOBuffer()
    _netstring!(io, "external-lib-root")
    _netstring!(io, _hashed_relative_path(relpath(root, tree)))
    _netstring!(io, "file-strategy")
    _netstring!(io, strategy)
    _netstring!(io, string(length(files)))
    for rel in files
        _netstring!(io, _hashed_relative_path(rel))
        f = joinpath(tree, rel)
        if isfile(f)
            _netstring!(io, "content")
            _netstring!(io, _file_content_digest(f))
        else
            _netstring!(io, "not-on-disk")
        end
    end
    return bytes2hex(sha256(take!(io)))
end

"""
    CRATE_INPUT_VCS_DIRS_ANY_LEVEL

Version-control metadata directories, never a crate input at any depth.
"""
const CRATE_INPUT_VCS_DIRS_ANY_LEVEL = (
    ".bzr", ".git", ".hg", ".jj", ".pijul", ".svn",
)

"""
    CRATE_INPUT_VCS_DIRS

Directories not treated as crate inputs: version-control metadata, plus
Cargo's build output. `target` is excluded **only at the package root** —
`src/target/mod.rs` is ordinary source, not build output — while the VCS
directories are excluded at any depth. Everything else under a package
directory is an input.
"""
const CRATE_INPUT_VCS_DIRS = (CRATE_INPUT_VCS_DIRS_ANY_LEVEL..., "target")

"""
    crate_input_files(dir::AbstractString) -> (strategy::String, files::Vector{String})

Every regular file under the package directory, as relative `/`-separated
paths, sorted, excluding `CRATE_INPUT_VCS_DIRS`.

The walk is deliberately the only strategy. `cargo package --list` was tried
here first and is *weaker*: it enumerates the **distributable** package, not
what a local build reads, so a `#[path = "../ignored/mod.rs"]` module, an
`include_str!` of a gitignored file, or anything removed by an `exclude` key is
compiled but never listed — and a successful listing would suppress a walk that
would have caught them. A walk of the package directory is a superset of the
package list for everything inside that directory, and costs no process spawn.
`Cargo.lock` is therefore included whenever it exists, like any other file.

The strategy name is returned so callers can fold it into a digest.
"""
function crate_input_files(dir::AbstractString)
    dir = String(dir)
    files = String[]
    for (root, dirs, names) in walkdir(dir)
        # `target/` is Cargo's build output only at the package root: a module
        # directory named `src/target/` is ordinary source and must be hashed.
        # VCS metadata, by contrast, is never an input at any depth.
        at_root = _canonical_dir(root) == _canonical_dir(dir)
        filter!(dirs) do d
            d in CRATE_INPUT_VCS_DIRS_ANY_LEVEL && return false
            at_root && d == "target" && return false
            return true
        end
        for n in names
            push!(files, relpath(joinpath(root, n), dir))
        end
    end
    files = String[replace(f, '\\' => '/') for f in files]
    unique!(files)
    sort!(files)
    return "walk", files
end

"""
    crate_input_dirs(dir::AbstractString) -> Vector{String}

Every directory `crate_input_files` walks, `dir` itself included, as
paths relative to `dir` (`"."` for the root). Same walk, same exclusions —
Cargo's `target/` at the package root, VCS metadata at any depth — so the two
cannot drift.

Separate from the file list because a *directory* is what tells a consumer that
a file appeared. `crate_content_digest` hashes the list of files, so creating
the first file in a directory that was empty changes the artifact; the parent's
own entry list does not move (the directory was already there), and neither
does any file. A caller that tracks directories therefore has to know about the
empty ones too (#339 review).
"""
function crate_input_dirs(dir::AbstractString)
    dir = String(dir)
    dirs = String[]
    for (root, subdirs, _) in walkdir(dir)
        at_root = _canonical_dir(root) == _canonical_dir(dir)
        filter!(subdirs) do d
            d in CRATE_INPUT_VCS_DIRS_ANY_LEVEL && return false
            at_root && d == "target" && return false
            return true
        end
        push!(dirs, replace(relpath(root, dir), '\\' => '/'))
    end
    unique!(dirs)
    sort!(dirs)
    return dirs
end

"""
    local_path_dependency_dirs(root::AbstractString) -> (strategy::String, dirs::Vector{String})

Directories of every local (path) crate reachable from the crate at `root`,
including `root` itself.

Cargo's **resolved graph** is the source of truth, so the answer covers path
dependencies declared anywhere — `[dependencies]`, `[dev-dependencies]`,
`[build-dependencies]`, target-specific `[target.'cfg(unix)'.dependencies]`, and
workspace-inherited `{ workspace = true }` entries — at any depth:

1. `cargo tree --offline --target all --edges normal,build,dev --prefix none
   --format {p}` names every package in the resolved graph and prints the
   directory of the local ones in parentheses. (`cargo metadata` reports the
   same graph, but only as JSON, and RustCall.jl has no JSON dependency; the
   tree output is line-oriented and needs no parser. Registry packages print
   without a directory and git ones print a URL, so both are filtered out by the
   `isdir` test.)
2. If that fails — no network and nothing resolvable offline, a bare workspace
   manifest, cargo unavailable — fall back to reading the manifests directly,
   traversing every dependency table including target-specific ones and
   resolving `workspace = true` against the nearest `[workspace.dependencies]`.

The strategy name is returned and hashed by callers, so a set found one way can
never collide with one found the other.
"""
function local_path_dependency_dirs(root::AbstractString;
                                    env::Union{Nothing, AbstractDict} = nothing)
    root = String(root)
    # Memoized so a warm re-evaluation spawns no `cargo tree` (#278 §8), and
    # validated against the manifests of *every* crate in the cached graph, not
    # only the root's — see `_graph_stamps`.
    canonical = _canonical_dir(root)
    hit = lock(_ARTIFACT_DIGEST_LOCK) do
        entry = get(_PATH_DEP_GRAPH_CACHE, canonical, nothing)
        entry === nothing && return nothing
        stamps, result = entry
        stamps == _graph_stamps(result[2]) ? result : nothing
    end
    hit === nothing || return hit
    # `cargo tree` under the caller's environment when it has one: a crate
    # build passes its snapshot's, so the strategy the key records is decided
    # by the environment the build runs under (#481).
    result = _local_path_dependency_dirs_uncached(root; env = env)
    # Stamped *after* resolution on purpose: resolving may itself write
    # `Cargo.lock` (that is what `cargo tree` without `--locked` does, exactly
    # as the build that follows would), and stamping before would invalidate the
    # entry we just filled on every single call.
    lock(_ARTIFACT_DIGEST_LOCK) do
        _PATH_DEP_GRAPH_CACHE[canonical] = (_graph_stamps(result[2]), result)
    end
    return result
end

function _local_path_dependency_dirs_uncached(root::String;
                                              env::Union{Nothing, AbstractDict} = nothing)
    manifest = joinpath(root, "Cargo.toml")
    dirs = String[root]

    if isfile(manifest)
        # `--locked` first: that variant never writes to the crate directory.
        # Only if the crate has no usable lockfile do we let Cargo resolve (and
        # therefore write `Cargo.lock`, exactly as any cargo command — including
        # the build that follows — would).
        listed = _cargo_tree(manifest, true; env = env)
        isempty(listed) && (listed = _cargo_tree(manifest, false; env = env))
        found = String[]
        for line in split(listed, '\n')
            d = _crate_dir_from_tree_line(line)
            d === nothing || push!(found, d)
        end
        if !isempty(found)
            append!(dirs, found)
            # `cargo tree` resolves the *default* build's graph, and this
            # function is called with no feature set: an optional `path`
            # dependency that only `features = [...]` activates is not in
            # `found`. Every local crate any manifest in the graph declares is
            # added, transitively, optional or not — a crate the build *can*
            # pull in is an input of the artifact, and an edit to it must
            # change the key whether the current feature set pulls it in or
            # not. Over-approximating costs a rebuild; under-approximating
            # handed a stale library back under an unchanged key (#339 review).
            seen = Set{String}()
            for dir in copy(dirs)
                _collect_manifest_path_deps!(dirs, dir, seen)
            end
            unique!(dirs)
            return "cargo-tree", dirs
        end
    end

    _collect_manifest_path_deps!(dirs, root, Set{String}())
    unique!(dirs)
    return "manifest-toml", dirs
end

function _cargo_tree(manifest::AbstractString, locked::Bool;
                     env::Union{Nothing, AbstractDict} = nothing)::String
    fmt = "{p}"   # a Cmd literal cannot carry braces unquoted
    args = String["tree", "--offline", "--target", "all",
                  "--edges", "normal,build,dev", "--prefix", "none",
                  "--format", fmt, "--manifest-path", String(manifest)]
    locked && push!(args, "--locked")
    CARGO_TREE_INVOCATIONS[] += 1
    return try
        cmd = env === nothing ? `$(cargo()) $(args)` : cargo_command(`$(args)`, env)
        read(pipeline(cmd; stderr = devnull), String)
    catch
        ""
    end
end

# `cargo tree --prefix none --format {p}` prints e.g.
#   parent v0.1.0 (/abs/path/parent)
#   serde v1.0.100
#   thing v0.1.0 (https://github.com/x/y#abcdef)
# Only an existing directory in the trailing parentheses is a local crate.
function _crate_dir_from_tree_line(line::AbstractString)
    s = strip(line)
    (endswith(s, ")") && occursin('(', s)) || return nothing
    open_idx = findlast('(', s)
    open_idx === nothing && return nothing
    inner = String(s[nextind(s, open_idx):prevind(s, lastindex(s))])
    isempty(inner) && return nothing
    return isdir(inner) ? inner : nothing
end

function _collect_manifest_path_deps!(dirs::Vector{String}, dir::AbstractString, seen::Set{String})
    canonical = _canonical_dir(dir)
    canonical in seen && return nothing
    push!(seen, canonical)
    manifest = joinpath(String(dir), "Cargo.toml")
    for child in _declared_path_dependencies(manifest)
        child_dir = joinpath(String(dir), child)
        isdir(child_dir) || continue
        push!(dirs, child_dir)
        _collect_manifest_path_deps!(dirs, child_dir, seen)
    end
    return nothing
end

"""
    _declared_path_dependencies(manifest::AbstractString) -> Vector{String}

Fallback manifest traversal: the `path = "..."` values of every dependency
table in `manifest`, including target-specific tables
(`[target.<key>.dependencies]` and its `dev-`/`build-` variants) and
`{ workspace = true }` entries resolved against the nearest
`[workspace.dependencies]`, searched in this manifest and then upwards.

Returned paths are what the caller should join to the manifest's own directory.
An inherited path is relative to the *workspace root manifest*, not to the
member, so it is returned already resolved as an absolute path (`joinpath`
against the member directory then leaves it unchanged).

Used only when `cargo tree` cannot answer; see `local_path_dependency_dirs`.
"""
function _declared_path_dependencies(manifest::AbstractString)::Vector{String}
    isfile(manifest) || return String[]
    parsed = try
        TOML.parsefile(String(manifest))
    catch
        return String["unparsable-manifest"]
    end
    out = String[]
    dir = dirname(abspath(String(manifest)))
    workspace_deps, workspace_dir = _workspace_dependency_table(parsed, dir)

    function harvest!(table)
        table isa AbstractDict || return
        for (name, spec) in table
            spec isa AbstractDict || continue
            p = get(spec, "path", nothing)
            if p isa AbstractString
                push!(out, String(p))
                continue
            end
            # `dep = { workspace = true }`: the path lives in the workspace table.
            if get(spec, "workspace", false) === true
                inherited = get(workspace_deps, String(name), nothing)
                if inherited isa AbstractDict
                    ip = get(inherited, "path", nothing)
                    # Relative to the manifest that declares the workspace
                    # table, which is usually a directory above this member.
                    ip isa AbstractString &&
                        push!(out, abspath(joinpath(workspace_dir, String(ip))))
                end
            end
        end
    end

    for section in ("dependencies", "dev-dependencies", "build-dependencies")
        harvest!(get(parsed, section, nothing))
    end
    # [target.<key>.dependencies] and friends, for every target key.
    targets = get(parsed, "target", nothing)
    if targets isa AbstractDict
        for (_, per_target) in targets
            per_target isa AbstractDict || continue
            for section in ("dependencies", "dev-dependencies", "build-dependencies")
                harvest!(get(per_target, section, nothing))
            end
        end
    end
    # `[patch.<source>] name = { path = "../local" }` replaces a registry or
    # git dependency with a local crate — the dependency table itself still
    # says `version = "..."`, so harvesting it alone never sees the directory.
    # When the patched dependency is optional and a feature activates it, the
    # default `cargo tree` graph omits it too, and an edit to the local crate
    # changed neither the key nor the declared inputs (#339 review). Cargo
    # honours `[patch]` in the workspace root's manifest (or a crate's own
    # when it is its own root), and the paths are relative to the manifest
    # that declares them.
    _harvest_patch_paths!(out, parsed, dir)
    root = _workspace_root_dir(dir)
    if root !== nothing && _canonical_dir(root) != _canonical_dir(dir)
        root_manifest = _parse_manifest_or_nothing(joinpath(root, "Cargo.toml"))
        root_manifest isa AbstractDict && _harvest_patch_paths!(out, root_manifest, root)
    end
    return sort!(unique!(out))
end

# Every `path` a `[patch.<source>]` table of `parsed` names, made absolute
# against `dir`, the directory of the manifest that declares it.
function _harvest_patch_paths!(out::Vector{String}, parsed::AbstractDict, dir::AbstractString)
    patches = get(parsed, "patch", nothing)
    patches isa AbstractDict || return nothing
    for (_, per_source) in patches
        per_source isa AbstractDict || continue
        for (_, spec) in per_source
            spec isa AbstractDict || continue
            p = get(spec, "path", nothing)
            p isa AbstractString && push!(out, abspath(joinpath(String(dir), String(p))))
        end
    end
    return nothing
end

# `[workspace.dependencies]` of this manifest, of the workspace its
# `[package] workspace = "..."` names, else of the nearest ancestor manifest
# that declares a workspace. Returns the table together with the directory of
# the manifest that declared it, because the `path` values inside it are
# relative to *that* manifest, not to the member using them.
#
# The explicit key is checked before the ancestor walk for the same reason
# `_workspace_root_dir` checks it: the named workspace need not be an ancestor,
# so walking up cannot find it — and here the consequence is that an inherited
# `dep = { workspace = true }` is never discovered, i.e. a *missing input*
# rather than a missed invalidation (#287).
function _workspace_dependency_table(parsed::AbstractDict, dir::AbstractString)
    dir = String(dir)
    ws = get(parsed, "workspace", nothing)
    if ws isa AbstractDict
        deps = get(ws, "dependencies", nothing)
        deps isa AbstractDict && return deps, dir
    end

    explicit = _explicit_workspace_root(dir)
    if explicit !== nothing
        other = _parse_manifest_or_nothing(joinpath(explicit, "Cargo.toml"))
        if other isa AbstractDict
            ws2 = get(other, "workspace", nothing)
            if ws2 isa AbstractDict
                deps2 = get(ws2, "dependencies", nothing)
                deps2 isa AbstractDict && return deps2, explicit
            end
        end
    end

    parent = dirname(dir)
    while !isempty(parent) && parent != dirname(parent)
        candidate = joinpath(parent, "Cargo.toml")
        if isfile(candidate)
            other = try
                TOML.parsefile(candidate)
            catch
                nothing
            end
            if other isa AbstractDict
                ws2 = get(other, "workspace", nothing)
                if ws2 isa AbstractDict
                    deps2 = get(ws2, "dependencies", nothing)
                    deps2 isa AbstractDict && return deps2, parent
                end
            end
        end
        parent = dirname(parent)
    end
    return Dict{String, Any}(), dir
end

"""
    artifact_type_params(names, types) -> Vector{Pair{String, String}}

Build the `type_params` field from the **declared** parameter names and the
concrete types bound to them, preserving declaration order.

This is the ordered replacement for the sorted-values key `src/macros/generics.jl` used
before #278 Phase B: sorting the values discards which parameter got which type,
so `Dict(:T => Int32, :U => Int64)` and `Dict(:T => Int64, :U => Int32)` produced
the same monomorphization key (#247).
"""
function artifact_type_params(names, types)::Vector{Pair{String, String}}
    names_v = collect(names)
    types_v = collect(types)
    length(names_v) == length(types_v) || throw(ArgumentError(
        "got $(length(names_v)) parameter names but $(length(types_v)) types"))
    return Pair{String, String}[string(n) => string(t) for (n, t) in zip(names_v, types_v)]
end

"""
    artifact_type_params(param_order, bindings::AbstractDict) -> Vector{Pair{String, String}}

As above, but looking each parameter of `param_order` up in `bindings`
(a `Symbol`-keyed mapping such as the `type_params` argument of
`monomorphize_function`). The declared order wins; the dictionary's iteration
order is irrelevant.
"""
function artifact_type_params(param_order, bindings::AbstractDict)::Vector{Pair{String, String}}
    out = Pair{String, String}[]
    for p in param_order
        key = p isa Symbol ? p : Symbol(string(p))
        haskey(bindings, key) || throw(ArgumentError(
            "no binding for type parameter $(key)"))
        push!(out, string(key) => string(bindings[key]))
    end
    return out
end

# The build-environment policy — `ARTIFACT_BUILD_ENV_PREFIXES`,
# `ARTIFACT_BUILD_ENV_NAMES`, `ARTIFACT_BUILD_ENV_DENY_SUBSTRINGS`,
# `ARTIFACT_BUILD_SCRIPT_ENV_NAMES`, `ARTIFACT_BUILD_SCRIPT_ENV_PREFIXES` and
# `artifact_build_env_captured` — lives in `src/artifacts/extractor_identity.jl` since
# #409, so that `deps/build.jl` applies the same policy to the extractor's own
# build; it is still the policy every artifact key here uses.

"""
    ARTIFACT_ENV_ABSENT

Marker recorded for a build variable that is **not set**, as opposed to one set
to the empty string. The two are different to Cargo — an empty `RUSTFLAGS`
suppresses the rustflags a Cargo config would otherwise contribute — so they
must never share a key. A variable that is set is recorded as
`"present:" * value`, which can never equal this marker.
"""
const ARTIFACT_ENV_ABSENT = "absent"

_artifact_env_value(env, name) =
    haskey(env, name) ? string("present:", env[name]) : ARTIFACT_ENV_ABSENT

"""
    artifact_build_env(; env = ENV) -> Vector{Pair{String, String}}

Snapshot of every build variable in `env` that
`artifact_build_env_captured` accepts, sorted by name so the encoding is
deterministic. Values carry their presence explicitly (see
`ARTIFACT_ENV_ABSENT`). Suitable for the `build_env` field of
`ArtifactId`.
"""
function artifact_build_env(; env = ENV)
    names = String[String(k) for k in keys(env) if artifact_build_env_captured(String(k))]
    sort!(names)
    return Pair{String, String}[n => _artifact_env_value(env, n) for n in names]
end

"""
    artifact_build_env(names; env = ENV) -> Vector{Pair{String, String}}

As above but for an explicit list of variable names, sorted, with absent
variables recorded as `ARTIFACT_ENV_ABSENT` rather than dropped (so
"unset" and "set to the empty string" produce different keys). Names that
`artifact_build_env_captured` rejects — anything that looks like a
credential — are skipped even when named explicitly.
"""
function artifact_build_env(names; env = ENV)
    wanted = String[n for n in sort(collect(String.(names))) if artifact_build_env_captured(n)]
    return Pair{String, String}[n => _artifact_env_value(env, n) for n in wanted]
end

"""
    artifact_codegen_options(compiler) -> Vector{Pair{String, String}}

Codegen options of a `RustCompiler` in a fixed order, for the `codegen` field of
`ArtifactId`.
"""
function artifact_codegen_options(compiler)
    return Pair{String, String}[
        "opt_level" => string(compiler.optimization_level),
        "debug_info" => string(compiler.emit_debug_info),
    ]
end
