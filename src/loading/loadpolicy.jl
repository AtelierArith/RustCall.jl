# Explicit load/compile policy object (issue #277).
#
# Before #277 every compile/load front door carried its own copy of four
# decisions:
#
#   1. the `dlopen` flag set (`RTLD_LOCAL` vs `RTLD_GLOBAL`)
#   2. the panic strategy of the produced artifact (`abort` vs `unwind`)
#      and what the generated `extern "C"` boundary does about it
#   3. whether the loaded handle is registered in `RUST_LIBRARIES`, under what
#      kind of key, whether an existing entry is replaced or kept, and whether
#      `CURRENT_LIB` moves
#   4. the finalizer / ownership policy of the types the artifact produces
#
# so the same user-visible construct behaved differently depending on which
# door it came through — an inline `rust"""` block was RTLD_LOCAL without
# `// cargo-deps:` and RTLD_GLOBAL with it (#250).  This file names those four
# decisions in one record, with one named constructor per front door.  Since
# Phase B2 every policy is `RTLD_LOCAL | RTLD_NOW`, and every door RustCall
# builds itself is pinned to `panic = "unwind"` behind a `catch_unwind`
# boundary (#244); only the user's own crate (`:crate_profile`) keeps its
# profile's strategy.
#
# Phase A was strictly additive.  Phase B (#277) makes this file the *only*
# place that opens, registers and unloads a compiled artifact: `load_artifact!`
# / `unload_artifact!` / `alias_artifact!` below own the `dlopen`, the
# `RUST_LIBRARIES` entry, the per-library symbol and return-type tables, the
# function-pointer cache and `CURRENT_LIB`, as one transaction under
# `REGISTRY_LOCK`.  Each named constructor records the policy of its own front
# door, so a change of policy is one edit in one place.
#
# Related issues: #244 (panic containment), #249 (finalizers), #250 (symbol
# visibility / unload), #252, #255 (a failed hot reload used to empty the registry),
# #269 (follow-up), #251 (registry consolidation).

include("policy_types.jl")

# ---------------------------------------------------------------------------
# The one load / unload / alias path (#277 Phase B).
#
# Every front door goes through the three functions below.  They own the
# `dlopen`, the `RUST_LIBRARIES` entry, its function-pointer cache, the
# per-library symbol and return-type tables, `CURRENT_LIB` and the liveness
# flag finalizers capture; a call site supplies only a `LoadPolicy`, a path and
# the metadata the artifact publishes.
# ---------------------------------------------------------------------------

"""
    LoadedArtifact

One loaded shared library, as returned by `load_artifact!`.

# Fields

- `name::String` — the `RUST_LIBRARIES` key the artifact is registered under
  (still meaningful for policies that register nowhere: it names the artifact
  in diagnostics).
- `handle::Ptr{Cvoid}` — the live `dlopen` handle. For an `:insert_only`
  policy that lost the race this is the *existing* handle, not the duplicate
  that was opened and immediately closed.
- `path::String` — the file that was opened.
- `policy::LoadPolicy` — the policy it was opened under.
- `alive::Ref{Bool}` — flipped to `false` by `unload_artifact!` and by a
  `:replace` registration that evicts this artifact. Objects produced by the
  artifact capture this `Ref` at construction so their finalizer can skip a
  call into a `dlclose`d image **without taking a lock or doing a lookup**
  (#249): a finalizer may run while the running thread holds `REGISTRY_LOCK`,
  so it must never take it.
- `installed::Bool` — whether *this* call put the handle in the registry.
  `false` for an `:insert_only` policy that lost the race and was handed the
  existing image, and for a helper/module-local policy that found its image
  already registered; a caller that must undo only what it itself installed
  (`release_generics`' revived-batch case, #397) reads this rather than
  guessing from the handle, which the loser shares with the winner.
- `assumed_unwind::Bool` — `must_assume_unwind` resolved against the
  environment the artifact was *built* under (`snapshot_env`), recorded at load
  time because the live `ENV` is not evidence about a cached artifact (#244).
"""
struct LoadedArtifact
    name::String
    handle::Ptr{Cvoid}
    path::String
    policy::LoadPolicy
    alive::Ref{Bool}
    assumed_unwind::Bool
    installed::Bool
    # Which generation of `name` this is. Anything resolved against `handle`
    # belongs to this generation and may be cached with it (#277).
    generation::Int
end

LoadedArtifact(name, handle, path, policy, alive, assumed_unwind) =
    LoadedArtifact(name, handle, path, policy, alive, assumed_unwind, true, 0)
LoadedArtifact(name, handle, path, policy, alive, assumed_unwind, generation::Int) =
    LoadedArtifact(name, handle, path, policy, alive, assumed_unwind, true, generation)

function Base.show(io::IO, a::LoadedArtifact)
    print(io, "LoadedArtifact(", a.name, " @ ", repr(a.handle),
          ", ", a.policy.name, a.alive[] ? "" : ", dead", ")")
end

"""
    ARTIFACT_ALIVE

`lib_name` → the liveness flag of the artifact currently registered under it.

The flag is a `Ref{Bool}` rather than a registry lookup on purpose: a finalizer
must be able to answer "is my library still loaded?" with a single load of a
captured `Ref`, taking no lock and touching no dictionary (#249).  Flipping the
flag is the *only* thing that makes an object produced by an unloaded library
inert; the object itself is unreachable from here by then.

Guarded by `REGISTRY_LOCK`.  An alias (`alias_artifact!`) shares the flag of
the artifact it aliases, so unloading either name retires both.
"""
const ARTIFACT_ALIVE = _state_view(:artifact_alive, Dict{String, Ref{Bool}}())

"""
    artifact_alive_ref(lib_name) -> Ref{Bool}

The liveness flag of `lib_name`, created (as `true`) when the library has none
yet — a library loaded before this session's first `load_artifact!`, or one
registered by a path that predates the loader.

Capture this once, at construction time, into any object whose finalizer calls
back into the library; never look it up from the finalizer.
"""
function artifact_alive_ref(lib_name::AbstractString)
    name = String(lib_name)
    lock(REGISTRY_LOCK) do
        get!(() -> Ref(true), ARTIFACT_ALIVE, name)
    end
end

"""
    ARTIFACT_GENERATIONS

`lib_name` → how many times an image has been installed under that name.

The number a snapshot carries. It is what makes "these values came from one
generation" checkable rather than merely intended: a `CallTarget`, an
`ArtifactGeneration` and a crate module's `CrateGeneration` all record it, so a
test — or a future assertion — can compare two snapshots instead of comparing
raw pointers, and the reload stress test can watch for a call that straddled a
swap.

Guarded by `REGISTRY_LOCK`.
"""
const ARTIFACT_GENERATIONS = _state_view(:artifact_generations, Dict{String, Int}())

"""
    ARTIFACT_IMAGE_PATHS

`lib_name` → the path the image registered under that name was opened from.

An `:insert_only` loser is handed the incumbent image without learning where it
came from, and for one caller that matters: a generic batch member must be
opened from the one copy the batch memo names (`_batch_copy_is_current`), and
the incumbent it lost to may be a retired image a stale reader revived from an
*older* copy and has not yet retired again (#397). The memo is current and so
is the image, yet it is not the fresh copy the memo names; this table is how
the publication can tell. Written with the registry row, dropped with it, and
shared by an alias. A name registered without a path (`adopt_artifact!`) has
no entry. Guarded by `REGISTRY_LOCK`.
"""
const ARTIFACT_IMAGE_PATHS = _state_view(:artifact_image_paths, Dict{String, String}())

# The path `name`'s registered image was opened from, or `nothing` when it was
# registered without one. Caller holds REGISTRY_LOCK.
registered_image_path(name::AbstractString) = get(ARTIFACT_IMAGE_PATHS, String(name), nothing)

# The generation being installed for `name`. Caller holds REGISTRY_LOCK.
function _next_artifact_generation!(name::String)
    generation = get(ARTIFACT_GENERATIONS, name, 0) + 1
    ARTIFACT_GENERATIONS[name] = generation
    return generation
end

"""
    artifact_generation(lib_name) -> Int

Which generation of `lib_name` is installed now; `0` if none ever was.
"""
function artifact_generation(lib_name::AbstractString)
    name = String(lib_name)
    lock(() -> get(ARTIFACT_GENERATIONS, name, 0), REGISTRY_LOCK)
end

include("crate_generation.jl")

"""
    RetiredImage

An image that has left the registry but is **still mapped**.

Carries what closing it later needs: the liveness flag its objects captured,
the names it was known by (for diagnostics and for
`unload_library(name; close = true)`) and how many owned opens it had.
"""
struct RetiredImage
    alive::Base.RefValue{Bool}
    names::Vector{String}
    # How many owned opens this image had when it was retired — the number of
    # `dlclose`s the retirement is responsible for, captured **then** rather
    # than read from the live counter later. A concurrent reopen of the same
    # path increments the live counter, and draining "until the counter says
    # zero" would close that reopen's reference too, unmapping an image the
    # program is using (#277).
    owned::Int
end

"""
    alive_ref_for_handle(handle, lib_name) -> Base.RefValue{Bool}

The liveness flag that belongs to **the image `handle` names**, not to whatever
is registered under `lib_name` now. Caller holds `REGISTRY_LOCK`.

This is what a cached pointer needs. `artifact_alive_ref(name)` answers "is the
library called `name` loaded?", and for a pointer resolved a while ago that is
the wrong question: if the library was replaced or unloaded in between, the
name's flag belongs to a *different* image — or, worse, `artifact_alive_ref`
invents a fresh `Ref(true)` for a name nothing is registered under, and an
object holding it believes itself live forever while its destructor points into
an image that has since been closed.

So the flag is found by handle: the registered one when `handle` is still what
`lib_name` resolves to, the retired image's own flag when it has been retired
(that flag is flipped when the image is finally closed, which is exactly when
the pointer stops being callable), and a permanently-false flag when the image
is neither — in which case the object goes inert and leaks rather than calling
into nothing.
"""
function alive_ref_for_handle(handle::Ptr{Cvoid}, lib_name::AbstractString)
    name = String(lib_name)
    entry = get(RUST_LIBRARIES, name, nothing)
    if entry !== nothing && entry[1] == handle
        return get!(() -> Ref(true), ARTIFACT_ALIVE, name)
    end
    retired = get(RETIRED_HANDLES, handle, nothing)
    retired === nothing || return retired.alive
    local_alive = get(HANDLE_ONLY_ALIVE, handle, nothing)
    local_alive === nothing || return local_alive
    return _state_read(DEAD_ARTIFACT, identity)
end

# Images loaded by helper/module-local policies still need a handle-owned
# flag, even though they have no RUST_LIBRARIES row.
const HANDLE_ONLY_ALIVE = _state_view(:handle_only_alive,
    Dict{Ptr{Cvoid}, Base.RefValue{Bool}}())

"""
    DEAD_ARTIFACT

A liveness flag that is `false` and stays `false`: the answer for a pointer
whose image is neither registered nor retired. Shared, because it is immutable
in practice — nothing ever flips it.
"""
const DEAD_ARTIFACT = _state_view(:dead_artifact, Ref(false))

"""
    RETIRED_HANDLES

Every image that has left the registry and is still mapped, keyed by **handle**.

An image leaves the registry two ways — a hot reload replaces it, or
`unload_library` drops it — and neither may close it. In both cases a task can
already hold a function pointer it read out of that image: the pointer was
resolved before the swap, and the call is in flight. Closing the image under it
is a use-after-`dlclose`, which is a segfault. RustCall has no per-call reader
pin that would make closing safe, and adding one would put two atomics on the
hot path of *every* FFI call to guard against something that happens at most
once per reload.

So a retired image stays mapped. Nothing new can enter it — the registry, the
metadata tables, the panic channels and the module mirrors all stop pointing at
it — and the calls already inside finish normally. **Its liveness flag stays
`true`**, so an object allocated by that image still runs its destructor, which
lives in that image and is still mapped: the allocator contract holds by
construction (#249). Only closing the image flips the flag, and only then do
its objects become inert.

Keyed by handle rather than by library name so a record cannot be lost when the
name goes: `unload_library(name)` removes the name, and the image it retired
must remain reclaimable afterwards.

Reclaiming is explicit — `unload_library(name; close = true)`,
`unload_all_libraries(; close = true)` — and is the caller stating that no call
into those images is in flight. A REPL session editing Rust in a loop never
needs it; a long-running process or a test harness does.

Guarded by `REGISTRY_LOCK`.
"""
const RETIRED_HANDLES = _state_view(:retired_handles, Dict{Ptr{Cvoid}, RetiredImage}())

"""
    retired_handles() -> Vector{Ptr{Cvoid}}
    retired_handles(lib_name) -> Vector{Ptr{Cvoid}}

The images that have left the registry and are still mapped: all of them, or
those that were known by `lib_name`.
"""
retired_handles() = lock(() -> collect(keys(RETIRED_HANDLES)), REGISTRY_LOCK)

function retired_handles(lib_name::AbstractString)
    name = String(lib_name)
    lock(REGISTRY_LOCK) do
        [h for (h, r) in RETIRED_HANDLES if name in r.names]
    end
end

# Record an image that has left the registry. Its liveness flag stays as it is
# — `true` — because the image is still mapped and its objects must still be
# able to free through it. Caller holds REGISTRY_LOCK.
function _record_retired!(handle::Ptr{Cvoid}, names::Vector{String},
                          alive::Union{Nothing, Base.RefValue{Bool}})
    handle == C_NULL && return nothing
    # Still live under some name (an alias that was not part of this removal):
    # it has not left the registry at all.
    isempty(library_names_for_handle(handle)) || return nothing
    existing = get(RETIRED_HANDLES, handle, nothing)
    # One handle can back several generations over a session — the same file
    # loaded, unloaded and loaded again is the same image, and `dlopen`
    # refcounts it. The record must therefore carry the flag of the generation
    # being retired *now*: keeping an older one would flip the wrong flag when
    # the image is finally closed, leaving live objects believing their library
    # is still there.
    merged = existing === nothing ? copy(names) : existing.names
    if existing !== nothing
        for n in names
            n in merged || push!(merged, n)
        end
    end
    RETIRED_HANDLES[handle] =
        RetiredImage(alive === nothing ?
                         (existing === nothing ? Ref(true) : existing.alive) : alive,
                     merged, get(OWNED_HANDLES, handle, 0))
    return nothing
end

"""
    close_retired_handles!(handles = retired_handles()) -> Int

Release retired images and return how many records were released.

**The caller guarantees that no call into them is in flight.** Each image's
liveness flag is flipped to `false` first, so an object that outlives it
becomes inert instead of calling into what is about to be unmapped, and then
the image is closed — once, through `close_artifact_handle!`.

An image RustCall did not open is released from the bookkeeping but not
closed: closing it belongs to whoever opened it (`OWNED_HANDLES`).
"""
function close_retired_handles!(handles = retired_handles())
    return _close_retired_images!(Pair{Ptr{Cvoid}, Any}[handle => nothing for handle in handles])
end

"""
    close_retired_images!(images) -> Int

Close retired images **by identity**: `handle => alive` pairs, each closed only
while the retired record under `handle` still carries that liveness flag. A
handle is a pointer value the loader can hand out again once the image is
unmapped, so a caller that decided *which* image may go — and asserted
quiescence for that one — must not close whatever retirement the value names
by the time it acts; the flag is one per mapped image and names it exactly
(#397 review). Returns how many were closed.
"""
close_retired_images!(images) =
    _close_retired_images!(Pair{Ptr{Cvoid}, Any}[handle => alive for (handle, alive) in images])

# `expected === nothing` closes whatever retirement the handle names; a flag
# closes only the image carrying it.
function _close_retired_images!(selected::Vector{Pair{Ptr{Cvoid}, Any}})
    records = lock(REGISTRY_LOCK) do
        found = Pair{Ptr{Cvoid}, RetiredImage}[]
        for (handle, expected) in selected
            record = get(RETIRED_HANDLES, handle, nothing)
            record === nothing && continue
            expected === nothing || record.alive === expected || continue
            # Flip under the lock, before the close: an object finalized in
            # between must see `false`, not a handle that is about to go.
            record.alive[] = false
            _forget_generic_image!(record.alive)
            delete!(RETIRED_HANDLES, handle)
            push!(found, handle => record)
        end
        found
    end
    for (handle, record) in records
        # Close once per owned open **this retirement owned**. One image loaded
        # under two names owes two closes, and closing once left the last
        # loader reference unreclaimable. Draining the *live* counter instead
        # would go too far the other way: a task reopening the same path while
        # this loop runs increments that counter, and closing its reference
        # would unmap an image it is about to call (#277).
        for _ in 1:record.owned
            close_artifact_handle!(handle) || break
        end
    end
    return length(records)
end

"""
    artifact_handle_is_owned(handle) -> Bool

Whether RustCall opened this image and may close it.
"""
artifact_handle_is_owned(handle::Ptr{Cvoid}) =
    lock(() -> get(OWNED_HANDLES, handle, 0) > 0, REGISTRY_LOCK)

"""
    artifact_handle_open_count(handle) -> Int

How many times RustCall opened this image and has not yet closed it. `dlopen`
refcounts, so this is how many `dlclose`s the package still owes.
"""
artifact_handle_open_count(handle::Ptr{Cvoid}) =
    lock(() -> get(OWNED_HANDLES, handle, 0), REGISTRY_LOCK)

"""
    DLCLOSE_COUNT

How many `dlclose` calls this session has made, process-wide.

One image can be closed more than once: `dlopen` refcounts, so an image loaded
under two names owes two closes, and this counts each of them.

Closing an image twice is not an error the loader can detect after the fact —
the second `dlclose` decrements a refcount that belongs to someone else, or
unmaps code another name is still pointing at — so the invariant "one open, one
close" is asserted by counting rather than by hoping. `close_artifact_handle!`
is the only place that closes, and `test/test_loadpolicy.jl` reads this
counter to check that unloading a library with an alias closes it once.
"""
const DLCLOSE_COUNT = Threads.Atomic{Int}(0)

include("generation_leases.jl")

"""
    OWNED_HANDLES

The handles RustCall itself opened, and is therefore allowed to close.

`load_artifact!` opens an image and records it here. `adopt_artifact!` does
not: it is handed a handle that somebody else opened — a caller that resolved
one its own way, a test registering a value that was never a real image — and
closing that would be closing something RustCall does not own. On glibc a
`dlclose` of a stale or foreign handle segfaults inside `_dl_close` rather than
returning an error, so "do not close what you did not open" is not a nicety.

It is a **count**, not a set. `dlopen` refcounts: opening the same path twice
returns the same handle and needs two `dlclose`s. A set collapsed those into
one entry, so closing the losing duplicate of an `:insert_only` race deleted
the only record and the winner could then never be closed — the image stayed
mapped forever. One increment per `dlopen` this package performs, one
decrement per close, so the process closes exactly as many times as it opened.

The count is also what makes closing safe under a race: `close_artifact_handle!`
decrements in the same locked step that decides whether to close, so two callers
cannot both decide to perform the last close.

Guarded by `REGISTRY_LOCK`.
"""
const OWNED_HANDLES = _state_view(:owned_handles, Dict{Ptr{Cvoid}, Int}())

"""
    QUIET_PANIC_INSTALL_SYMBOL
    QUIET_PANIC_UNINSTALL_SYMBOL

The two symbols an artifact whose source RustCall generated in full exports for
its quiet panic hook (#304). They are spelled in
`rustcall_julia_core::codegen::{INSTALL,UNINSTALL}_PANIC_HOOK_SYMBOL`; a mismatch
would show up as the hook never being installed, which
`test/test_panic_hook.jl` asserts against.
"""
const QUIET_PANIC_INSTALL_SYMBOL = :__rustcall_install_panic_hook
const QUIET_PANIC_UNINSTALL_SYMBOL = :__rustcall_uninstall_panic_hook

"""
    QUIET_HOOK_LOCK

Serialises the quiet panic hook's lifecycle for one process (#304).

Two transitions must not interleave: *record a loader reference, then install*
(`load_artifact!`) and *confirm no reference is left, then uninstall*
(`close_artifact_handle!`). Without this lock a `dlopen` of a still-mapped path
could record its reference and call the installer — a no-op, because the hook is
still marked live — in the window between the other task's zero-count check and
its uninstall, leaving a live image with no hook and nothing to restore it
(#388 review).

**Lock ordering: this lock is taken *before* `REGISTRY_LOCK`, never after.**
Only the two paths above take it, and the only foreign code called under it is
the artifact's own installer/uninstaller — a thread-local read and a
`set_hook`/`take_hook`, with no allocation of ours and no call back into Julia.
`REGISTRY_LOCK` is never held across that call.
"""
const QUIET_HOOK_LOCK = ReentrantLock()

"""
    prefer_dynamic_flag(flags) -> Bool

Whether one `rustc` flag string asks for a shared `std`.

Tokenised rather than searched for a substring, so `-C prefer-dynamic`,
`-Cprefer-dynamic`, `--codegen prefer-dynamic` and the `\x1f`-separated
`CARGO_ENCODED_RUSTFLAGS` form all count, and `-C prefer-dynamic=no` — which
asks for the opposite — does not.
"""
function prefer_dynamic_flag(flags::AbstractString)
    for raw in eachsplit(flags, r"[\s\x1f]+")
        token = String(raw)
        for prefix in ("--codegen=", "--codegen", "-C=", "-C")
            if startswith(token, prefix) && length(token) > length(prefix)
                token = token[(length(prefix) + 1):end]
                break
            end
        end
        startswith(token, "prefer-dynamic") || continue
        value = token[(length("prefer-dynamic") + 1):end]
        isempty(value) && return true
        startswith(value, "=") || continue
        # `-C prefer-dynamic=no` is the default spelled out.
        lowercase(value[2:end]) in ("no", "n", "off", "false", "0") || return true
    end
    return false
end

"""
    effective_rustflags(env) -> Vector{String}

The flag strings Cargo would actually hand `rustc`, given `env`.

Cargo takes rustflags from **one** source, not their union, in this order:
`CARGO_ENCODED_RUSTFLAGS`, `RUSTFLAGS`, the per-target
`CARGO_TARGET_<TRIPLE>_RUSTFLAGS` (`target.<triple>.rustflags`), and
`CARGO_BUILD_RUSTFLAGS` (`build.rustflags`). *Set* is what counts, not
non-empty: an empty `RUSTFLAGS` deliberately suppresses what a Cargo
configuration would otherwise contribute, which is why
`ARTIFACT_ENV_ABSENT` keeps "absent" and "set to empty" apart at all
(`src/artifacts/artifact_id.jl`).

Every per-target variable at that level is returned rather than the one for the
triple being built, which is not known here: erring towards finding a flag errs
towards *not* installing a hook (#388 review).
"""
function effective_rustflags(env)
    for name in ("CARGO_ENCODED_RUSTFLAGS", "RUSTFLAGS")
        haskey(env, name) && return String[String(env[name])]
    end
    per_target = String[String(value) for (name, value) in env
                        if startswith(uppercase(String(name)), "CARGO_TARGET_") &&
                           endswith(uppercase(String(name)), "_RUSTFLAGS")]
    isempty(per_target) || return per_target
    haskey(env, "CARGO_BUILD_RUSTFLAGS") &&
        return String[String(env["CARGO_BUILD_RUSTFLAGS"])]
    return String[]
end

"""
    prefer_dynamic_build(; env = ENV) -> Bool
    prefer_dynamic_build(snapshot_env) -> Bool

Whether the build `env` asks `rustc` for a **shared** `std`
(`-C prefer-dynamic`).

It decides whether the quiet hook may be installed at all. With the default
static `std` every image owns its own hook registry, so one image's hook is
another image's business only if the registry is shared — and with
`prefer-dynamic` it is: the hook installed from a `cdylib` is reachable, and
droppable, from any other image in the process (#302 review, #304).

`snapshot_env` is the environment the artifact was **built** under, recorded at
macro-expansion time and replayed by the Cargo build (#272); it is what
`load_artifact!` passes, exactly as `effective_panic_strategy` takes it. Falling
back to the live `ENV` is right for the direct-`rustc` doors, which build in this
process.

Which variable decides is `effective_rustflags`, following Cargo's own
precedence. A `prefer-dynamic` that reaches `rustc` from a place no environment
variable mirrors — `build.rustflags` written in a Cargo configuration *file*,
which RustCall reads nowhere — is invisible here; what that costs is described in
`docs/src/panics.md`, and it is not memory safety: `close_artifact_handle!`
removes the hook before the image is unmapped either way.
"""
function prefer_dynamic_build(; env = ENV)
    return any(prefer_dynamic_flag, effective_rustflags(env))
end

prefer_dynamic_build(snapshot_env::Union{AbstractDict, AbstractString}) =
    prefer_dynamic_build(; env = _as_env(snapshot_env))

"""
    quiet_panic_hooks_enabled() -> Bool

Whether RustCall may install quiet panic hooks in this process.

`RUSTCALL_PANIC_HOOK=default` turns them off — the escape hatch for the one
thing the hook costs: a panic *inside* a generated artifact but *outside* any
wrapper boundary, on a thread the artifact's own code spawned, is printed by the
hook RustCall replaced, and if that hook is gone so is the message. It is also
off under `prefer_dynamic_build`.
"""
function quiet_panic_hooks_enabled(; env = ENV)
    setting = lowercase(strip(get(ENV, "RUSTCALL_PANIC_HOOK", "")))
    setting in ("default", "off", "0", "false") && return false
    return !prefer_dynamic_build(; env = env)
end

quiet_panic_hooks_enabled(snapshot_env::Union{AbstractDict, AbstractString}) =
    quiet_panic_hooks_enabled(; env = _as_env(snapshot_env))

"""
    install_quiet_panic_hook!(handle; snapshot_env = nothing) -> Bool

Install the artifact's quiet panic hook, and say whether it was installed.

Called by `load_artifact!` right after `dlopen` and after the loader reference is
recorded, before any wrapper of the image can run. That timing is the design: the
installer is called by the loader rather than lazily by the first wrapper call, so
two first calls to two wrappers cannot race to install it — the defect that sank
the per-wrapper attempt in #302.

**The image decides, not the policy.** `__rustcall_install_panic_hook` is
exported exactly when the image carries the quiet-panic state: a file RustCall
writes whole (inline blocks, generics) defines it at its root, and a
`#[julia]` crate — hand-written, or the generated `@rust_crate` wrapper crate —
gets it from the `rustcall_julia_macros` rlib it links, as long as some
generated wrapper references that crate. Asking the image therefore cannot be
wrong, and no door can forget to opt in. A `LoadPolicy` flag was tried first and
was exactly that mistake: every `@rust_crate` module loads with
`crate_direct_policy()`, the generated PyO3 wrapper crate included, so the flag
silently excluded wrapper flavours that do carry a hook (#388 review). The doors
are listed in `docs/src/panics.md` for readers; nothing branches on the list.

Returns `false` — silently, it is not an error — when hooks are disabled for this
process, or when the image exports no installer (a crate with no `#[julia]`
wrapper, the hand-written helper library, or an artifact built by RustCall
≤ v0.3.4).
"""
function install_quiet_panic_hook!(handle::Ptr{Cvoid}; snapshot_env = nothing)
    handle == C_NULL && return false
    enabled = snapshot_env === nothing ? quiet_panic_hooks_enabled() :
              quiet_panic_hooks_enabled(snapshot_env)
    enabled || return false
    install = Libdl.dlsym(handle, QUIET_PANIC_INSTALL_SYMBOL; throw_error = false)
    (install === nothing || install == C_NULL) && return false
    ccall(install, Cvoid, ())
    Threads.atomic_add!(QUIET_PANIC_HOOK_INSTALLS, 1)
    return true
end

"""
    uninstall_quiet_panic_hook!(handle) -> Bool

Remove the artifact's quiet panic hook before its code is unmapped, and say
whether it was removed.

Called by `close_artifact_handle!`, the one place an image is closed, so the
closure leaves std's registry before the memory it lives in does. Asking the
image rather than the policy is deliberate: closing goes through one handle-only
path, and the exported symbol is a more reliable question than a policy the
caller would have to carry along. The generated uninstaller is a no-op when that
image never installed anything.
"""
function uninstall_quiet_panic_hook!(handle::Ptr{Cvoid})
    handle == C_NULL && return false
    uninstall = Libdl.dlsym(handle, QUIET_PANIC_UNINSTALL_SYMBOL; throw_error = false)
    (uninstall === nothing || uninstall == C_NULL) && return false
    ccall(uninstall, Cvoid, ())
    Threads.atomic_add!(QUIET_PANIC_HOOK_REMOVALS, 1)
    return true
end

"""
    QUIET_PANIC_HOOK_INSTALLS
    QUIET_PANIC_HOOK_REMOVALS

How many times this process called an artifact's quiet-hook installer and
uninstaller (#304). Counters, not registries: a test asserts that closing an
artifact removed its hook without having to reach into the image.

`INSTALLS` counts *calls*, and the generated installer is guarded by a mutex
over an "installed" flag (not a `Once`, so it can install again after an
uninstall), so loading one image twice calls it twice and installs once. Calling it on every
load rather than only on the reference that opened the image is deliberate: two
tasks racing on one path would otherwise let the loser call a wrapper before the
winner had installed anything. `REMOVALS` counts only the last reference, because
that is the close that unmaps.
"""
const QUIET_PANIC_HOOK_INSTALLS = Threads.Atomic{Int}(0)
const QUIET_PANIC_HOOK_REMOVALS = Threads.Atomic{Int}(0)

"""
    close_artifact_handle!(handle) -> Bool

Close an image RustCall opened, once. The single close point of the package.

Returns whether this call was the one that closed it: `false` for a handle
RustCall does not own (`OWNED_HANDLES`) and for one that has already been
closed.
"""
function close_artifact_handle!(handle::Ptr{Cvoid})
    handle == C_NULL && return false
    # Ownership is checked and *given up* in one locked step, so a handle can
    # be closed at most once however many callers race to close it.
    # `owned` says this call may close; `final` says it is releasing the last
    # reference RustCall holds, which is the only close that unmaps the image.
    owned, final = lock(REGISTRY_LOCK) do
        remaining = get(OWNED_HANDLES, handle, 0)
        remaining == 0 && return (false, false)
        remaining == 1 ? delete!(OWNED_HANDLES, handle) :
                         (OWNED_HANDLES[handle] = remaining - 1)
        if remaining == 1
            alive = get(HANDLE_ONLY_ALIVE, handle, nothing)
            delete!(HANDLE_ONLY_ALIVE, handle)
            if alive !== nothing
                alive[] = false
                _forget_generic_image!(alive)
            end
        end
        return (true, remaining == 1)
    end
    owned || return false
    # Only on the last reference, and only if it is *still* the last: the panic
    # hook is a closure living in the image, and std's registry must not keep
    # pointing at it once the code is unmapped (#304), but an image that keeps a
    # reference stays mapped and in use. The count is re-read here because a
    # `dlopen` of the same path can land between the decision above and this
    # point, receive this same still-mapped handle and record a reference of its
    # own. The check runs under `QUIET_HOOK_LOCK`, which `load_artifact!` holds
    # across *its* record-then-install, so such a reopen either records before
    # this check — and keeps its hook, because the check then sees it — or
    # installs after the uninstall, which works because install and uninstall are
    # repeatable on the Rust side. What the lock rules out is the reopen
    # finishing a no-op install in between (#388 review).
    if final
        lock(QUIET_HOOK_LOCK) do
            lock(() -> get(OWNED_HANDLES, handle, 0) == 0, REGISTRY_LOCK) &&
                uninstall_quiet_panic_hook!(handle)
        end
    end
    Threads.atomic_add!(DLCLOSE_COUNT, 1)
    Libdl.dlclose(handle)
    return true
end

"""
    library_names_for_handle(handle) -> Vector{String}

Every `RUST_LIBRARIES` name that resolves to `handle`.

One handle legitimately sits under two names (`alias_artifact!`), and both are
the *same* loaded image: unloading either one must therefore remove both and
close once. Removing one and leaving the other behind leaves a name pointing at
code that is about to be unmapped, and closing per name closes an image the
process opened once.

The caller must hold `REGISTRY_LOCK`.
"""
function library_names_for_handle(handle::Ptr{Cvoid})
    names = String[]
    handle == C_NULL && return names
    for (name, (other, _)) in RUST_LIBRARIES
        other == handle && push!(names, name)
    end
    return names
end

"""
    registered_alive_for_handle(handle) -> Union{Base.RefValue{Bool}, Nothing}

The liveness flag already registered for the image `handle` names, under **any**
of its names, or `nothing` when it has none. Caller holds `REGISTRY_LOCK`.

The invariant this serves is *one image, one flag* (#291 item 4). A path can be
loaded under a second name while the first is still live — `dlopen` refcounts
and answers with the same handle — and minting a fresh flag for that second
registration would leave two flags describing one lifetime. `unload_artifact!`
retires the image with **one** of them; the other is dropped from
`ARTIFACT_ALIVE` and never flipped, so every object that captured it believes
itself live after `close = true` has unmapped the code its destructor calls
into. That is a use-after-free reachable without any hot reload: two
`load_artifact!` calls on one path under two names.
"""
function registered_alive_for_handle(handle::Ptr{Cvoid})
    handle == C_NULL && return nothing
    for name in library_names_for_handle(handle)
        ref = get(ARTIFACT_ALIVE, name, nothing)
        ref === nothing || return ref
    end
    return get(HANDLE_ONLY_ALIVE, handle, nothing)
end

"""
    load_artifact!(policy::LoadPolicy, path;
                   lib_name, symbols = (), return_types = (), eager = (),
                   snapshot_env = nothing,
                   set_current = policy.sets_current_lib) -> LoadedArtifact

Open `path` under `policy` and publish it, as one transaction.

`Libdl.dlopen` runs **outside** `REGISTRY_LOCK` — it executes arbitrary
initialisation code and is slow, and holding the global registry lock across it
would serialise every unrelated `@rust` call.  Everything else happens in a
single locked block, so no task can observe a half-registered library: the
handle, its fresh function-pointer cache (pre-filled from `eager`), the
name-to-symbol mappings (`symbols`, `name => exported symbol`, #279), the
return-type hints (`return_types`, `name => Type`) and `CURRENT_LIB` all become
visible together.  That is what closes the window in which a concurrent
`@rust f(...)` could find the library but not yet know that `f` is exported as
`rustcall_f`.

`policy.registration_mode` decides what happens when the key is taken:

- `:replace` evicts the previous entry.  The evicted image is **retired, not
  closed** (`RETIRED_HANDLES`): a call that started before the swap may still be
  running inside it.  It keeps its own liveness flag, `true`, so objects it
  allocated still free through it — their destructor lives in that image and
  that image is still mapped.  The new generation gets a flag of its own; flags
  are never reused across images.
- `:insert_only` keeps the existing entry, together with its accumulated
  function-pointer cache, and `dlclose`s the duplicate just opened.  Closing
  *that* one is safe because nobody ever saw it: it was opened moments ago by
  this call and lost the race, so no pointer was resolved from it.  Two tasks
  racing on the same path therefore agree on one handle (`src/macros/generics.jl`).

Policies that register nowhere (`:module_local`, `:helper_slot`, `:none`) still
get their `dlopen` from here — that is what makes the flag set one decision —
and come back as a `LoadedArtifact` with a liveness flag of their own.

`snapshot_env` is the environment the artifact was *built* under; it is used
only to resolve `assumed_unwind`.  Pass the captured snapshot for a cached or
reloaded artifact, never the live `ENV` (see `effective_panic_strategy`).

`preload` names shared libraries the image imports **by name** that the
platform's loader would not find on its own, each as a full path; they are
opened first (`preload_dependency!`), under the same flag set, and stay open for
the life of the process. This is how a PyO3 wrapper finds its `python3xy.dll`
on Windows, where there is no rpath and the interpreter's directory need not be
on `PATH` (`PyO3LinkPlan.runtime_libraries`, #307 review).

Throws if the load fails, leaving the registry untouched.
"""
function load_artifact!(policy::LoadPolicy, path::AbstractString;
                        lib_name::AbstractString,
                        preload = (),
                        symbols = (), return_types = (), generics = (), eager = (),
                        kwargs...)
    lib_path = String(path)
    name = String(lib_name)
    # Reject caller metadata before acquiring a loader reference. Otherwise
    # a throwing iterator or conversion in adopt_artifact! leaks this open.
    metadata = registers_in_rust_libraries(policy) ?
               prepare_library_metadata(symbols, return_types, generics) :
               prepare_library_metadata((), ())
    prepared_eager = registers_in_rust_libraries(policy) ?
                     String[String(symbol) for symbol in eager] : String[]
    for dependency in preload
        preload_dependency!(policy, dependency)
    end
    handle = Libdl.dlopen(lib_path, dlopen_flags(policy))
    if handle == C_NULL
        throw(RustError("Failed to load $(policy.name) library: $(lib_path)"))
    end

    # This call opened the image, so this package may close it later
    # (`OWNED_HANDLES`). A handle that merely arrives through
    # `adopt_artifact!` is never closed by RustCall.
    # Recording the reference and installing the quiet panic hook (#304) are one
    # transition: a concurrent last close confirms the count is still zero under
    # the same lock before it uninstalls, so the two can only happen in one order
    # or the other, never interleaved. The install happens before any wrapper of
    # this image can be called, and the eligibility question is asked of the
    # environment the artifact was *built* under when the caller recorded one.
    lock(QUIET_HOOK_LOCK) do
        lock(REGISTRY_LOCK) do
            OWNED_HANDLES[handle] = get(OWNED_HANDLES, handle, 0) + 1
        end
        install_quiet_panic_hook!(handle;
                                  snapshot_env = get(kwargs, :snapshot_env, nothing))
    end
    # `load_artifact!` opened this handle, so `load_artifact!` owns it: if the
    # registration turns out not to need it (`:insert_only` lost the race), it
    # is this call's job to close it. `adopt_artifact!` never closes a handle
    # it was merely handed.
    return adopt_artifact!(policy, handle; lib_name = name, path = lib_path,
                           symbols = metadata.symbols, return_types = metadata.return_types,
                           generics = metadata.generics, eager = prepared_eager,
                           close_duplicate = true, kwargs...)
end

"""
    PRELOADED_LIBRARIES

The libraries `preload_dependency!` has opened, by path, with their handles.

An entry is a dependency some artifact imports by name — a Python runtime DLL —
that RustCall opened so the loader could resolve that import. It is never
closed: the artifacts that import it may outlive any one of them being
retired, and a runtime like Python cannot be unloaded and reloaded within one
process anyway. Guarded by `REGISTRY_LOCK`.
"""
const PRELOADED_LIBRARIES = _state_view(:preloaded_libraries,
    Dict{String, Ptr{Cvoid}}())

"""
    preload_dependency!(policy::LoadPolicy, path) -> Ptr{Cvoid}

Open `path` — a library some artifact of `policy` imports by name — under the
policy's flag set, once per path, and keep it open for the life of the process
(`PRELOADED_LIBRARIES`). The `dlopen` runs outside `REGISTRY_LOCK`, like every
other; two tasks racing on one path both open it (the loader refcounts, so the
duplicate open is harmless) and the table keeps the first handle.

Throws a `RustError` naming the path when it cannot be opened, so a wrapper
that would fail with a bare "module not found" fails with the dependency that
is missing instead.
"""
function preload_dependency!(policy::LoadPolicy, path::AbstractString)
    dependency = String(path)
    known = lock(() -> get(PRELOADED_LIBRARIES, dependency, C_NULL), REGISTRY_LOCK)
    known == C_NULL || return known
    handle = Libdl.dlopen(dependency, dlopen_flags(policy); throw_error = false)
    handle === nothing &&
        throw(RustError("Failed to load a library the $(policy.name) library depends on: " *
                        "$(dependency)"))
    return lock(REGISTRY_LOCK) do
        get!(PRELOADED_LIBRARIES, dependency, handle)
    end
end

"""
    preloaded_libraries() -> Vector{String}

The paths `preload_dependency!` has opened in this process, sorted.
"""
preloaded_libraries() = lock(() -> sort!(collect(keys(PRELOADED_LIBRARIES))), REGISTRY_LOCK)

"""
    adopt_artifact!(policy::LoadPolicy, handle::Ptr{Cvoid};
                    lib_name, path = "", symbols = (), return_types = (),
                    eager = (), snapshot_env = nothing, close_duplicate = false,
                    set_current = policy.sets_current_lib) -> LoadedArtifact

The registration half of `load_artifact!`, for a handle that is already open.

`load_artifact!` is `dlopen` (outside the lock) followed by this. Splitting the
two is what lets a caller that obtained a handle some other way — a test
registering a preopened image, a generated `@rust_crate` module that keeps its
own module-local `Ref` — publish it through exactly the same transaction, with
the same eviction, liveness and `CURRENT_LIB` semantics.

**It never closes the handle it was given.** An `:insert_only` policy whose key
is already taken keeps the incumbent and hands the caller's handle back
unused, but *closing* it is only correct for a caller that opened it — which is
`load_artifact!`, and which therefore passes `close_duplicate = true`. Closing
a handle the caller still owns, or one that was never a real `dlopen` result,
is a segfault inside the dynamic loader.
"""
function _adopt_artifact_locked!(::AbstractArtifactRegistry,
                                 policy::LoadPolicy, handle::Ptr{Cvoid}, name::String,
                                 lib_path::String, assumed::Bool)
    retired = get(RETIRED_HANDLES, handle, nothing)
    alive = something(registered_alive_for_handle(handle),
                      retired === nothing ? nothing : retired.alive, Ref(true))
    HANDLE_ONLY_ALIVE[handle] = alive
    ARTIFACT_ALIVE[name] = alive
    # A live helper/module-local owner revives the image just like a
    # registry owner. Its old retirement must no longer flip the
    # shared flag or reclaim the opens this owner now relies on.
    delete!(RETIRED_HANDLES, handle)
    return (LoadedArtifact(name, handle, lib_path, policy, alive, assumed, 0), C_NULL)
end

function _adopt_artifact_locked!(::_RustLibrariesRegistry, ::_InsertOnlyMode,
                                 policy::LoadPolicy, handle::Ptr{Cvoid}, name::String,
                                 lib_path::String, cache::Dict{String, Ptr{Cvoid}},
                                 metadata, assumed::Bool, set_current::Bool)
    if haskey(RUST_LIBRARIES, name)
        existing, _ = RUST_LIBRARIES[name]
        alive = get!(() -> Ref(true), ARTIFACT_ALIVE, name)
        artifact = LoadedArtifact(name, existing, lib_path, policy, alive, assumed, false,
                                  get(ARTIFACT_GENERATIONS, name, 0))
        return (artifact, handle)
    end
    return _adopt_artifact_locked!(_RustLibrariesRegistry(), _ReplaceMode(),
                                   policy, handle, name, lib_path, cache,
                                   metadata, assumed, set_current)
end

function _adopt_artifact_locked!(::_RustLibrariesRegistry, ::_ReplaceMode,
                                 policy::LoadPolicy, handle::Ptr{Cvoid}, name::String,
                                 lib_path::String, cache::Dict{String, Ptr{Cvoid}},
                                 metadata, assumed::Bool, set_current::Bool)
    duplicate = C_NULL
    replaced = haskey(RUST_LIBRARIES, name) ? RUST_LIBRARIES[name][1] : C_NULL
    install_library_metadata!(name, metadata)
    # One flag per *image*, not per registration. Re-registering the same
    # handle — the same file opened again, which `dlopen` refcounts and
    # answers with the same image — is the same lifetime, so it keeps the
    # same flag; giving it a new one would orphan the old, and objects
    # holding it would never learn that the image closed. A genuinely
    # different image gets a flag of its own, and the previous flag is left
    # `true` because that image is still mapped and its objects must still
    # free through it (`RETIRED_HANDLES`).
    previous_alive = get(ARTIFACT_ALIVE, name, nothing)
    # ...and that includes an image that was *unloaded* and is being opened
    # again. `unload_library(name)` retires the image without closing it,
    # so it stays mapped and the objects it produced hold its flag. The
    # loader answers the next `dlopen` of that path with the same handle;
    # minting a fresh flag for it would leave those objects watching a flag
    # nobody will ever flip, while the image they point into could later be
    # closed under a different one. The retired record's flag *is* this
    # image's flag, so it is adopted and the record retired no more.
    retired = get(RETIRED_HANDLES, handle, nothing)
    # ...and it includes the same path opened under a *second name* while
    # the first is still live. `dlopen` refcounts and returns the same
    # image, so this is one lifetime with two registry rows; a fresh flag
    # here would be a second flag for one image, and `unload_artifact!`
    # retires with only one of them — the other is dropped and never
    # flipped, leaving objects that captured it live forever over unmapped
    # code (#291 item 4).
    alive = if previous_alive !== nothing && replaced == handle
        previous_alive
    elseif retired !== nothing
        retired.alive
    else
        something(registered_alive_for_handle(handle), Ref(true))
    end
    ARTIFACT_ALIVE[name] = alive
    RUST_LIBRARIES[name] = (handle, cache)
    ARTIFACT_IMAGE_PATHS[name] = lib_path
    # This image is live again, so it is no longer retired: a record left
    # behind would let a later `close = true` close an image that is in
    # the registry (and flip a flag that belongs to a live generation).
    # The owned opens it accounted for stay in `OWNED_HANDLES`, which is
    # the single count of what the process still owes.
    delete!(RETIRED_HANDLES, handle)
    # Module-local copies of the handle move in the same critical section,
    # so a generated `@rust_crate` module's fast path can never read a
    # handle that has been replaced out from under it.
    generation = _next_artifact_generation!(name)
    _update_handle_mirrors!(name, handle, alive, generation)
    # After the swap, so `library_names_for_handle` sees the *new* mapping:
    # an old handle still live under an alias has not left the registry.
    if replaced != C_NULL && replaced != handle
        _record_retired!(replaced, String[name], previous_alive)
    elseif replaced == handle
        # The same file opened again: `dlopen` refcounts and hands back the
        # image that is already registered. That is not a retirement — but
        # it *is* a second owned open of one image behind a single registry
        # entry, and only one close is ever owed for that entry. Balance it
        # here exactly as the `:insert_only` loser is balanced, or the last
        # loader reference would be unreclaimable and the image would stay
        # mapped for the life of the process.
        duplicate = handle
    end
    set_current && (CURRENT_LIB[] = name)
    return (LoadedArtifact(name, handle, lib_path, policy, alive, assumed, generation), duplicate)
end

function _adopt_artifact_with_registry!(registry::AbstractArtifactRegistry,
                                        ::AbstractRegistrationMode,
                                        policy::LoadPolicy, handle::Ptr{Cvoid},
                                        name::String, lib_path::String,
                                        symbols, return_types, generics, eager,
                                        assumed::Bool, set_current::Bool)
    return lock(REGISTRY_LOCK) do
        _adopt_artifact_locked!(registry, policy, handle, name, lib_path, assumed)
    end
end

function _adopt_artifact_with_registry!(registry::_RustLibrariesRegistry,
                                        mode::AbstractRegistrationMode,
                                        policy::LoadPolicy, handle::Ptr{Cvoid},
                                        name::String, lib_path::String,
                                        symbols, return_types, generics, eager,
                                        assumed::Bool, set_current::Bool)
    # Resolve on the supplied image before entering STATE. Registration still
    # publishes the complete cache and metadata together; dynamic symbol
    # resolution can execute loader code and must not hold the registry lock.
    cache = Dict{String, Ptr{Cvoid}}()
    for symbol in eager
        name_ = String(symbol)
        found = Libdl.dlsym(handle, name_; throw_error = false)
        (found === nothing || found == C_NULL) && continue
        cache[name_] = found
    end
    metadata = prepare_library_metadata(symbols, return_types, generics)
    return lock(REGISTRY_LOCK) do
        _adopt_artifact_locked!(registry, mode, policy, handle, name, lib_path,
                                cache, metadata, assumed, set_current)
    end
end

function adopt_artifact!(policy::LoadPolicy, handle::Ptr{Cvoid};
                         lib_name::AbstractString,
                         path::AbstractString = "",
                         symbols = (),
                         return_types = (),
                         generics = (),
                         eager = (),
                         snapshot_env = nothing,
                         close_duplicate::Bool = false,
                         set_current::Bool = policy.sets_current_lib)
    handle == C_NULL &&
        throw(ArgumentError("refusing to register a NULL handle for $(lib_name)"))
    name = String(lib_name)
    lib_path = String(path)

    assumed = snapshot_env === nothing ? must_assume_unwind(policy) :
              must_assume_unwind(policy, snapshot_env)

    registry = _artifact_registry(policy)
    mode = _registration_mode(policy)
    artifact, duplicate = _adopt_artifact_with_registry!(
        registry, mode, policy, handle, name, lib_path,
        symbols, return_types, generics, eager, assumed, set_current,
    )

    # dlclose outside the lock: it runs destructors in the image. Only a
    # handle this call is responsible for — see `close_duplicate`. A *duplicate*
    # is safe to close because nobody has seen it: it was opened moments ago by
    # this call and lost the `:insert_only` race, so no pointer was ever
    # resolved from it. A *replaced* image is not safe to close and is never
    # closed here — see `RETIRED_HANDLES`.
    (close_duplicate && duplicate != C_NULL) && close_artifact_handle!(duplicate)
    return artifact
end

"""
    register_artifact_metadata!(policy, lib_name; symbols, return_types,
                                require_loaded = false,
                                set_current = policy.sets_current_lib) -> Bool

Re-publish the volatile metadata of a library that is **already** loaded — the
name-to-symbol mappings, the return-type hints and the generic functions its
block defines (`generics`, #520) — without opening anything.

`require_loaded` makes the existence check part of the same critical section as
the writes, so an `unload_artifact!` racing between a caller's `haskey` and
this call cannot leave metadata and `CURRENT_LIB[]` pointing at a library that
is gone.  Returns `false` in that case and writes nothing; the caller then
falls through to compiling and loading the library again.
"""
function register_artifact_metadata!(policy::LoadPolicy, lib_name::AbstractString;
                                     symbols = (), return_types = (), generics = (),
                                     require_loaded::Bool = false,
                                     set_current::Bool = policy.sets_current_lib)
    name = String(lib_name)
    metadata = prepare_library_metadata(symbols, return_types, generics)
    return lock(REGISTRY_LOCK) do
        if require_loaded && !haskey(RUST_LIBRARIES, name)
            return false
        end
        install_library_metadata!(name, metadata)
        set_current && (CURRENT_LIB[] = name)
        return true
    end
end

"""
    unload_artifact!(artifact::LoadedArtifact; close = false) -> Bool
    unload_artifact!(policy::LoadPolicy, lib_name; close = false, expect_generation = nothing) -> Bool

Retire a library: remove everything the registries record about it, in one
locked block — the `RUST_LIBRARIES` entry and its function-pointer cache, the
name-to-symbol mappings and return-type hints, the library-scoped
`FUNCTION_REGISTRY_BY_LIB` rows, the `MONOMORPHIZED_FUNCTIONS` entries that
point into it (stale pointers into an image nothing reaches are a
use-after-free, #73), its panic channels, the
module mirrors that were reading its handle, and `CURRENT_LIB` if it pointed
here.  Every name of the handle goes, not just the one asked for: an alias is a
second name for the same image.

**The image itself is not closed.**  Unloading is the same act as a hot reload
replacing a library, and it is unsafe for the same reason: a call that started
a moment ago may still be inside, and there is no per-call reader pin that
would make closing safe.  The image is retired instead (`RETIRED_HANDLES`) and
keeps its liveness flag `true`, so an object it allocated still runs its
destructor through it.

`close = true` reclaims it: the liveness flags of the images retired under this
library are flipped and the images are closed.  That is the caller stating that
no call into them is in flight, and it is the only thing that makes objects
from those images inert.

Returns whether a `RUST_LIBRARIES` entry was actually removed.
"""
function unload_artifact!(policy::LoadPolicy, lib_name::AbstractString; close::Bool = false,
                          expect_generation::Union{Nothing, Int} = nothing)
    name = String(lib_name)
    to_close = Ptr{Cvoid}[]
    removed = lock(REGISTRY_LOCK) do
        entry = get(RUST_LIBRARIES, name, nothing)
        # `expect_generation` makes the retirement conditional on the image
        # being the one the caller decided to retire: a caller that captured
        # `(handle, generation)` earlier, did its own bookkeeping against it,
        # and must neither retire a *newer* image registered under the name in
        # the meantime nor report a retirement another caller already did.
        # Checked here, in the same transaction, because a check outside it
        # is exactly the race it exists to close (#397 review).
        if expect_generation !== nothing &&
           (entry === nothing || get(ARTIFACT_GENERATIONS, name, 0) != expect_generation)
            return false
        end
        handle = entry === nothing ? C_NULL : entry[1]
        # Every name of this handle goes: an alias is a second name for the
        # same image, and leaving one behind would leave a live registry entry
        # pointing at an image nothing else reaches.
        names = handle == C_NULL ? [name] : library_names_for_handle(handle)
        name in names || push!(names, name)
        alive = nothing
        for each in names
            alive === nothing && (alive = get(ARTIFACT_ALIVE, each, nothing))
            delete!(ARTIFACT_ALIVE, each)
            delete!(RUST_LIBRARIES, each)
            delete!(ARTIFACT_IMAGE_PATHS, each)
            purge_library_state!(each)
            _retire_handle_mirrors!(each)
            if CURRENT_LIB[] == each
                CURRENT_LIB[] = ""
            end
        end
        # The image joins the retired set, with the flag its objects captured
        # still `true`. Recorded *after* the registry rows are gone, so
        # `library_names_for_handle` agrees that it has left.
        _record_retired!(handle, names, alive)
        if close
            for (h, record) in RETIRED_HANDLES
                any(n -> n in names, record.names) && push!(to_close, h)
            end
        end
        return entry !== nothing
    end
    # Outside the lock: closing runs destructors in the image.
    isempty(to_close) || close_retired_handles!(to_close)
    return removed
end

unload_artifact!(artifact::LoadedArtifact; close::Bool = false) =
    unload_artifact!(artifact.policy, artifact.name; close)

"""
    alias_artifact!(policy::LoadPolicy, from, to) -> Bool

Register the library already loaded as `from` under the second name `to`.

One handle legitimately sits in `RUST_LIBRARIES` under two names: a reload
derives a different identity than the one a precompiled module recorded, and
`_alias_reloaded_library` (#272) makes the stored name resolve to the library
that was actually loaded.  Both registries are per library (#279), so the alias
needs its **own** symbol mappings and return-type hints — without them a lookup
through the stored name resolves `f` to `f`, misses the `rustcall_f` the
library exports and falls into the cross-library search.

The alias shares the aliased artifact's liveness flag, so unloading either name
retires objects produced through both — and unloading *either* name removes
**both**, because they name one image: `unload_artifact!` collects every name
of the handle and closes it once (`library_names_for_handle`). Removing one and
leaving the other would leave a registry entry pointing at unmapped code, and
closing once per name would close an image the process opened once.

An alias over a name that pointed at a *different* image **retires** that image
rather than killing it: it is still mapped, so it keeps its liveness flag `true`
and its objects still free through it, exactly as a replaced image does
(`load_artifact!`). It becomes inert only when `close_retired_handles!` actually
closes it. Aliasing over one of several names of a live image does nothing to
that image at all.

Returns `false` when `from` is not loaded.
"""
function alias_artifact!(policy::LoadPolicy, from::AbstractString, to::AbstractString)
    source = String(from)
    target = String(to)
    source == target && return false
    registers_in_rust_libraries(policy) || return false
    return lock(REGISTRY_LOCK) do
        entry = get(RUST_LIBRARIES, source, nothing)
        entry === nothing && return false
        copy_library_metadata!(source, target)
        alive = get!(() -> Ref(true), ARTIFACT_ALIVE, source)
        # The image `target` named before this call, and the flag it carried.
        # Captured now, because both rows are about to be overwritten.
        existing = get(RUST_LIBRARIES, target, nothing)
        displaced = existing === nothing ? C_NULL : existing[1]
        displaced_alive = get(ARTIFACT_ALIVE, target, nothing)
        # No flag is flipped here, and that is the whole of it (#291 item 4 and
        # its review). This used to flip `target`'s flag unconditionally,
        # which was wrong three ways:
        #
        #   * when `target` already named *this* image, the flag being flipped
        #     was this image's own — a live library declared dead, every object
        #     holding the flag inert and its destructor never run.
        #     `_alias_reloaded_library` runs on every `_resolve_lib`, so the
        #     second call through one precompiled module hit exactly that;
        #   * when `target` named a different image that this alias displaces,
        #     the image is *retired*, not closed. It is still mapped, so it
        #     keeps its flag `true` and its objects still free through it —
        #     `close_retired_handles!` is what makes them inert, and it flips
        #     the flag itself. Flipping here left a mapped image whose objects
        #     all skipped their destructors;
        #   * when that image still had another live name, `_record_retired!`
        #     rightly declines to retire it — but the flag was already false,
        #     so a perfectly live library was marked dead.
        #
        # Displacement therefore goes through the same path as an unload:
        # record retired, keep the flag, close later.
        ARTIFACT_ALIVE[target] = alive
        RUST_LIBRARIES[target] = entry
        # One image, one path: the alias was opened from wherever its source was.
        source_path = get(ARTIFACT_IMAGE_PATHS, source, nothing)
        source_path === nothing ? delete!(ARTIFACT_IMAGE_PATHS, target) :
                                  (ARTIFACT_IMAGE_PATHS[target] = source_path)
        # Generation numbers belong to the destination name. Rebinding it to
        # another image must advance its stamp; an idempotent alias must not.
        generation = displaced == entry[1] ? get(ARTIFACT_GENERATIONS, target, 0) :
                     _next_artifact_generation!(target)
        _update_handle_mirrors!(target, entry[1], alive, generation)
        # An alias that displaces a *different* image takes a name away from it
        # — and an image with no name left is unreachable: nothing can unload
        # it and `close_retired_handles!` cannot see it, so its owned `dlopen`
        # reference is never given back and it stays mapped for the life of the
        # process. `load_artifact!` records exactly this on a replace; the alias
        # path did not (#291 review). Recorded *after* the swap, so
        # `library_names_for_handle` sees the new mapping — and an image still
        # live under another name is left alone by `_record_retired!` itself,
        # which is why nothing above may touch its flag.
        if displaced != C_NULL && displaced != entry[1]
            _record_retired!(displaced, String[target], displaced_alive)
        end
        return true
    end
end
