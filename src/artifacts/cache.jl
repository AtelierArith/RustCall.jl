# Compilation caching for RustCall.jl: the persistent cache of compiled
# artifacts in a Scratch.jl space (`get_cache_dir`, #252).
#
# IMPORTANT — Hashing rule for keys and names
# ===========================================
# Julia's built-in `hash()` is randomized per session (hash flooding protection).
# Every cache key, library name and temporary project name derives from the
# artifact identity in `src/artifacts/artifact_id.jl` (`artifact_key`, #278), and
# `scripts/lint_artifact_identity.sh` fails
# CI on a `hash()`-named artifact anywhere else. `stable_content_hash()` (below)
# is a plain SHA-256 of a string for content digests that are not keys.

using SHA
using Dates
using Scratch: Scratch

"""
    CACHE_LOCK

ReentrantLock guarding concurrent access to the cache directory.
Prevents corruption when multiple tasks/threads save or load cached
artifacts simultaneously.
"""
const CACHE_LOCK = ReentrantLock()

"""
    stable_content_hash(data::String) -> String

Compute a deterministic, session-stable hex digest of `data` using SHA-256.

This function MUST be used instead of Julia's `hash()` whenever the result is
persisted to disk or must be reproducible across Julia processes.  Julia's
built-in `hash()` is intentionally randomized per session for hash-flooding
protection and therefore unsuitable for persistent cache keys, library names,
or file names.

# Returns
- A 64-character lowercase hex string (SHA-256 digest).

# Examples
```julia
h = stable_content_hash("fn add(a: i32, b: i32) -> i32 { a + b }")
@assert length(h) == 64
@assert h == stable_content_hash("fn add(a: i32, b: i32) -> i32 { a + b }")
```
"""
function stable_content_hash(data::String)::String
    return bytes2hex(sha256(data))
end

"""
    CacheMetadata

Metadata stored with cached libraries.
"""
struct CacheMetadata
    cache_key::String
    code_hash::String  # SHA256 hex digest (session-stable)
    compiler_config::String  # Serialized compiler config
    target_triple::String
    created_at::DateTime
    functions::Vector{String}  # List of exported functions
end

"""
    CACHE_FORMAT_VERSION

Version of the on-disk cache *layout*, and only of the layout: it names the
directory every cached artifact lives under, the scratch space
`cache-v\$(CACHE_FORMAT_VERSION)` (`CACHE_SCRATCH_NAME`, `get_cache_dir`).

Bump it whenever the meaning of the files under `get_cache_dir` changes in a way
that makes older entries unreachable — as issue #278 Phase B does by routing
every key through `artifact_key`. Namespacing rather than deleting means old
trees stay on disk for rollback and for bisecting RustCall versions, and no
intermediate state can serve a stale hit from the previous format.

The identity *record* has its own version, `ARTIFACT_ID_SCHEMA_VERSION`, which is
part of every key; this constant covers the directory layout only.

Version history:
- `1` — implicit, pre-#278: cache files directly under `~/.julia/compiled/.../RustCall`.
- `2` — every key produced by `artifact_key` (#278 Phase B); under
  `~/.julia/compiled/.../RustCall/v2` until #252 moved the cache into the
  `cache-v2` scratch space.
"""
const CACHE_FORMAT_VERSION = 2

"""
    CACHE_SCRATCH_NAME

The name of the scratch space every cached artifact lives in, `cache-v<N>` for
`CACHE_FORMAT_VERSION` `N` (#252).

Scratch spaces are namespaced by the owning package's UUID, not by its version,
so the format version has to be part of the *name* for two RustCalls that
disagree about the on-disk layout to keep separate trees.
"""
const CACHE_SCRATCH_NAME = "cache-v$(CACHE_FORMAT_VERSION)"

"""
    _legacy_cache_root() -> String

The pre-#252 cache root, `\$(DEPOT_PATH[1])/compiled/vX.Y/RustCall`.

!!! danger "Read-only, and not RustCall's to empty"
    This is **Julia's own package precompile directory for RustCall**, where
    Julia writes `<slug>.ji` and `<slug>.dylib`/`.so`/`.dll` native images (and
    `.dSYM` bundles beside them). RustCall used to keep its compiled Rust
    libraries here too; since #252 it writes to a scratch space instead
    (`get_cache_dir`) and **never creates this directory** — it is only ever
    read, and only by the opt-in legacy sweep.

    Nothing here may be deleted unless RustCall demonstrably wrote it: only its
    own version subdirectories and `_LEGACY_CACHE_DIRS`, plus loose files
    matching the exact naming the pre-#278 layout used (`_LEGACY_CACHE_FILE`).
    Removing a fresh `.ji` would throw away Julia's precompilation output and
    can race a concurrent Julia process writing it.
"""
function _legacy_cache_root()
    return joinpath(DEPOT_PATH[1], "compiled", "v$(VERSION.major).$(VERSION.minor)", "RustCall")
end

# `(depot path snapshot, RUSTCALL_CACHE_DIR) => resolved cache directory`.
# `get_cache_dir` is on the lookup path of every cached compile, and resolving
# it probes the filesystem for a writable depot, so the answer is memoized and
# invalidated whenever either input changes (which is what tests do).
const _CACHE_DIR_MEMO = _state_view(:cache_dir_memo,
    Ref{Union{Nothing, Tuple{Vector{String}, String, String}}}(nothing))

"""
    _reset_cache_dir_memo!()

Drop the memoized cache directory. Only needed by tests that move `DEPOT_PATH`
or `RUSTCALL_CACHE_DIR` out from under a running session; normal use is
invalidated automatically because both inputs are part of the memo key.
"""
function _reset_cache_dir_memo!()
    lock(CACHE_LOCK) do
        _CACHE_DIR_MEMO[] = nothing
    end
    return nothing
end

"""
    _cache_dir_override() -> String

`RUSTCALL_CACHE_DIR`, expanded and absolutised, or `""` when unset or empty.

The documented escape hatch for air-gapped and CI setups that need the cache in
a specific place (#252): when it is set, no depot is consulted at all.
"""
function _cache_dir_override()
    raw = get(ENV, "RUSTCALL_CACHE_DIR", "")
    return isempty(raw) ? "" : abspath(expanduser(raw))
end

# `_depot_is_writable` and `_writable_depot` moved to src/native_layout.jl in
# #258: the native build products choose a depot by the same rule, and that
# file is the one both the module and `deps/build.jl` can include.

"""
    get_cache_dir() -> String

The directory RustCall keeps compiled libraries, checksums, metadata and Cargo
build products in.

Since #252 this is a **scratch space** — `Scratch.get_scratch!(RustCall,
CACHE_SCRATCH_NAME)`, i.e. `<depot>/scratchspaces/<RustCall UUID>/cache-vN`.
Scratch spaces are the standard, `Pkg.gc()`-tracked, writable-by-construction
per-package store; RustCall writes **nothing** under `~/.julia/compiled/`, which
is Julia's own precompile directory and is read-only in many deployments.

Resolution order:

1. `RUSTCALL_CACHE_DIR`, when set — a documented, absolute escape hatch.
2. The scratch space in the first writable `DEPOT_PATH` entry. `Scratch`'s own
   default is the first depot only; scanning means a read-only
   `DEPOT_PATH[1]` in front of a writable depot is not fatal.

Throws a `RustError` when no depot can be written to, naming the depots tried
and the override.
"""
function get_cache_dir()
    return lock(CACHE_LOCK) do
        depots = String[String(d) for d in DEPOT_PATH]
        override = _cache_dir_override()
        memo = _CACHE_DIR_MEMO[]
        if memo !== nothing && memo[1] == depots && memo[2] == override
            isdir(memo[3]) && return memo[3]
        end

        dir = if !isempty(override)
            mkpath(override)
            override
        else
            depot = _writable_depot()
            if depot === nothing
                throw(RustError(
                    "RustCall cannot create its compilation cache: none of the " *
                    "depots in DEPOT_PATH is writable ($(join(depots, ", "))). " *
                    "Set RUSTCALL_CACHE_DIR to a writable directory, or add a " *
                    "writable depot to DEPOT_PATH/JULIA_DEPOT_PATH."))
            end
            Scratch.get_scratch!(@__MODULE__, CACHE_SCRATCH_NAME; depot_path = depot)
        end

        _CACHE_DIR_MEMO[] = (depots, override, dir)
        return dir
    end
end

"""
    _LEGACY_CACHE_DIRS

Subdirectories the pre-#278 (unversioned) layout created directly under
`_legacy_cache_root()`: `save_cached_library` wrote metadata to `metadata/` and
`build_cargo_project_cached` wrote to `cargo/`. Both names are RustCall's own —
Julia creates no directory there — so they are safe to remove.
"""
const _LEGACY_CACHE_DIRS = ("cargo", "metadata")

"""
    _LEGACY_CACHE_FILE

The exact naming the pre-#278 layout used for loose files in
`_legacy_cache_root()`, taken from the code that wrote them, not guessed:

- `save_cached_library`  → `<cache_key><lib_ext>`
- `_save_checksum`       → `<cache_key><lib_ext>.sha256`
- the LLVM IR cache of the LLVM path removed in 0.3.0 (#265)
                         → `<cache_key>.ll`

`cache_key` was always a `stable_content_hash` digest, i.e. lowercase hex (64
characters, or 32 for the Cargo-side keys). That is what makes the pattern safe
to delete by: Julia's precompile images in the same directory are named after a
package slug (`qLtCw_2ChqG.ji`, `qLtCw_2ChqG.dylib`) which contains uppercase
letters and an underscore and therefore can never match, and anything else in
the directory is by definition not ours.

A file that does not match this is never removed, whatever it looks like.
"""
const _LEGACY_CACHE_FILE = r"^[0-9a-f]{32,64}(\.(dylib|so|dll)(\.sha256)?|\.ll)$"

"""
    _CACHE_SCRATCH_SIBLING

A scratch space belonging to another on-disk cache format: `cache-v<n>`, the
naming `CACHE_SCRATCH_NAME` produces. Nothing else in
`scratchspaces/<RustCall UUID>` is swept, so a future RustCall that keeps a
differently named space of its own is never touched.
"""
const _CACHE_SCRATCH_SIBLING = r"^cache-v(\d+)$"

"""
    _stale_cache_format_dirs() -> Vector{String}

Scratch spaces of *older* cache formats — `cache-v<n>` with `n <
CACHE_FORMAT_VERSION`, beside the current `get_cache_dir()`.

These are unambiguously RustCall's own (the directory is namespaced by its
package UUID) and unreadable by this version, so a plain
`sweep_stale_cache_formats()` removes them. Newer-versioned siblings are
deliberately left alone: a future RustCall sharing the depot keeps its cache.

Empty when `RUSTCALL_CACHE_DIR` is set — an explicitly chosen directory has no
sibling namespace to sweep.
"""
function _stale_cache_format_dirs()
    out = String[]
    isempty(_cache_dir_override()) || return out
    root = dirname(get_cache_dir())
    isdir(root) || return out
    for entry in readdir(root)
        path = joinpath(root, entry)
        isdir(path) || continue
        m = match(_CACHE_SCRATCH_SIBLING, entry)
        m === nothing && continue
        parse(Int, m.captures[1]) < CACHE_FORMAT_VERSION && push!(out, path)
    end
    return out
end

"""
    _legacy_cache_dirs() -> Vector{String}

Cache directories under `_legacy_cache_root()` — the pre-#252 root inside
Julia's precompile directory. Every `v<n>` subdirectory counts, not just the
older ones: since #252 RustCall writes none of them, so all of them are
abandoned, whatever their number. `_LEGACY_CACHE_DIRS` (the unversioned pre-#278
layout) counts too.

Everything else in that directory is Julia's, or someone else's, and is never
returned — see the warning on `_legacy_cache_root`. The root itself is never
created and never removed.
"""
function _legacy_cache_dirs()
    root = _legacy_cache_root()
    out = String[]
    isdir(root) || return out
    for entry in readdir(root)
        path = joinpath(root, entry)
        isdir(path) || continue
        if match(r"^v(\d+)$", entry) !== nothing || entry in _LEGACY_CACHE_DIRS
            push!(out, path)
        end
    end
    return out
end

"""
    _legacy_cache_files() -> Vector{String}

Loose files directly under `_legacy_cache_root()` that the pre-#278 layout
wrote, identified by `_LEGACY_CACHE_FILE` and nothing else. Everything the
pattern does not match — Julia's `.ji` and native images above all — is not
RustCall's and is never returned.
"""
function _legacy_cache_files()
    root = _legacy_cache_root()
    out = String[]
    isdir(root) || return out
    for entry in readdir(root)
        path = joinpath(root, entry)
        isfile(path) || continue
        occursin(_LEGACY_CACHE_FILE, entry) && push!(out, path)
    end
    return out
end

"""
    sweep_stale_cache_formats(; legacy::Bool = false) -> Int

Best-effort removal of cache trees this RustCall can no longer read. Returns the
number of entries removed and never throws: a locked or unreadable entry is
skipped and simply stays on disk.

Older scratch siblings (`_stale_cache_format_dirs`) are always swept — they are
RustCall's own, in a directory namespaced by its package UUID.

The pre-#252 tree under `_legacy_cache_root()` is swept **only** when `legacy`
is true, because it lives inside Julia's own precompile directory for RustCall;
see the warning there. Even then only RustCall's own version subdirectories,
`_LEGACY_CACHE_DIRS`, and loose files matching `_LEGACY_CACHE_FILE` are touched,
and the root directory itself is left in place.
"""
function sweep_stale_cache_formats(; legacy::Bool = false)
    removed = 0
    paths = _stale_cache_format_dirs()
    if legacy
        append!(paths, _legacy_cache_dirs())
    end
    for path in paths
        try
            rm(path, recursive = true, force = true)
            removed += 1
        catch e
            @debug "Could not remove stale cache directory" path exception = e
        end
    end
    if legacy
        for path in _legacy_cache_files()
            try
                rm(path, force = true)
                removed += 1
            catch e
                @debug "Could not remove legacy cache file" path exception = e
            end
        end
    end
    return removed
end

"""
    get_metadata_dir() -> String

Get the directory for cache metadata files.
"""
function get_metadata_dir()
    cache_dir = get_cache_dir()
    metadata_dir = joinpath(cache_dir, "metadata")
    mkpath(metadata_dir)
    return metadata_dir
end

"""
    RUSTC_BUILD_ENV_NAMES

Environment that changes what a direct `rustc` invocation produces: rustc itself
ignores `RUSTFLAGS`, but rustup's proxy honours `RUSTUP_TOOLCHAIN`, and
`RUSTFLAGS` is tracked so a user who sets it sees the same rebuild behaviour as
with Cargo-backed blocks. An allowlist by name, never a `CARGO_*` sweep, so a
credential can never reach a key (see `artifact_build_env_captured`).
"""
const RUSTC_BUILD_ENV_NAMES = ("RUSTFLAGS", "RUSTUP_TOOLCHAIN")

"""
    generate_cache_key(code::AbstractString, compiler::RustCompiler; kwargs...) -> String

The identity of one direct-`rustc` artifact: `artifact_key` of an `ArtifactId`
describing the source, the compiler snapshot, the `#[cfg]` set it was expanded
under, the tracked rustc environment, the toolchain fingerprint and — since
#252 — the identity of the compiler that actually runs
(`artifact_compiler_identity`, from `RustToolChain`, never a bare `rustc` on
`PATH` that could degrade to `"unknown"`).

This is the **only** key formula of the direct-rustc path: the on-disk cache key
and the in-memory library name (`_rustc_block_identity`) are the same value, so
the two can no longer drift apart (#278).

# Keyword arguments
- `cfg_text`: the `#[cfg]` snapshot the wrappers were generated from;
  `nothing` (the default) means the current strict snapshot, as in
  `expand_inline`.
- `dependencies`, `build_env`: extra identity components for callers that have
  them; both default to empty, and `build_env` is merged with the tracked rustc
  environment.

Throws a `RustError` when the compiler cannot be identified: a request that is
about to compile must not be cached under an unidentifiable toolchain (#252).
"""
function generate_cache_key(code::AbstractString, compiler::RustCompiler;
                            cfg_text::Union{Nothing, AbstractString} = nothing,
                            dependencies = String[],
                            build_env = Pair{String, String}[])
    text = cfg_text === nothing ? _cfg_snapshot(:strict) : String(cfg_text)
    env = vcat(artifact_build_env(RUSTC_BUILD_ENV_NAMES),
               Pair{String, String}[String(first(p)) => String(last(p)) for p in build_env])
    return artifact_key(ArtifactId(
        kind = "rustc",
        source = String(code),
        target_triple = compiler.target_triple,
        codegen = artifact_codegen_options(compiler),
        cfg = String[stable_content_hash(text)],
        dependencies = dependencies,
        build_env = env,
    ))
end

"""
    get_cached_library(cache_key::String) -> Union{String, Nothing}

Check if a cached library exists for the given cache key.
Returns the path to the cached library if it exists, nothing otherwise.
"""
function get_cached_library(cache_key::String)
    cache_dir = get_cache_dir()
    lib_ext = get_library_extension()
    lib_path = joinpath(cache_dir, "$(cache_key)$(lib_ext)")

    if isfile(lib_path)
        return lib_path
    end

    return nothing
end

"""
    _compute_file_checksum(path::String) -> String

Compute SHA-256 checksum of a file for integrity verification.
"""
function _compute_file_checksum(path::String)::String
    return bytes2hex(open(sha256, path))
end

"""
    _publish_temp_path(path) -> String

The temporary file a publisher writes before renaming it onto `path`. Unique
per process and per call: a fixed `path * ".tmp"` is shared by two publishers
of the same key — two sessions, or two tasks — and one then truncates or
renames away the other's half-written file (#394, #460). Every
write-then-rename in the cache takes its name from here.
"""
_publish_temp_path(path::AbstractString) =
    string(path, ".", getpid(), ".", string(rand(UInt64), base = 16), ".tmp")

"""
    _save_checksum(cache_key::String, lib_path::String)

Save a SHA-256 checksum file alongside a cached library.
"""
function _save_checksum(cache_key::String, lib_path::String)
    checksum = _compute_file_checksum(lib_path)
    checksum_path = lib_path * ".sha256"
    # Unique per process and per call: a fixed `.tmp` is shared by two
    # publishers of the same key, and one then truncates the other's (#394).
    tmp_path = _publish_temp_path(checksum_path)
    open(tmp_path, "w") do io
        println(io, checksum)
    end
    mv(tmp_path, checksum_path, force=true)
end

"""
    _verify_cached_checksum(cache_key::String, lib_path::String)

Verify the SHA-256 checksum of a cached library. Throws an error if the
checksum doesn't match (possible corruption or tampering).
"""
function _verify_cached_checksum(cache_key::String, lib_path::String)
    checksum_path = lib_path * ".sha256"
    if !isfile(checksum_path)
        # No checksum file (legacy cache entry) — allow loading with a warning
        @debug "No checksum file for cached library: $lib_path"
        return
    end

    stored_checksum = strip(read(checksum_path, String))
    actual_checksum = _compute_file_checksum(lib_path)

    if stored_checksum != actual_checksum
        # Remove the corrupted cache entry
        rm(lib_path, force=true)
        rm(checksum_path, force=true)
        error("Cache checksum mismatch for key $cache_key: expected $stored_checksum, got $actual_checksum. Corrupted cache entry removed.")
    end
end

"""
    _publish_cache_file(src, dst) -> (path = dst, published::Bool)

Put `src` into the cache at `dst` so that **no concurrent reader can ever see a
missing or half-written file there** (#394).

# Why this cannot be a `cp`

`cp(src, dst; force = true)` unlinks `dst` and then writes it, and the write of
a multi-megabyte `.dylib` is not instant. Every RustCall cache key is the
complete artifact identity, so two processes routinely want the same `dst` —
and the test suite runs sixteen of them against one cache directory. `CACHE_LOCK`
does not help: it is process-local. Measured on one such destination, a reader
polling while twelve `cp`s ran saw it **absent 1182 times and short 32971
times** out of 34615 observations. That is the flake of #394: the reader is
another worker that had just looked the key up and then got
`SystemError: No such file or directory` from `include_dependency`, or
`could not load library` from `dlopen`.

# The two rules

  * **An existing `dst` is never touched.** The key is the whole identity of the
    artifact, so a file already there *is* this artifact; rewriting it could only
    replace equivalent bytes with equivalent bytes, while exposing every reader
    to the window above. It may also be `dlopen`ed or mapped right now, which on
    Windows makes the rewrite fail outright and on any platform makes it
    pointless.
  * **A new `dst` appears whole, and exactly once.** The copy goes to a private
    temporary name in the *same directory*, and `dst` is then created as a
    **hard link** to it. `link` is the one filesystem operation that both
    publishes atomically and refuses an existing destination: the name appears
    already pointing at the finished copy, so a reader never sees a partial
    file, and a second publisher gets `EEXIST` instead of replacing the first.

The `isfile` check above is only a fast path — it cannot be the guarantee,
because two processes can both pass it before either publishes. A rename would
not close that hole: `mv` checks for an existing destination in Julia and then
calls `rename`, which *replaces* whatever appeared in between, so the nominal
loser could overwrite the winner. Two direct-`rustc` builds of one key come from
different temporary directories and need not be byte-identical, and the
checksums would then describe bytes that are no longer there — a concurrent
verifier deletes such an entry as corrupt. Hence the link.

Losing the race is not an error: the publisher that arrives second drops its
temporary file and keeps what is already there, which is the same artifact.

`published` says whether this call is the one that created `dst`. Only the
publisher knows its own bytes are the ones in the cache, which is what
`save_cached_library` needs in order to write a checksum that cannot be wrong.

# Why there is no fallback

A filesystem that rejects hard links — exFAT, some network mounts — is
reachable, because `RUSTCALL_CACHE_DIR` overrides the location outright. There
the write simply **fails**, and every caller treats a failed cache write as
"not cached" and carries on (`build_cargo_project_cached`, the inline string
literal path in `src/macros/ruststr.jl` and `_cache_generic_library` all warn and
continue). A rename fallback was
tried and removed: it publishes atomically for a reader but cannot refuse an
existing destination, so it reinstates exactly the replacement — and the
checksum corruption behind it — that the link exists to prevent. No cache is
better than a cache that can delete its own entries.
"""
function _publish_cache_file(src::AbstractString, dst::AbstractString)
    isfile(dst) && return (path = String(dst), published = false)
    mkpath(dirname(dst))
    # Unique per process *and* per call: two publishers of one key must not
    # share a temporary name, or one would truncate the other's copy.
    tmp = string(dst, ".", getpid(), ".", string(rand(UInt64), base = 16), ".tmp")
    try
        cp(src, tmp; force = true)
        try
            Base.Filesystem.hardlink(tmp, dst)
            return (path = String(dst), published = true)
        catch
            # `EEXIST`: someone published while we were copying. Their file is
            # this artifact too, so that is the answer rather than a failure.
            isfile(dst) && return (path = String(dst), published = false)
            # Anything else fails the write; see "Why there is no fallback".
            rethrow()
        end
    finally
        # A successful link leaves `dst` naming the same inode, so dropping the
        # staging name does not touch the published file — but it is the *same*
        # file, and on Windows a DLL another process has already mapped cannot be
        # unlinked under either of its names. Removing the alias is housekeeping,
        # and a failure here must not turn a published entry into an error before
        # its checksum and metadata are written.
        try
            rm(tmp; force = true)
        catch err
            @debug "Could not remove the cache staging name" tmp exception = err
        end
    end
end

"""
    save_cached_library(cache_key::String, lib_path::String, metadata::CacheMetadata)

Save a compiled library to the cache along with its metadata and checksum.
"""
function save_cached_library(cache_key::String, lib_path::String, metadata::CacheMetadata)
    lock(CACHE_LOCK) do
        cache_dir = get_cache_dir()
        lib_ext = get_library_extension()
        dest_lib_path = joinpath(cache_dir, "$(cache_key)$(lib_ext)")

        # Published, not copied over: a reader in another process must never see
        # this path absent or half-written (#394).
        published = _publish_cache_file(lib_path, dest_lib_path)

        # Only the publisher writes the checksum. `dst` is created once, by one
        # process, so anyone else writing one could be describing bytes that are
        # not there — and `_verify_cached_checksum` deletes an entry whose
        # checksum does not match. A non-publisher fills in a *missing* one,
        # since a missing checksum only costs verification; either way it is
        # computed from the file that is in the cache, never from `lib_path`.
        if published.published || !isfile(published.path * ".sha256")
            _save_checksum(cache_key, published.path)
        end

        # Save metadata (called under the same lock)
        _save_cache_metadata_unlocked(cache_key, metadata)

        return dest_lib_path
    end
end

"""
    load_cached_library(cache_key::String) -> String

The path of the cached library for `cache_key`, verified and ready to be
opened.

It does **not** `dlopen` any more (#277 Phase B): opening a compiled artifact,
choosing its `dlopen` flags and registering the resulting handle are one
decision that lives in `load_artifact!` (`src/loading/loadpolicy.jl`). This function
owns the cache half — the lookup and the checksum verification (#198) — under
`CACHE_LOCK`, and hands the caller a path.
"""
function load_cached_library(cache_key::String)
    lock(CACHE_LOCK) do
        cached_lib = get_cached_library(cache_key)
        if cached_lib === nothing
            error("Cached library not found for key: $cache_key")
        end

        # Verify checksum before handing the path out (issue #198)
        _verify_cached_checksum(cache_key, cached_lib)

        return cached_lib
    end
end

"""
    save_cache_metadata(cache_key::String, metadata::CacheMetadata)

Save cache metadata to a JSON file.

# Arguments
- `cache_key::String`: The cache key identifying the cached library
- `metadata::CacheMetadata`: Metadata to save

# Example
```julia
metadata = CacheMetadata(
    "abc123...",                             # cache_key
    stable_content_hash(source),             # code_hash
    "2_false",                               # compiler_config
    "x86_64-unknown-linux-gnu",              # target_triple
    now(),                                   # created_at
    ["add", "multiply"],                     # functions
)
save_cache_metadata("abc123...", metadata)
```
"""
function save_cache_metadata(cache_key::String, metadata::CacheMetadata)
    lock(CACHE_LOCK) do
        _save_cache_metadata_unlocked(cache_key, metadata)
    end
end

# Internal helper called when CACHE_LOCK is already held.
function _save_cache_metadata_unlocked(cache_key::String, metadata::CacheMetadata)
    metadata_dir = get_metadata_dir()
    metadata_path = joinpath(metadata_dir, "$(cache_key).json")

    # Write to a temp file first, then atomically rename to prevent partial
    # reads. The name is unique per process and per call, or two publishers of
    # one key share it and one truncates the other's (#394).
    tmp_path = _publish_temp_path(metadata_path)
    # A flat JSON object, every value escaped (`_json_write_string`, #646) so a
    # `"` or `\` in a field cannot end its string early.
    fields = (
        "cache_key" => metadata.cache_key,
        "code_hash" => metadata.code_hash,
        "compiler_config" => metadata.compiler_config,
        "target_triple" => metadata.target_triple,
        "created_at" => string(metadata.created_at),
    )
    open(tmp_path, "w") do io
        println(io, "{")
        for (k, v) in fields
            print(io, "  ")
            _json_write_string(io, k)
            print(io, ": ")
            _json_write_string(io, v)
            println(io, ",")
        end
        print(io, "  ")
        _json_write_string(io, "functions")
        print(io, ": [")
        for (i, f) in enumerate(metadata.functions)
            i > 1 && print(io, ", ")
            _json_write_string(io, f)
        end
        println(io, "]")
        println(io, "}")
    end
    mv(tmp_path, metadata_path, force=true)
end

"""
    load_cache_metadata(cache_key::String) -> Union{CacheMetadata, Nothing}

Load cache metadata from a JSON file.

# Arguments
- `cache_key::String`: The cache key identifying the cached library

# Returns
- `Union{CacheMetadata, Nothing}`: The loaded metadata, or `nothing` if not found

Reads back the flat JSON object `save_cache_metadata` writes; a file it cannot
parse is reported with a warning and treated as absent.

# Example
```julia
meta = load_cache_metadata("abc123...")
if meta !== nothing
    println("Cache created at: \$(meta.created_at)")
end
```
"""
function load_cache_metadata(cache_key::String)
    lock(CACHE_LOCK) do
        _load_cache_metadata_unlocked(cache_key)
    end
end

function _load_cache_metadata_unlocked(cache_key::String)
    metadata_dir = get_metadata_dir()
    metadata_path = joinpath(metadata_dir, "$(cache_key).json")

    if !isfile(metadata_path)
        return nothing
    end

    try
        # Read with the JSON reader (`parse_json`, #646). A missing field reads
        # as "" and a missing timestamp as now, as before.
        parsed = parse_json(read(metadata_path, String))
        parsed isa Dict{String, Any} ||
            error("$(metadata_path) is not a JSON object")
        field(key) = begin
            v = get(parsed, key, "")
            v isa String || error("field \"$(key)\" of $(metadata_path) is not a string")
            v
        end
        ck = field("cache_key")
        ch = field("code_hash")
        cc = field("compiler_config")
        tt = field("target_triple")
        ca_str = field("created_at")
        raw_funcs = get(parsed, "functions", Any[])
        raw_funcs isa Vector{Any} && all(f -> f isa String, raw_funcs) ||
            error("field \"functions\" of $(metadata_path) is not an array of strings")
        funcs = String[f for f in raw_funcs]
        created_at = isempty(ca_str) ? Dates.now() : DateTime(ca_str)

        return CacheMetadata(ck, ch, cc, tt, created_at, funcs)
    catch e
        @warn "Failed to load cache metadata: $e"
        return nothing
    end
end

"""
    clear_cache(; sweep_legacy::Bool = false)

Clear all cached libraries and metadata: the current scratch space, plus the
scratch spaces older cache formats left behind.

The pre-#252 tree under `_legacy_cache_root()` is removed only with
`sweep_legacy = true`. It lives inside Julia's own precompile directory for
RustCall (see the warning there), so removing it is opt-in even though every
name matched is exact.

The persisted `Cargo.lock` files (`lockfile_dir`, #256) are **kept**: they are
inputs of a build — the resolution a `// cargo-deps:` block is pinned to — not
compiled output, and clearing compiled artifacts must not silently re-resolve
every dependency set. `clear_lockfiles()` removes them on request.

On Windows, some files may be locked and cannot be deleted immediately.
"""
function clear_cache(; sweep_legacy::Bool = false)
    lock(CACHE_LOCK) do
        _clear_cache_unlocked(; sweep_legacy = sweep_legacy)
    end
end

"""
    CACHE_INPUT_DIRS

Entries directly under the cache directory that `clear_cache` leaves in place:
they hold build *inputs* RustCall persisted, not compiled output. Today the
`lockfiles` store (#256).
"""
const CACHE_INPUT_DIRS = ("lockfiles",)

function _clear_cache_unlocked(; sweep_legacy::Bool = false)
    # Clearing "the cache" means every format this RustCall is responsible for,
    # not just the current one, or a `clear_cache()` would leave older scratch
    # spaces on disk forever.
    sweep_stale_cache_formats(; legacy = sweep_legacy)
    cache_dir = get_cache_dir()
    isdir(cache_dir) || return nothing
    # Entry by entry, never the directory as a whole: the `lockfiles` store is
    # an input and stays (#256), and on Windows a still-mapped library refuses
    # to be deleted — the rest of the cache is cleared around it rather than
    # the whole operation failing.
    for entry in readdir(cache_dir)
        entry in CACHE_INPUT_DIRS && continue
        path = joinpath(cache_dir, entry)
        try
            rm(path, recursive = true, force = true)
        catch e
            e isa Base.IOError || rethrow(e)
            @debug "Could not remove a cache entry (file may be in use)" path exception = e
        end
    end
    return nothing
end

"""
    get_cache_size() -> Int64

Get the total size of the cache directory in bytes.
"""
function get_cache_size()
    cache_dir = get_cache_dir()
    if !isdir(cache_dir)
        return Int64(0)
    end

    # The size of the *compiled* cache: the persisted lockfiles are inputs
    # (`CACHE_INPUT_DIRS`), survive `clear_cache`, and are not counted —
    # otherwise a cleared cache would never read as empty (#256).
    return _directory_size(cache_dir; skip = CACHE_INPUT_DIRS)
end

"""
    _directory_size(dir; skip = ()) -> Int64

The total size of the files under `dir`, leaving out the top-level entries
named in `skip`.

The cache holds live Cargo target directories (`crate_target_directory`,
#445), where Cargo creates and deletes temporary directories while it builds:
an entry that vanishes, or cannot be read, between listing and descending is
skipped rather than failing a size query.
"""
function _directory_size(dir::AbstractString; skip = ())
    total_size = Int64(0)
    for (root, dirs, files) in walkdir(dir; onerror = _ -> nothing)
        root == dir && filter!(d -> !(d in skip), dirs)
        for file in files
            file_path = joinpath(root, file)
            # One `stat`: a file removed after the listing reads as size 0,
            # and one that cannot be stat-ed (a directory that lost its
            # search permission) is skipped (#447 review).
            st = try
                stat(file_path)
            catch e
                e isa Base.IOError || rethrow()
                continue
            end
            isfile(st) && (total_size += st.size)
        end
    end
    return total_size
end

"""
    list_cached_libraries() -> Vector{String}

List all cache keys for cached libraries.
"""
function list_cached_libraries()
    cache_dir = get_cache_dir()
    if !isdir(cache_dir)
        return String[]
    end

    lib_ext = get_library_extension()
    cached_keys = String[]

    for file in readdir(cache_dir)
        if endswith(file, lib_ext)
            # Extract cache key from filename
            key = replace(file, lib_ext => "")
            push!(cached_keys, key)
        end
    end

    return cached_keys
end

# Remove one aged cache file; `false` when it could not be removed (on Windows a
# library this session has mapped cannot be deleted, which is not an error here).
function _remove_aged_cache_file(path::AbstractString)
    try
        rm(path; force = true)
        return true
    catch e
        e isa Base.IOError || rethrow()
        @debug "Could not remove an aged cache file" path exception = e
        return false
    end
end

"""
    cleanup_old_cache(max_age_days::Int = 30)

Remove cache entries older than max_age_days: libraries built by `rustc` and
their checksums, Cargo-built libraries and their `.cfg` sidecars, per-crate
Cargo target directories, and metadata. The `lockfiles` store
(`CACHE_INPUT_DIRS`) holds inputs of a build and is never aged away.

# Arguments
- `max_age_days::Int`: Maximum age in days (default: 30)

# Returns
- `Int`: Number of removed cache entries

# Example
```julia
# Remove cache entries older than 7 days
count = cleanup_old_cache(7)
println("Removed \$count old cache entries")
```
"""
function cleanup_old_cache(max_age_days::Int = 30)
    # Scratch spaces of an older cache format are unreachable by construction,
    # whatever their age: sweep them first (best effort). The legacy tree is
    # never swept from here — an age-based cleanup has no business deleting
    # files in a directory RustCall shares with Julia's precompile output;
    # `clear_cache(sweep_legacy = true)` is the explicit request for that.
    sweep_stale_cache_formats()

    cache_dir = get_cache_dir()
    if !isdir(cache_dir)
        return 0
    end

    # Ages are compared as raw POSIX times: `mtime` is seconds since the epoch,
    # and so is `time()`. A `now()` cutoff is local time while
    # `unix2datetime(mtime)` is UTC, which aged entries early or late by the
    # UTC offset (#643).
    cutoff_time = time() - max_age_days * 86400.0
    removed_count = 0

    # Files directly in the cache directory: the rustc-built libraries and
    # their checksums. Subdirectories are not entered here — `lockfiles/`
    # (`CACHE_INPUT_DIRS`) holds inputs of a build, never aged away.
    for file in readdir(cache_dir)
        file_path = joinpath(cache_dir, file)
        if isfile(file_path) && Base.Filesystem.mtime(file_path) < cutoff_time
            _remove_aged_cache_file(file_path) && (removed_count += 1)
        end
    end

    cargo_dir = get_cargo_cache_dir()

    # Cargo-built libraries `cargo/<key><ext>` and their `--print cfg`
    # sidecars `cargo/<key>.cfg` (`save_cargo_cached_library`,
    # `save_cargo_cached_cfg`), #643. Nothing else in `cargo/` is touched.
    lib_ext = get_library_extension()
    for file in readdir(cargo_dir)
        endswith(file, lib_ext) || endswith(file, ".cfg") || continue
        file_path = joinpath(cargo_dir, file)
        if isfile(file_path) && Base.Filesystem.mtime(file_path) < cutoff_time
            _remove_aged_cache_file(file_path) && (removed_count += 1)
        end
    end

    # Per-crate Cargo target directories, aged by the stamp RustCall writes
    # whenever it builds or probes there (#447 review). A directory without a
    # stamp is aged by its own mtime.
    targets_dir = joinpath(cargo_dir, "targets")
    if isdir(targets_dir)
        for entry in readdir(targets_dir; join = true)
            isdir(entry) || continue
            stamp = joinpath(entry, TARGET_LAST_USED_STAMP)
            last_used = Base.Filesystem.mtime(isfile(stamp) ? stamp : entry)
            last_used < cutoff_time || continue
            try
                rm(entry; recursive = true, force = true)
                removed_count += 1
            catch e
                e isa Base.IOError || rethrow()
                @debug "Could not remove a stale Cargo target directory" entry exception = e
            end
        end
    end

    # Also clean metadata directory
    metadata_dir = get_metadata_dir()
    if isdir(metadata_dir)
        for file in readdir(metadata_dir)
            file_path = joinpath(metadata_dir, file)
            if isfile(file_path) && Base.Filesystem.mtime(file_path) < cutoff_time
                _remove_aged_cache_file(file_path)
            end
        end
    end

    return removed_count
end

"""
    is_cache_valid(cache_key::String, code::String, compiler::RustCompiler; cfg_text = nothing) -> Bool

Check if a cached library is still valid for the given code and compiler
settings. `cfg_text` must be the same snapshot the key was generated under (see
`generate_cache_key`), or the recomputed key cannot match by construction.
"""
function is_cache_valid(cache_key::String, code::String, compiler::RustCompiler;
                        cfg_text::Union{Nothing, AbstractString} = nothing)
    # Generate expected cache key
    expected_key = generate_cache_key(code, compiler; cfg_text = cfg_text)

    # Check if keys match
    if cache_key != expected_key
        return false
    end

    # Check if file exists
    cached_lib = get_cached_library(cache_key)
    if cached_lib === nothing
        return false
    end

    # Check if file is readable
    if !isfile(cached_lib) || !isreadable(cached_lib)
        return false
    end

    return true
end
