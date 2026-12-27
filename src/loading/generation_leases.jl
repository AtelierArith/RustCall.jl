# Generation copy naming, stale-copy sweeping, and filesystem `.lease` locks.
# Included by src/loading/loadpolicy.jl into RustCall (#255, #309, #321).

"""
    RELOAD_GENERATION

A process-wide, monotonic counter for the paths RustCall opens.

Every freshly built library is copied to `<lib>.<generation>.<ext>` and *that*
copy is opened, so the image already mapped is never the file Cargo is about to
write. The counter is per **process** so a counter restarted with a new
`HotReloadState` cannot collide with a `.1.` file that is still mapped from an
earlier session.
"""
const RELOAD_GENERATION = Threads.Atomic{Int}(0)

"""
    next_reload_generation() -> Int

The next generation. Never repeats within a process.
"""
next_reload_generation() = Threads.atomic_add!(RELOAD_GENERATION, 1) + 1

"""
    generation_path(lib_path, generation) -> String

`libfoo.dylib` → `libfoo.3.dylib`, next to the original.

Living beside the original rather than in a temporary directory matters on
Windows: a DLL resolves its dependencies relative to its own location.

`generation` is an integer or a ready-made tag such as
`"rustcall.<host>.<pid>.<n>"` (`process_generation_path`).
"""
function generation_path(lib_path::AbstractString,
                         generation::Union{Integer, AbstractString})
    dir = dirname(lib_path)
    stem, ext = splitext(basename(lib_path))
    return joinpath(dir, "$(stem).$(generation)$(ext)")
end

"""
    GENERATION_COPY_MARKER

The word in a generation copy's name that says RustCall made it:
`libfoo.rustcall.<host>.<pid>.<generation>.dylib`.

The stale-copy sweep deletes files, so the shape it matches must be one
nothing else produces. `<stem>.<number>.<number><ext>` is not that — a
versioned or application-managed `libfoo.12345.2.dylib` beside `libfoo.dylib`
would be deleted the moment pid 12345 is absent. With the marker, only a file
RustCall itself named is ever a candidate.
"""
const GENERATION_COPY_MARKER = "rustcall"

"""
    GENERATION_COPY_HOST_LEN

Length of the host tag in a generation copy's name: hex characters of
`stable_content_hash(gethostname())`, truncated by `artifact_short_id`.
"""
const GENERATION_COPY_HOST_LEN = 12

"""
    _generation_copy_host() -> String

The host tag of this process's generation copies: a fixed-length hex prefix of
the digest of the host name.

A pid names a process only on the host that runs it. When the library sits on
a volume several hosts share — NFS, a bind mount into a container with its own
pid namespace — host B's process table says nothing about host A's pids, so
without this tag B could take A's still-running process for dead and delete
the copy A is between `cp` and `dlopen` of, and two hosts with the same pid
and counter could even pick one path. The sweep only ever considers copies
carrying this host's own tag. Computed per call rather than at precompile
time, so an image built on one machine does not carry that machine's name.
"""
function _generation_copy_host()
    name = try
        gethostname()
    catch
        ""
    end
    return artifact_short_id(stable_content_hash(name), GENERATION_COPY_HOST_LEN) # short-id: lease
end

"""
    GENERATION_COPY_INSTANCE_LEN

Length of the per-process instance token in a generation copy's name
(`_generation_copy_instance`): hex characters.
"""
const GENERATION_COPY_INSTANCE_LEN = 8

const _GENERATION_COPY_INSTANCE = _state_view(:generation_copy_instance, Ref(""))

"""
    _generation_copy_instance() -> String

A token that tells this process apart from every other process that may share
the library's volume — including one in **another pid namespace with the same
pid** (#321): a bind mount into two containers that also share the UTS
hostname gives both the same host tag and can give both the same pid and the
same `RELOAD_GENERATION`, so without it they would pick one copy path.

Drawn once per process at first use, from `/dev/urandom` where there is one
and otherwise from the clock, the pid and the host, and folded through
`stable_content_hash`; never computed at precompile time, so an image does
not carry the token of the process that built it.
"""
function _generation_copy_instance()
    token = _GENERATION_COPY_INSTANCE[]
    isempty(token) || return token
    entropy = try
        isfile("/dev/urandom") ? bytes2hex(read("/dev/urandom", 16)) : ""
    catch
        ""
    end
    seed = string(entropy, ':', time_ns(), ':', getpid(), ':', _generation_copy_host(),
                  ':', objectid(Ref(0)))
    fresh = artifact_short_id(stable_content_hash(seed), GENERATION_COPY_INSTANCE_LEN) # short-id: lease
    # StateView locks individual reads and writes. The final check and
    # publication must be one transaction, or two first callers can return
    # different tokens. Keep the file and host queries outside this lock.
    return lock(REGISTRY_LOCK) do
        current = _GENERATION_COPY_INSTANCE[]
        isempty(current) || return current
        _GENERATION_COPY_INSTANCE[] = fresh
        return fresh
    end
end

"""
    _generation_copy_name(stem, ext, host, pid, instance, generation) -> String

`<stem>.rustcall.<host>.<pid>.<instance>.<generation><ext>`: the one spelling
of a generation copy's file name, used by `process_generation_path` to make
one and by `_sweep_stale_generation_copies` to recognise one.
"""
_generation_copy_name(stem::AbstractString, ext::AbstractString, host::AbstractString,
                      pid::Integer, instance::AbstractString, generation::Integer) =
    "$(stem).$(GENERATION_COPY_MARKER).$(host).$(pid).$(instance).$(generation)$(ext)"

"""
    process_generation_path(lib_path, generation) -> String

`libfoo.dylib` → `libfoo.rustcall.<host>.<pid>.<instance>.<generation>.dylib`:
the copy name `loadable_library_copy` uses; `<host>` is
`_generation_copy_host()`, `<instance>` is `_generation_copy_instance()`.

`RELOAD_GENERATION` is per process, so two Julia processes that load the same
built library — two workers of a test run, two sessions using one crate — would
both pick `libfoo.1.dylib`. On Windows the second cannot overwrite the copy the
first has mapped, and a copy that fails would fall back to mapping Cargo's
output in place, which is the very failure the copy exists to prevent (#309).
With the process id in the name, the copies of two live processes on one host
never share a path; with the instance token, neither do two processes that
share the volume and the pid from different pid namespaces (#321). The
`rustcall` marker is what lets the stale-copy sweep recognise its own files
(`GENERATION_COPY_MARKER`).
"""
function process_generation_path(lib_path::AbstractString, generation::Integer)
    dir = dirname(lib_path)
    stem, ext = splitext(basename(lib_path))
    return joinpath(dir, _generation_copy_name(stem, ext, _generation_copy_host(), getpid(),
                                               _generation_copy_instance(), generation))
end

# ---------------------------------------------------------------------------
# Leases: who owns a generation copy, decided by the file system (#321)
# ---------------------------------------------------------------------------

"""
    GENERATION_LEASE_SUFFIX

Beside every generation copy `loadable_library_copy` makes sits
`<copy>.lease`, a file the owning process keeps **open and locked** for its
whole life. A pid proves nothing across pid namespaces — container B's
`kill(pid, 0)` says nothing about container A's process — but an advisory
lock on a shared volume is held by whichever process holds it, whatever
namespace it runs in, and is released by the kernel when that process ends,
cleanly or not. So the stale-copy sweep asks the lease, not the process
table: a copy whose lease it can lock has no owner and goes; one whose lease
is held stays. This is the shape of the lockfile claim of #256 / PR #313.
"""
const GENERATION_LEASE_SUFFIX = ".lease"

generation_lease_path(copy_path::AbstractString) = String(copy_path) * GENERATION_LEASE_SUFFIX

# The leases this process holds, kept open for its whole life: closing the
# stream would release the lock and let another process's sweep take the copy
# for abandoned while it is mapped here.
const _GENERATION_LEASES = _state_view(:generation_leases, IOStream[])

"""
    _try_lock_lease(io::IOStream) -> Union{Bool, Nothing}

Take an exclusive, non-blocking lock on the open lease `io`: `true` when
acquired, `false` when another open description holds it (`flock` reports
`EWOULDBLOCK`; `LockFileEx` reports `ERROR_LOCK_VIOLATION`), `nothing` when
the file system offers no locking at all — the sweep then falls back to the
process table, and the owner proceeds without a lease.

`flock` locks belong to the open file description, so a second `open` of the
same lease in the *same* process conflicts too, which is what lets a test
observe the lock; on Windows `LockFileEx` over the first byte does the same.
Both are released when the description is closed or the process ends.
"""
function _try_lock_lease(io::IOStream)
    if Sys.iswindows()
        LOCKFILE_EXCLUSIVE_LOCK = UInt32(0x2)
        LOCKFILE_FAIL_IMMEDIATELY = UInt32(0x1)
        ERROR_LOCK_VIOLATION = UInt32(33)
        ERROR_IO_PENDING = UInt32(997)
        # `_get_osfhandle` returns a `WindowsRawSocket`, a primitive type that
        # *is* the HANDLE; `cconvert` bitcasts it to `Ptr{Cvoid}`. (It has no
        # `.handle` field — that spelling never worked, and a project lease is
        # taken on every shaped project since #425, so it stopped being latent.)
        raw = Base.Libc._get_osfhandle(fd(io))
        handle = raw isa Ptr{Cvoid} ? raw : Base.cconvert(Ptr{Cvoid}, raw)::Ptr{Cvoid}
        overlapped = zeros(UInt8, 32)
        ok = ccall((:LockFileEx, "kernel32"), stdcall, Cint,
                   (Ptr{Cvoid}, UInt32, UInt32, UInt32, UInt32, Ptr{UInt8}),
                   handle, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, overlapped)
        ok != 0 && return true
        err = Libc.GetLastError()
        return (err == ERROR_LOCK_VIOLATION || err == ERROR_IO_PENDING) ? false : nothing
    end
    LOCK_EX = Cint(2)
    LOCK_NB = Cint(4)
    r = ccall(:flock, Cint, (Cint, Cint), fd(io), LOCK_EX | LOCK_NB)
    r == 0 && return true
    err = Libc.errno()
    return err == Libc.EAGAIN ? false : nothing   # EWOULDBLOCK == EAGAIN on every Unix Julia runs on
end

"""
    _acquire_generation_lease(copy_path) -> Union{IOStream, Symbol, Nothing}

Return the locked stream for `<copy>.lease`. The caller retains it only after
the copy succeeds. A `:busy` lease belongs to another process, so the caller
must pick another generation. Return `nothing` when locking is unavailable
and the caller can proceed using the process table (#321).

Windows is always `nothing`: it has no pid namespaces, so `_process_alive` sees
every process on the machine and the sweep's pid fallback is exact there. A
lease held for the life of the process is also a file an active lock keeps
`DeleteFile` from unlinking, which would refuse the test or rebuild that removes
a temp tree holding a live copy (EBUSY). The instance token already makes the
copy name unique, so nothing is lost.
"""
function _acquire_generation_lease(copy_path::AbstractString)
    Sys.iswindows() && return nothing
    io = try
        # Opening a busy lease must leave the holder's file intact.
        open(generation_lease_path(copy_path), "a")
    catch e
        @debug "No lease for $(copy_path): $(sprint(showerror, e))"
        return nothing
    end
    state = try
        _try_lock_lease(io)
    catch e
        @debug "Could not lock the lease of $(copy_path): $(sprint(showerror, e))"
        nothing
    end
    state === true && return io
    close(io)
    return state === false ? :busy : nothing
end

function _discard_generation_lease(io::IOStream, copy_path::AbstractString)
    path = generation_lease_path(copy_path)
    try
        # Remove only our own file, while still holding the lock. Another
        # process may have replaced the directory entry during the copy.
        Base.samefile(stat(io), lstat(path)) && rm(path)
    catch err
        @debug "Could not remove unused generation lease" path exception = err
    finally
        close(io)
    end
end

"""
    _lease_state(copy_path) -> Symbol

What the lease beside `copy_path` says about its owner, for the sweep:
`:held` (a process holds it — alive, wherever it runs), `:free` (the lease
exists and nobody holds it — the owner is gone), `:none` (no lease, or a file
system without locking — decide from the process table instead).
"""
function _lease_state(copy_path::AbstractString)
    lease = generation_lease_path(copy_path)
    isfile(lease) || return :none
    io = try
        # Read/write but non-creating: `flock(LOCK_EX)` is emulated with
        # byte-range locks on some network file systems and then needs a
        # writable descriptor, while `"r+"` still fails rather than recreates a
        # lease that just vanished (#437 review).
        open(lease, "r+")
    catch
        return :none
    end
    state = try
        _try_lock_lease(io)
    catch
        nothing
    end
    close(io)   # releases the probe lock at once, if it was taken
    state === true && return :free
    state === false && return :held
    return :none
end

"""
    _process_alive(pid) -> Bool

Whether a process with this id exists, for the stale-copy sweep.

On Unix `kill(pid, 0)` delivers nothing and reports `ESRCH` for a pid nobody
holds; any other answer (0, or `EPERM` for another user's process) counts as
alive. On Windows `OpenProcess` with `PROCESS_QUERY_LIMITED_INFORMATION`
fails with `ERROR_INVALID_PARAMETER` for a pid nobody holds, and an open
handle whose `GetExitCodeProcess` is `STILL_ACTIVE` is a running process;
anything else — access denied, a query that fails — counts as alive.

The answer matters on Windows too, not only the file system's refusal to
delete a mapped DLL: between a process's `cp` and its `dlopen` the copy is not
mapped yet, so a sweep in another process that treated every pid as dead
could delete it in that window. Errs on the side of "alive".
"""
function _process_alive(pid::Integer)
    if Sys.iswindows()
        PROCESS_QUERY_LIMITED_INFORMATION = UInt32(0x1000)
        ERROR_INVALID_PARAMETER = UInt32(87)
        STILL_ACTIVE = UInt32(259)
        h = ccall((:OpenProcess, "kernel32"), stdcall, Ptr{Cvoid},
                  (UInt32, Cint, UInt32), PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
        h == C_NULL && return Libc.GetLastError() != ERROR_INVALID_PARAMETER
        code = Ref{UInt32}(0)
        ok = ccall((:GetExitCodeProcess, "kernel32"), stdcall, Cint,
                   (Ptr{Cvoid}, Ref{UInt32}), h, code)
        ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), h)
        return ok == 0 || code[] == STILL_ACTIVE
    end
    r = ccall(:kill, Cint, (Cint, Cint), pid, 0)
    r == 0 && return true
    return Libc.errno() != Libc.ESRCH
end

"""
    _sweep_stale_generation_copies(built_path)

Remove the `<lib>.rustcall.<host>.<pid>.<instance>.<generation>.<ext>` copies
beside `built_path` that this host made and whose owner is gone, and their
leases.

A written bindings module makes one copy per process start, and nothing
removes it when that process exits — an image is retired, not closed, and on
Windows a mapped DLL cannot be deleted anyway — so an application that keeps
launching Julia would accumulate copies without bound (#309). The next process
to copy the same library sweeps first. Who is "gone" is decided by the copy's
**lease** (`GENERATION_LEASE_SUFFIX`, #321): a lease this sweep can lock has
no owner anywhere on the volume, in this pid namespace or another, and the
copy goes; a lease somebody holds means a live owner, whatever its pid looks
like from here, and the copy stays. Only when there is no lease to ask — a
copy made without one, or a file system without locking — does the process
table decide, as it did before #321. This process's own copies are never
candidates; a copy Windows still has mapped refuses the delete and is kept
for a later sweep. Only names carrying `GENERATION_COPY_MARKER` **and this
host's tag** are candidates: the pre-#309 `<lib>.<generation>.<ext>` shape
and anything else beside the library are not RustCall's to delete. The
v0.4.x shape without an instance token is still recognised, by pid, for one
release. Best effort: nothing here can fail the load.
"""
function _sweep_stale_generation_copies(built_path::AbstractString)
    dir = dirname(built_path)
    stem, ext = splitext(basename(built_path))
    prefix = stem * "." * GENERATION_COPY_MARKER * "." * _generation_copy_host() * "."
    me = getpid()
    mine = _generation_copy_instance()
    names = try
        readdir(dir)
    catch
        return nothing
    end
    isnum(p) = !isempty(p) && all(isdigit, p)
    ishex(p) = ncodeunits(p) == GENERATION_COPY_INSTANCE_LEN && all(c -> c in '0':'9' || c in 'a':'f', p)
    for name in names
        startswith(name, prefix) && endswith(name, ext) || continue
        ncodeunits(name) > ncodeunits(prefix) + ncodeunits(ext) || continue
        # Byte indices are safe here: `prefix` ends and `ext` begins with an
        # ASCII '.', so both cuts fall on character boundaries.
        tag = SubString(name, ncodeunits(prefix) + 1, ncodeunits(name) - ncodeunits(ext))
        parts = split(tag, '.')
        path = joinpath(dir, name)
        if length(parts) == 3 && isnum(parts[1]) && ishex(parts[2]) && isnum(parts[3])
            pid = tryparse(Int, parts[1])
            pid === nothing && continue
            pid == me && parts[2] == mine && continue
            state = _lease_state(path)
            if state === :held
                continue
            elseif state === :none
                # No lease to ask: the process table, as before #321. A pid
                # equal to this process's from another namespace stays, err on
                # the side of alive.
                (pid == me || _process_alive(pid)) && continue
            end
            _remove_generation_copy(path)
        elseif length(parts) == 2 && isnum(parts[1]) && isnum(parts[2])
            # The v0.4.x shape (no instance token, no lease): by pid, for one
            # release.
            pid = tryparse(Int, parts[1])
            pid === nothing && continue
            pid == me && continue
            _process_alive(pid) && continue
            _remove_generation_copy(path)
        end
    end
    return nothing
end

# Remove a copy and its lease; either may be refused (a mapped DLL on Windows)
# and is then left for a later sweep.
function _remove_generation_copy(path::AbstractString)
    try
        isdir(path) && return nothing
        rm(path)
    catch e
        @debug "Kept generation copy $(basename(path)): $(sprint(showerror, e))"
        return nothing
    end
    lease = generation_lease_path(path)
    isfile(lease) || return nothing
    try
        rm(lease)
    catch e
        @debug "Kept lease $(basename(lease)): $(sprint(showerror, e))"
    end
    return nothing
end

"""
    loadable_library_copy(built_path) -> String

A private copy of a freshly built library, for RustCall to open.

**RustCall never maps the file Cargo writes.** Cargo rewrites its output in
place on the next build, and on Windows it cannot: overwriting a mapped DLL
fails with `Access is denied (os error 5)`, so the *build* fails — the whole
crate becomes unbuildable for the rest of the session once anything has loaded
it. Everywhere else the failure is quieter and worse: `dlopen` of a path that is
already mapped hands back the **old** image, so a rebuild silently has no
effect while objects allocated by the old library start being freed by code
from the new one.

Copying to `<lib>.rustcall.<host>.<pid>.<instance>.<generation>.<ext>` and
opening that leaves Cargo's output untouched, and makes every load a
genuinely distinct file — across processes, pid namespaces and hosts too,
since the counter alone is per process (#255, #277, #309, #321).
Before copying, the copies whose owners no longer exist are swept
(`_sweep_stale_generation_copies`), so a library that is loaded by one
process after another keeps only the live processes' copies beside it; and
before copying, this process takes the copy's **lease** — `<copy>.lease`,
held open and locked until the process ends — so that no other process's
sweep, in this pid namespace or another, can take the copy for abandoned in
the window between the copy and its `dlopen`, or ever after (#321). The lease
is taken first: a sweep that sees the copy sees a held lease.

Returns the original path when the copy cannot be made, so a platform or a
filesystem that will not take one degrades to the previous behaviour rather
than failing the load.
"""
function loadable_library_copy(built_path::AbstractString)
    built = String(built_path)
    isfile(built) || return built
    _sweep_stale_generation_copies(built)
    # A busy lease reserves a name even before a copy appears. Check every
    # candidate, including the last one, and never overwrite an occupied name.
    for _ in 1:8
        copy_path = process_generation_path(built, next_reload_generation())
        try
            (ispath(copy_path) || islink(copy_path)) && continue
            _try_copy_generation(built, copy_path) && return copy_path
        catch e
            e isa InterruptException && rethrow()
            @debug "Could not copy $(built) for loading; opening it in place" exception = e
            return built
        end
    end
    @debug "All generation names were occupied; opening $(built) in place"
    return built
end

# Hold the lock from before the first byte is visible. Only a usable copy
# needs to keep a file descriptor for the rest of the process's life.
function _try_copy_generation(built, copy_path)
    lease = _acquire_generation_lease(copy_path)
    lease === :busy && return false
    try
        _copy_artifact_file(built, copy_path)
        lease === nothing || push!(_GENERATION_LEASES, lease)
    catch
        lease === nothing || _discard_generation_lease(lease, copy_path)
        rethrow()
    end
    return true
end
