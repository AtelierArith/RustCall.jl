# Cargo build integration for external dependencies
# Phase 3: Build Cargo projects and cache results

using SHA
using Dates
using RustToolChain: cargo

"""
    _cargo_panic_env(policy, env, release) -> Union{Nothing, Dict{String, String}}

The environment to run Cargo under: `env` (a captured build-time snapshot, or
the inherited environment when it is `nothing`) with
`CARGO_PROFILE_<PROFILE>_PANIC` pinned to the policy's strategy.

`nothing` when the policy pins nothing (`:crate_profile`: the manifest is the
user's, and forcing their profile from the outside would silently change how
their crate is built) and there is no snapshot to replay.

The profile name follows `release`, not `policy.cargo_profile` alone: a debug
build reads `CARGO_PROFILE_DEV_PANIC`.
"""
function _cargo_panic_env(policy::LoadPolicy, env::Union{Nothing, AbstractDict},
                          release::Bool)
    strategy = policy.panic_strategy
    if strategy in (:crate_profile, :cargo_default)
        return env
    end
    variable = "CARGO_PROFILE_$(uppercase(release ? "release" : "dev"))_PANIC"
    out = Dict{String, String}(env === nothing ? ENV : env)
    out[variable] = String(strategy)
    return out
end

"""
    _cargo_feature_args(features, default_features) -> Vector{String}

The Cargo flags naming a feature set, in the spelling `cargo build` takes:
`--no-default-features` when `default_features` is off, then `--features a,b`
when `features` is non-empty. Empty for the default build.
"""
function _cargo_feature_args(features::Vector{String}, default_features::Bool)
    args = String[]
    default_features || push!(args, "--no-default-features")
    isempty(features) || append!(args, ["--features", join(features, ",")])
    return args
end

"""
    cargo_offline() -> Bool

Whether `RUSTCALL_OFFLINE` asks for air-gapped builds (`1`, `true`, `yes`; case
insensitive). Every `cargo` invocation that could touch the network —
`generate-lockfile`, `build` — then carries `--offline`, and Cargo fails at once,
with its own message, on anything the local registry cache does not hold,
rather than hanging on a download (#256). The flag changes where Cargo looks,
not what it builds, so it is not part of any artifact identity.
"""
cargo_offline(env::AbstractDict = ENV) =
    lowercase(strip(get(env, "RUSTCALL_OFFLINE", ""))) in ("1", "true", "yes")

# The network half of a `cargo` argument vector: `--offline` under
# `RUSTCALL_OFFLINE`, nothing otherwise. A build path passes the environment
# its Cargo runs under (#481), so the flag and the build agree.
_cargo_network_args(env::AbstractDict = ENV) = cargo_offline(env) ? ["--offline"] : String[]

"""
    _cargo_build_args(release, features, default_features; locked = false) -> Vector{String}

The argument vector of the `cargo build` a project is built with: the profile,
then the feature set (`_cargo_feature_args`), then `--locked` when the project's
`Cargo.lock` is authoritative — it came from the lockfile store or was just
generated for exactly this project (`ensure_cargo_lockfile!`) — so Cargo builds
the resolved graph the identity describes or fails, never re-resolving behind
the key (#256); and `--offline` under `RUSTCALL_OFFLINE`. A plain `@rust_crate`
build made with `features = ...` / `default_features = false` passes them here,
so the crate is built with the configuration that was asked for and not its
default one (#307 review).
"""
function _cargo_build_args(release::Bool, features::Vector{String}, default_features::Bool;
                           locked::Bool = false, env::AbstractDict = ENV)
    args = ["build"]
    release && push!(args, "--release")
    append!(args, _cargo_feature_args(features, default_features))
    locked && push!(args, "--locked")
    append!(args, _cargo_network_args(env))
    return args
end

"""
    lockfile_dir() -> String

The directory of the persisted `Cargo.lock` files (`<cache dir>/lockfiles`),
created on demand. Lockfiles are *inputs* of a build, not outputs, so
`clear_cache` / `clear_cargo_cache` leave them alone: delete one to re-resolve
its dependency set (`lockfile_path`).
"""
function lockfile_dir()
    dir = joinpath(get_cache_dir(), "lockfiles")
    mkpath(dir)
    return dir
end

"""
    clear_lockfiles()

Remove every persisted `Cargo.lock` (`lockfile_dir`), so the next build of each
`// cargo-deps:` dependency set resolves it afresh. This is the one operation
that discards resolutions: `clear_cache` keeps them, because they are inputs of
a build and not compiled output (#256). To re-resolve a single set, delete
`lockfile_path(deps)` instead.
"""
function clear_lockfiles()
    dir = joinpath(get_cache_dir(), "lockfiles")
    isdir(dir) || return nothing
    for entry in readdir(dir; join = true)
        try
            rm(entry; force = true)
        catch e
            e isa Base.IOError || rethrow(e)
            @debug "Could not remove a lockfile" entry exception = e
        end
    end
    return nothing
end

"""
    lockfile_path(deps::Vector{DependencySpec}) -> String
    lockfile_path(code::AbstractString) -> String

Where RustCall keeps the `Cargo.lock` of a `// cargo-deps:` dependency set —
named by `artifact_key(cargo_lockfile_id(deps))`, so the same declared set on
any machine looks in the same place. The second form parses the dependency
comments of a block's source (`parse_dependencies_from_code`).

The file is written the first time the set is resolved (`cargo generate-lockfile`,
`ensure_cargo_lockfile!`) and replayed with `--locked` on every later build, on
this machine or another one that has the file. Commit it, copy it, or delete it
to resolve afresh; its content is part of every build's identity, so a changed
lockfile is a rebuild and never a stale cache hit (#256).
"""
lockfile_path(deps::Vector{DependencySpec}) =
    joinpath(lockfile_dir(), artifact_key(cargo_lockfile_id(deps)) * ".lock")
lockfile_path(code::AbstractString) = lockfile_path(parse_dependencies_from_code(String(code)))

"""
    ensure_cargo_lockfile!(project::CargoProject; env = nothing) -> Union{String, Nothing}

Give a generated project an authoritative `Cargo.lock` and return its content
digest — `nothing` for a project that declares no dependencies of its own
(`project.dependencies` empty, e.g. a `@rust_crate` wrapper whose manifest was
written by hand), which has no entry in the lockfile store.

When the store has a lockfile for the project's dependency set
(`lockfile_path`), it is copied in and nothing is resolved: the build that
follows is `--locked`, so it either builds exactly the graph the file pins or
fails. Otherwise `cargo generate-lockfile` resolves the set once — `--offline`
under `RUSTCALL_OFFLINE`, failing loudly when the local registry lacks
something — and the result is persisted for every later build of the same set
(#256). The generated project's root package is named from the dependency set
(`cargo_block_package`) for every block declaring it, which is what makes one
lockfile fit them all.

Two processes — or two machines sharing the store — that both find it empty
resolve independently, possibly from different registry snapshots. Publication
is therefore **no-clobber** (`_publish_lockfile!`): the first file to land is
the resolution of the set, and whoever loses discards its own, replays the
published file into its project and returns *that* digest — so both builds are
of one graph, which is the point of the store (#313 review).

Throws `CargoBuildError` with Cargo's own message when resolution fails.
"""
function ensure_cargo_lockfile!(project::CargoProject;
                                env::Union{Nothing, AbstractDict} = nothing)
    isempty(project.dependencies) && return nothing
    stored = lockfile_path(project.dependencies)
    target = joinpath(project.path, "Cargo.lock")
    # A stored resolution pins RustCall's release crates at the version they
    # had when it was resolved; a patch release moves that version without
    # moving the set's identity (#372), and `--locked` would reject the file
    # against the bumped manifests. The store's copy is brought up to date —
    # in place, under the store's claim — before it is replayed, so the file
    # the identity was computed from and the file that is built are one.
    _refresh_stored_lockfile!(stored, _rustcall_release_names_in(project.path))
    if isfile(stored) && _lockfile_names_root(stored, project.name)
        cp(stored, target; force = true)
        return _file_content_digest(target)
    end
    # Either no resolution yet, or a file that is not this set's resolution: it
    # does not name the project's root package (a stale scheme, a hand-edited
    # file), and `--locked` would reject it. Resolve afresh and publish over
    # it (`replace`), rather than fail every build of the set until someone
    # deletes the file by hand.
    replace_stale = isfile(stored)
    # One environment decides both the network flag and what Cargo runs under
    # (#481, #643): `--offline` follows the build's snapshot, not the live ENV.
    run_env = Dict{String, String}(env === nothing ? ENV : env)
    args = ["generate-lockfile"]
    append!(args, _cargo_network_args(run_env))
    cmd = setenv(`$(cargo()) $args`, run_env; dir = project.path)
    stderr_io = IOBuffer()
    ok = try
        success(pipeline(cmd; stdout = devnull, stderr = stderr_io))
    catch e
        throw(CargoBuildError("Unexpected error while resolving dependencies: $e", "",
                              project.path))
    end
    ok || throw(CargoBuildError(
        cargo_offline(run_env) ?
            "Cargo could not resolve the dependencies offline (RUSTCALL_OFFLINE is set and " *
            "the local registry cache does not hold them)" :
            "Cargo could not resolve the dependencies",
        String(take!(stderr_io)), project.path))
    isfile(target) || throw(CargoBuildError("cargo generate-lockfile produced no Cargo.lock",
                                            "", project.path))
    return _publish_lockfile!(stored, target; replace = replace_stale, root = project.name)
end

"""
    _refresh_release_versions!(lockfile; release_names = nothing) -> Symbol

Rewrite, in place, the `version` line of every source-less `[[package]]`
entry of `lockfile` that names one of RustCall's release crates the set
resolves by path — `release_names`, or read from the manifest beside the file
(`_rustcall_release_names_in`) — and every qualified reference
`"<name> <version>"` to one, to the version that crate's manifest carries
**now**. Nothing else in the file changes. Returns `:unchanged`, `:refreshed`,
or `:ambiguous` — the file untouched — when a name has more than one
source-less entry, since a same-named path package beside RustCall's crate
cannot be told from it by name (its caller re-resolves the set instead). This
is what lets a lockfile resolved under v0.4.0 replay `--locked` under v0.4.1:
the set's identity does not move on a patch release (#372), so the store keeps
serving the file, and the one thing in it a patch release rewrites is brought
up to date.
"""
function _refresh_release_versions!(lockfile::AbstractString; release_names = nothing)
    names = release_names === nothing ? _rustcall_release_names_in(dirname(lockfile)) :
            Set{String}(release_names)
    isempty(names) && return :unchanged
    versions = Dict{String, String}(n => v for n in names
                                    for v in (_rustcall_release_crate_version(n),) if v !== nothing)
    isempty(versions) && return :unchanged
    lines = split(read(lockfile, String), '\n'; keepempty = true)
    headers = [i for (i, line) in enumerate(lines) if startswith(lstrip(line), "[")]
    stale = Dict{String, Vector{Int}}()     # name => the version lines to rewrite
    renames = Dict{String, Pair{String, String}}()  # name => old version => current
    pathed = Dict{String, Int}()            # name => source-less entries seen
    for (k, start) in enumerate(headers)
        strip(lines[start]) == "[[package]]" || continue
        stop = k < length(headers) ? headers[k + 1] - 1 : length(lines)
        body = view(lines, start + 1:stop)
        name = _toml_line_value(body, "name")
        haskey(versions, name) && _toml_line_value(body, "source") === nothing || continue
        pathed[name] = get(pathed, name, 0) + 1
        for j in start + 1:stop
            _is_toml_key_line(lines[j], "version") || continue
            old = _toml_line_value((lines[j],), "version")
            old == versions[name] && continue
            push!(get!(stale, name, Int[]), j)
            renames[name] = old => versions[name]
        end
    end
    any(n -> get(pathed, n, 0) > 1, keys(stale)) && return :ambiguous
    changed = false
    for (name, js) in stale, j in js
        lines[j] = "version = \"$(versions[name])\""
        changed = true
    end
    # Only references to the *old* version of an entry rewritten above: a
    # same-named registry package at some other version keeps its qualified
    # reference, since it is another package (#372 review).
    for (j, line) in enumerate(lines)
        refreshed = _requalified_reference(line, renames)
        if refreshed != line
            lines[j] = refreshed
            changed = true
        end
    end
    changed || return :unchanged
    write(lockfile, join(lines, '\n'))
    return :refreshed
end

"""
    _refresh_stored_lockfile!(stored, release_names; wait = 10.0)

Bring the lockfile the store holds at `stored` up to date with the current
versions of the release crates in `release_names` (`_refresh_release_versions!`),
**in place and under the store's claim**, so every reader — the identity
computation and the replay alike — sees one file. A file whose refresh is
ambiguous is removed instead, and the set is resolved afresh by the next
`ensure_cargo_lockfile!`. Nothing to do for a set with no release crate, or no
stored file. When another process holds the claim (a resolution or a refresh
in flight) this waits up to `wait` seconds for it; a claim held longer than
that is a `CargoBuildError`, as in `_publish_lockfile!` — the file under it
cannot be trusted, and neither the identity nor a `--locked` build may proceed
on it (#372 review).
"""
function _refresh_stored_lockfile!(stored::AbstractString, release_names; wait::Real = 10.0)
    stored = String(stored)
    (isempty(release_names) || !isfile(stored)) && return nothing
    claim = stored * ".claim"
    deadline = time() + Float64(wait)
    while !_claim_lockfile!(claim)
        time() < deadline || throw(CargoBuildError(
            "Another RustCall process holds the claim on this dependency set's Cargo.lock " *
            "and did not release it within $(wait)s. If no other process is resolving it, " *
            "a previous one died holding the claim: delete `$(claim)` (or run " *
            "`RustCall.clear_lockfiles()`) and build again",
            "claim: $(claim)", dirname(stored)))
        sleep(0.05)
    end
    try
        isfile(stored) || return nothing
        tmp = stored * ".refresh-$(getpid())-$(rand(UInt32))"
        cp(stored, tmp; force = true)
        outcome = try
            _refresh_release_versions!(tmp; release_names)
        catch
            rm(tmp; force = true)
            rethrow()
        end
        if outcome === :refreshed
            mv(tmp, stored; force = true)
        else
            rm(tmp; force = true)
            outcome === :ambiguous && rm(stored; force = true)
        end
    finally
        rm(claim; force = true)
    end
    return nothing
end

# A lockfile reference line `"name old",` for a `name => (old => new)` in
# `renames` becomes `"name new",`; any other line — another version of the
# name, a registry package's — is returned as it is (two-word form only, as
# in `_unqualified_reference`).
function _requalified_reference(line::AbstractString, renames::AbstractDict)
    stripped = strip(line)
    startswith(stripped, "\"") || return line
    quoted = strip(rstrip(stripped, ','), '"')
    parts = split(quoted, ' ')
    length(parts) == 2 && haskey(renames, parts[1]) && first(renames[parts[1]]) == parts[2] || return line
    return replace(line, "\"$(quoted)\"" => "\"$(parts[1]) $(last(renames[parts[1]]))\""; count = 1)
end

# Whether the lockfile at `path` carries a `[[package]]` entry for `root` — the
# generated project's own package, which every lockfile Cargo writes for it
# names. A stored file that does not is not this project's resolution.
function _lockfile_names_root(path::AbstractString, root::AbstractString)
    needle = "name = \"$(root)\""
    return any(l -> strip(l) == needle, eachline(String(path)))
end

"""
    _publish_lockfile!(stored, target; wait = 10.0, replace = false,
                       root = nothing) -> String

Publish the lockfile a project just resolved (`target`) to the store (`stored`)
so that exactly one resolution wins, and return the digest of the file the
project ends up with.

The primitive is an exclusive create (`O_CREAT | O_EXCL`) of a claim file
beside the entry (`_claim_lockfile!`), which every filesystem makes atomic — a
rename guarded by an `isfile` check is not, and two first-time builders could
pass the check together. The process that creates the claim is the publisher:
it stages the content beside the entry and renames it into place (a whole file
or none) unless an entry is already there, then removes the claim. Every other
process is a loser: it waits up
to `wait` seconds for the published file to appear, discards its own
resolution, copies the published file into its project and returns *that*
digest — so every racer builds the published graph (#313 review).

A claim is never expired by age. Deciding that a publisher is dead from a
file's mtime against this process's clock is wrong across machines sharing the
store (their clocks need not agree), and a takeover of a *live* claim is
precisely the two-publisher race the claim exists to prevent. A claim that
outlives `wait` with nothing published behind it therefore fails loudly, naming
the file: if no other RustCall process is resolving the set, a previous one
died holding the claim — delete that file (or run `clear_lockfiles()`) and
build again. That failure is a `CargoBuildError`.

With `replace = true` the claim holder revalidates the stored file while it
holds the claim. It replaces the file only when it still does not name `root`;
otherwise it replays the now-fresh entry. A loser with a stale file waits for
the entry to name `root`, not merely for any file to exist (#322).
"""
function _publish_lockfile!(stored::AbstractString, target::AbstractString;
                            wait::Real = 10.0, replace::Bool = false,
                            root::Union{Nothing, AbstractString} = nothing)
    stored = String(stored)
    target = String(target)
    mkpath(dirname(stored))
    claim = stored * ".claim"
    if _claim_lockfile!(claim)
        try
            should_replace = replace &&
                             (root === nothing || !_lockfile_names_root(stored, root))
            if should_replace || !isfile(stored)
                tmp = stored * ".tmp-$(getpid())-$(rand(UInt32))"
                cp(target, tmp; force = true)
                # Only the claim holder renames, so this replaces nothing.
                mv(tmp, stored; force = true)
            end
        finally
            rm(claim; force = true)
        end
    else
        deadline = time() + Float64(wait)
        while (!isfile(stored) ||
               (root !== nothing && !_lockfile_names_root(stored, root))) &&
              time() < deadline
            sleep(0.05)
        end
        ready = root === nothing ? isfile(stored) :
                (isfile(stored) && _lockfile_names_root(stored, root))
        ready || throw(CargoBuildError(
            "Another RustCall process holds the claim on this dependency set's Cargo.lock " *
            "and published no matching resolution within $(wait)s. If no other process is resolving it, " *
            "a previous one died holding the claim: delete `$(claim)` (or run " *
            "`RustCall.clear_lockfiles()`) and build again",
            "claim: $(claim)", dirname(target)))
    end
    # Whoever published, the project builds the published file.
    cp(stored, target; force = true)
    return _file_content_digest(target)
end

# Exclusive create of `claim`: `true` when this call made it, `false` when it
# already existed. The one atomic no-clobber primitive every filesystem has.
function _claim_lockfile!(claim::AbstractString)
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL
    f = try
        Base.Filesystem.open(String(claim), flags, 0o644)
    catch e
        (e isa Base.IOError && e.code == Base.UV_EEXIST) && return false
        rethrow(e)
    end
    close(f)
    return true
end

"""
    build_cargo_project(project::CargoProject; release::Bool = true) -> String

Build a Cargo project and return the path to the compiled library.

# Arguments
- `project::CargoProject`: The Cargo project to build

# Keyword Arguments
- `release::Bool`: Build in release mode (default: true for better performance)
- `target_directory`: the `CARGO_TARGET_DIR` (default: the project's own
  `target/`); a `@rust_crate` build passes `crate_target_directory`.
- `working_directory`: where Cargo runs (default: the project). Another
  directory is passed with `--manifest-path`, so Cargo's configuration is the
  one that directory reaches.

# Returns
- `String`: Path to the compiled shared library

# Throws
- `CargoBuildError` if the build fails
"""
function build_cargo_project(project::CargoProject; release::Bool = true,
                             env::Union{Nothing, AbstractDict} = nothing,
                             policy::LoadPolicy = inline_cargo_policy(),
                             features::Vector{String} = String[],
                             default_features::Bool = true,
                             locked::Bool = false,
                             target_directory::AbstractString = joinpath(project.path, "target"),
                             working_directory::AbstractString = project.path)
    cargo_cmd = cargo()

    # The panic strategy is pinned twice: in the generated manifest and here,
    # in the environment Cargo runs under (#244). The manifest key already
    # beats an inherited `CARGO_PROFILE_RELEASE_PANIC`, but a *dependency*
    # resolved from a workspace, or a future Cargo that reads the variable
    # differently, should not be able to turn unwinding off — the generated
    # `catch_unwind` boundary can only catch a panic that unwinds. Setting it
    # explicitly makes the intent part of the invocation rather than a property
    # of whatever the Julia process inherited.
    build_env = _cargo_panic_env(policy, env, release)

    # The output goes where `get_built_library_path` looks, whatever the
    # process inherited: an ambient `CARGO_TARGET_DIR`, or a `[build]
    # target-dir` in a `.cargo/config.toml` Cargo discovers above the project
    # (a PyO3 wrapper runs from its target crate's directory and sees that
    # crate's config), would otherwise send a successful build somewhere this function
    # never checks and report "Library not found after build" (#307 review).
    # The environment variable outranks the config key, and the target
    # directory is not part of the artifact (`_is_cargo_env_key`).
    build_env = Dict{String, String}(build_env === nothing ? ENV : build_env)
    build_env["CARGO_TARGET_DIR"] = abspath(target_directory)
    # `--offline` from the environment the build runs under, not from `ENV`
    # read at another moment (#481).
    build_args = _cargo_build_args(release, features, default_features; locked = locked,
                                   env = build_env)
    # A project run from another directory is named by its manifest: Cargo
    # finds `.cargo/config.toml` (and a `rust-toolchain.toml`) by walking up
    # from its working directory, and `--manifest-path` does not move that
    # root. A PyO3 wrapper project lives under RustCall's cache but runs from
    # the target crate, so the crate's configuration applies to it (#486).
    if abspath(working_directory) != abspath(project.path)
        append!(build_args, ["--manifest-path", joinpath(abspath(project.path), "Cargo.toml")])
    end

    # Run cargo build — in the project directory through the command's own
    # `dir`, never a process-wide `cd`: the working directory is shared by every
    # task, so a `cd` here would move another task's relative paths for the
    # length of the build (#461).
    let
        try
            stderr_io = IOBuffer()
            stdout_io = IOBuffer()

            # A recorded Cargo environment (precompiled block reload) replaces
            # the inherited one so profile overrides and RUSTFLAGS match; the
            # pinned panic strategy and target directory are applied on top of
            # either.
            cmd = setenv(`$cargo_cmd $build_args`, build_env; dir = String(working_directory))
            proc = run(pipeline(cmd, stdout=stdout_io, stderr=stderr_io), wait=false)
            wait(proc)

            if !success(proc)
                stderr_str = String(take!(stderr_io))
                close(stderr_io)
                close(stdout_io)

                message = "Cargo build failed"
                if locked && occursin("lock file", stderr_str)
                    # The pinned resolution no longer fits the manifest: the
                    # persisted lockfile is the input to change (#256).
                    message *= ": the persisted Cargo.lock no longer matches this dependency " *
                               "set. Delete it to resolve afresh — `RustCall.lockfile_path(deps)` " *
                               "names the file, `RustCall.clear_lockfiles()` removes them all"
                end
                throw(CargoBuildError(
                    message,
                    stderr_str,
                    project.path
                ))
            end

            close(stderr_io)
            close(stdout_io)
        catch e
            if e isa CargoBuildError
                rethrow(e)
            end
            throw(CargoBuildError(
                "Unexpected error during Cargo build: $e",
                "",
                project.path
            ))
        end
    end

    # Get the built library path
    lib_path = get_built_library_path(project, release; target_directory = abspath(target_directory))

    if !isfile(lib_path)
        # On Windows, Cargo may generate library files without the "lib" prefix
        # Try alternative path without "lib" prefix
        if Sys.iswindows()
            lib_name = get_project_lib_name(project)
            # Remove "lib" prefix if present
            if startswith(lib_name, "lib")
                alt_lib_name = lib_name[4:end]  # Remove "lib" prefix
                target_dir = release ? "release" : "debug"
                alt_lib_path = joinpath(abspath(target_directory), target_dir, alt_lib_name)
                if isfile(alt_lib_path)
                    return alt_lib_path
                end
            end
        end

        throw(CargoBuildError(
            "Library not found after build",
            "Expected library at: $lib_path",
            project.path
        ))
    end

    lib_path
end

"""
    get_built_library_path(project::CargoProject, release::Bool) -> String

Get the path to the built library for a Cargo project.

# Arguments
- `project::CargoProject`: The Cargo project
- `release::Bool`: Whether release mode was used

# Returns
- `String`: Path to the shared library

# Note
The path follows Cargo's target directory structure:
- Release: target/release/libname.dylib (or .so, .dll)
- Debug: target/debug/libname.dylib
"""
function get_built_library_path(project::CargoProject, release::Bool;
                                target_directory::AbstractString = joinpath(project.path, "target"))
    target_dir = release ? "release" : "debug"
    lib_name = get_project_lib_name(project)

    joinpath(target_directory, target_dir, lib_name)
end

"""
    hash_dependencies(deps::Vector{DependencySpec}) -> String

Generate a hash of the dependency specifications for cache keying.

# Arguments
- `deps::Vector{DependencySpec}`: Dependencies to hash

# Returns
- `String`: Hex-encoded hash of the dependencies
"""
function hash_dependencies(deps::Vector{DependencySpec})
    # Sort dependencies by name for consistent hashing
    sorted_deps = sort(deps, by = d -> d.name)

    # Build a canonical string representation
    parts = String[]
    for dep in sorted_deps
        dep_str = dep.name
        if !isnothing(dep.version)
            dep_str *= ":$(dep.version)"
        end
        if !isempty(dep.features)
            dep_str *= ":[$(join(sort(dep.features), ","))]"
        end
        if !isnothing(dep.git)
            dep_str *= ":git=$(dep.git)"
        end
        if !isnothing(dep.path)
            dep_str *= ":path=$(dep.path)"
        end
        push!(parts, dep_str)
    end

    canonical = join(parts, ";")
    bytes2hex(sha256(canonical))
end

"""
    _check_cargo_profile(id::ArtifactId, release::Bool)

Refuse to build when the profile recorded in `id` is not the one being built.

The two must agree because `artifact_key(id)` is the *only* key of the build:
if they could disagree, the caller's lookup key and the artifact actually
produced would describe different things — the shape of #287. Better a loud
error than a cache that quietly holds the wrong binary.
"""
function _check_cargo_profile(id::ArtifactId, release::Bool)
    want = release ? "release" : "debug"
    recorded = nothing
    for (k, v) in id.codegen
        k == "profile" && (recorded = v)
    end
    recorded == want && return nothing
    throw(ArgumentError(
        "the ArtifactId records profile $(repr(recorded)) but the build was asked for " *
        "$(repr(want)). A Cargo block must have exactly one key for its lookup, its " *
        "build and its save (#278, #287); pass `release` to `_cargo_block_id` instead."))
end

"""
    build_cargo_project_cached(project::CargoProject, id::ArtifactId;
                               release = true, env = nothing) -> String

Build a Cargo project with caching support.

If a cached library exists for this artifact, returns its path. Otherwise builds
the project and caches the result.

# Arguments
- `project::CargoProject`: The Cargo project to build
- `id::ArtifactId`: the complete identity of what is being built — source,
  dependency set, build environment (including the effective Cargo
  configuration), build profile and toolchain. The cache key is `artifact_key`
  of exactly that record: this function never extends or re-derives it, so a
  Cargo block has one key for its lookup, its build and its save (#278, #287).

# Keyword Arguments
- `release::Bool`: Build in release mode (default: true)
- `env`: environment override for the `cargo` invocation

# Returns
- `String`: Path to the compiled shared library (may be cached)
"""
function build_cargo_project_cached(
    project::CargoProject,
    id::ArtifactId;
    release::Bool = true,
    env::Union{Nothing, AbstractDict} = nothing,
    locked::Bool = false
)
    # `id` is already the complete identity of this build — the caller computed
    # it once and looked the artifact up under it. Deriving a *richer* key here
    # is what #287 caught: the outer lookup then hit the pre-change binary while
    # the build cached under a key nothing would ever ask for again. So the key
    # is `artifact_key(id)` and nothing else, and a mismatched profile is an
    # error rather than a second key.
    _check_cargo_profile(id, release)
    cache_key = artifact_key(id)

    # Check cache
    cached_lib = get_cargo_cached_library(cache_key)
    if !isnothing(cached_lib) && isfile(cached_lib)
        @debug "Using cached Cargo library" cache_key=artifact_short_id(cache_key, 8) # short-id: label
        return cached_lib
    end

    # Build the project
    lib_path = build_cargo_project(project, release=release, env=env, locked=locked)

    # Cache the result
    try
        save_cargo_cached_library(cache_key, lib_path)
    catch e
        @warn "Failed to cache Cargo library: $e"
    end

    lib_path
end

"""
    get_cargo_cache_dir() -> String

Get the cache directory for Cargo-built libraries.
"""
function get_cargo_cache_dir()
    cache_base = get_cache_dir()  # Uses existing cache infrastructure
    cargo_cache = joinpath(cache_base, "cargo")
    mkpath(cargo_cache)
    cargo_cache
end

"""
    crate_target_directory(crate_path, flavour = :direct) -> String

The `CARGO_TARGET_DIR` of every Cargo command RustCall runs for a
`@rust_crate` crate, whichever flavour binds it (#445, #486). It is the one
place that decides where a crate's build output goes; no `@rust_crate` path
names a directory of its own.

| `flavour`       | who builds there                                                        | directory              |
|:----------------|:------------------------------------------------------------------------|:-----------------------|
| `:direct`       | a `cdylib` crate built as its own root (`build_crate_directly`), its cfg probe (`_crate_build_cfg_text`), and a hot reload's rebuild and rescan (`rebuild_crate`) | `<base>`               |
| `:pyo3_host`    | the extension module of `pyo3_host = true` (`build_pyo3_extension`)     | `<base>/pyo3-host`     |
| `:pyo3_wrapper` | a PyO3 crate's generated wrapper and the cfg / feature probes that describe it (`_build_pyo3_wrapper_project`, `_wrapper_probe_context`); their generated projects live under it too (`_wrapper_shaped_project`) | `<base>/pyo3-wrapper`  |

`<base>` is `<Cargo cache>/targets/<short name of crate_target_id(crate_path)>`
(`short_name_path`).
Never the crate's own `target/`: a package installed under a depot is
read-only, and a CI cache that carries RustCall's cache then carries these
builds as well. A hot reload rebuilds the direct build, so it shares that
directory and its compiled dependencies; so does the direct build's cfg probe,
so a build script sees one `OUT_DIR`. The PyO3 flavours get subdirectories of
their own because they build the crate under another root or another link
line, and two builds that write the same `target/<profile>/lib<name>.*` would
race between Cargo exiting and RustCall copying the file out. The generated
wrapper crate of a non-`cdylib`, non-PyO3 crate is a temporary project of its
own and builds in its own `target/`, not here.

One `<base>` per crate rather than one shared by all, because Cargo writes the
final library as `target/<profile>/lib<name>.*`, so two crates with the same
package name would overwrite each other's output. Every flavour lives under the
same `<base>`, so `cleanup_old_cache` ages and removes a crate's builds
together, by the stamp `_crate_target!` refreshes.

**The name is short, and verified.** Windows limits a path to 260 characters
(`MAX_PATH`; `link.exe` enforces it, whatever the system's long-path setting),
the cache root there is already about 100 of them, and Cargo nests
`<profile>/build/<package>-<hash>/build_script_build-<hash>.exe` below the
target directory. The full 64-hex `artifact_key` left no room: a `pyo3_host`
build of a crate depending on `target-lexicon` failed with `LNK1104` at 262
characters (#486). The directory is therefore named by the key's short name
(`short_name_path`, #504), and the full key is written inside it
(`CRATE_TARGET_KEY_FILE`) by the first `_crate_target!` and compared by every
later one (`claim_short_name!`). Isolation is still decided by the full key: two crates whose short
ids collide are refused with an error rather than sharing a directory, which
could have Cargo report the second as fresh and leave the first one's library
in place (#447 review).
"""
function crate_target_directory(crate_path::AbstractString, flavour::Symbol = :direct)
    # Inside the Cargo cache, so `clear_cargo_cache` / `get_cargo_cache_size`
    # cover it and `cleanup_old_cache` ages it (#447 review).
    # Short, for Windows' path limit; `_crate_target!` claims it for the full
    # key (`claim_short_name!`, #504).
    base = short_name_path(joinpath(get_cargo_cache_dir(), "targets"),
                           artifact_key(crate_target_id(crate_path)))
    flavour === :direct && return base
    flavour === :pyo3_host && return joinpath(base, "pyo3-host")
    flavour === :pyo3_wrapper && return joinpath(base, "pyo3-wrapper")
    throw(ArgumentError("unknown crate target flavour `$(flavour)`; expected :direct, " *
                        ":pyo3_host or :pyo3_wrapper"))
end

"""
    _crate_target!(crate_path, flavour = :direct) -> String

`crate_target_directory(crate_path, flavour)`, created, with the crate's
last-used stamp refreshed — what every build and probe calls before it runs
Cargo there. The stamp is the crate's `<base>` one whatever the flavour, since
`cleanup_old_cache` ages the whole `<base>`.
"""
function _crate_target!(crate_path::AbstractString, flavour::Symbol = :direct)
    base = crate_target_directory(crate_path)
    _claim_crate_target!(base, artifact_key(crate_target_id(crate_path)), crate_path)
    _mark_target_used!(base)
    dir = crate_target_directory(crate_path, flavour)
    mkpath(dir)
    return dir
end

"""
    CRATE_TARGET_KEY_FILE

The file in a crate's `<base>` target directory holding the full `artifact_key`
of the crate it belongs to; see `crate_target_directory`. It is the owner record
every persistent short-named directory carries, `SHORT_NAME_KEY_FILE` (#504).
"""
const CRATE_TARGET_KEY_FILE = SHORT_NAME_KEY_FILE

# Record `key` as the owner of `base`, or confirm it already is; a directory
# that another key owns is refused, never shared. The claim is the one every
# short-named location takes (`claim_short_name!`, #504): exclusive create of
# the owner record, then a comparison of the full key.
_claim_crate_target!(base::AbstractString, key::AbstractString,
                     crate_path::AbstractString; wait::Real = 10.0) =
    # `:clear`: a target directory holds only Cargo's output for RustCall's own
    # builds, which Cargo rebuilds, so an unrecorded one is emptied, not adopted.
    claim_short_name!(base, key; foreign = :clear, what = "crate `$(crate_path)`", wait = wait)

"""
    TARGET_LAST_USED_STAMP

The file in a `crate_target_directory` whose mtime records when RustCall last
built or probed there. `cleanup_old_cache` ages a target directory by it:
Cargo's own files are not rewritten by a no-op build, so they cannot say
whether a directory is still in use.
"""
const TARGET_LAST_USED_STAMP = ".rustcall-last-used"

function _mark_target_used!(dir::AbstractString)
    mkpath(dir)
    touch(joinpath(dir, TARGET_LAST_USED_STAMP))
    return String(dir)
end

"""
    get_cargo_cached_library(cache_key::String) -> Union{String, Nothing}

Get a cached Cargo library by cache key.

# Returns
- Path to cached library, or `nothing` if not found
"""
function get_cargo_cached_library(cache_key::String)
    cache_dir = get_cargo_cache_dir()
    lib_ext = get_library_extension()
    cached_path = joinpath(cache_dir, "$(cache_key)$(lib_ext)")

    if isfile(cached_path)
        return cached_path
    end

    nothing
end

"""
    save_cargo_cached_library(cache_key::String, lib_path::String)

Save a compiled library to the Cargo cache.

# Arguments
- `cache_key::String`: Cache key
- `lib_path::String`: Path to the compiled library
"""
function save_cargo_cached_library(cache_key::String, lib_path::String)
    cache_dir = get_cargo_cache_dir()
    lib_ext = get_library_extension()
    cached_path = joinpath(cache_dir, "$(cache_key)$(lib_ext)")

    # Published, never copied over an existing entry: a `cp(force = true)` here
    # left this path absent and then half-written, and a worker in another
    # process that had just looked the key up opened it in that window (#394).
    # See `_publish_cache_file`.
    published = _publish_cache_file(lib_path, cached_path)

    @debug "Cached Cargo library" cache_key=artifact_short_id(cache_key, 8) path=published.path published=published.published # short-id: label
    return published.path
end

"""
    get_cargo_cached_cfg(cache_key::String) -> Union{String, Nothing}

The `--print cfg` text the library cached under `cache_key` was probed with,
or `nothing` when that entry has none (it was written by an older RustCall, or
the probe had nothing to say).

The sidecar is keyed exactly as the library is, and written only next to a
library that was just built, so it is the configuration *that* binary was
compiled under. A cache hit rescans with it instead of probing the crate again,
which is what lets an identical crate at a new path — a git worktree, a copy —
skip the probe's full dependency build in a fresh target directory (#635).
"""
function get_cargo_cached_cfg(cache_key::String)
    path = _cargo_cached_cfg_path(cache_key)
    isfile(path) || return nothing
    text = read(path, String)
    return isempty(text) ? nothing : text
end

"""
    save_cargo_cached_cfg(cache_key::String, cfg_text::AbstractString)

Record `cfg_text` as the probe of the library cached under `cache_key`
(`get_cargo_cached_cfg`). Published like the library: an existing sidecar is
never overwritten.
"""
function save_cargo_cached_cfg(cache_key::String, cfg_text::AbstractString)
    isempty(cfg_text) && return nothing
    dst = _cargo_cached_cfg_path(cache_key)
    isfile(dst) && return dst
    staging = tempname(get_cargo_cache_dir())
    try
        write(staging, cfg_text)
        return _publish_cache_file(staging, dst).path
    finally
        rm(staging; force = true)
    end
end

_cargo_cached_cfg_path(cache_key::String) =
    joinpath(get_cargo_cache_dir(), "$(cache_key).cfg")

"""
    clear_cargo_cache()

Clear all cached Cargo-built libraries.
"""
function clear_cargo_cache()
    cache_dir = get_cargo_cache_dir()
    isdir(cache_dir) || return nothing
    # A cached cdylib that this session has loaded is mapped into the process,
    # and Windows will not delete a mapped file — `force = true` forgives a
    # missing file, not a locked one. Clearing the cache must not throw because
    # of that, exactly as `_clear_cache_unlocked` already tolerates it for the
    # rustc cache; whatever is still in use is simply left behind.
    try
        rm(cache_dir, recursive = true, force = true)
    catch e
        @debug "Could not fully clear the Cargo cache (files may be in use)" cache_dir exception = e
        for entry in readdir(cache_dir; join = true)
            try
                rm(entry, recursive = true, force = true)
            catch
            end
        end
    end
    mkpath(cache_dir)
    return nothing
end

"""
    get_cargo_cache_size() -> Int64

Get the total size of the Cargo cache in bytes.
"""
function get_cargo_cache_size()
    cache_dir = get_cargo_cache_dir()
    if !isdir(cache_dir)
        return Int64(0)
    end

    # The cached libraries and the per-crate target directories under
    # `targets/` (#447 review), walked the way `get_cache_size` walks.
    return _directory_size(cache_dir)
end
