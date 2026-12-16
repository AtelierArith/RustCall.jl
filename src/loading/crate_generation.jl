# Generation snapshots, target caches, and handle mirrors for generated
# `@rust_crate` modules. Included by src/loading/loadpolicy.jl into RustCall.

"""
    CrateGeneration

What a generated `@rust_crate` module knows about the image it calls: the
handle, the liveness flag of that image, and the generation number — as **one
immutable value**.

# Why one value and not three `Ref`s

The module used to keep the handle and the flag in two separate `Ref`s,
written by `_update_handle_mirrors!` under `REGISTRY_LOCK` and read by the
module's wrappers under the module's own lock. Two unrelated locks over two
cells is not a snapshot: a constructor could read the old handle, the writer
could then run, and the constructor would pair that handle with the
*replacement's* liveness flag. The object then believed itself live after the
image it was allocated by had been closed, and its finalizer jumped through an
unmapped destructor.

One immutable record removes the question — but only if publishing it is **one
store**, which is what `CrateGenerationCell` is for. A plain
`Base.RefValue{CrateGeneration}` is not: see that type's docstring for the
measurement (#402).
"""
struct CrateGeneration
    handle::Ptr{Cvoid}
    alive::Base.RefValue{Bool}
    generation::Int
end

CrateGeneration() = CrateGeneration(C_NULL, Ref(false), 0)

"""
    CrateGenerationCell([record])

The cell a generated `@rust_crate` module reads its generation record from, and
that `_update_handle_mirrors!` publishes into. Behaves as a `Ref` — `cell[]` and
`cell[] = record` — so every call site reads the same as before.

# Why not a `Base.RefValue{CrateGeneration}` (#402)

Because that tears. `CrateGeneration` holds a `Ref{Bool}`, so it is not
`isbits`, and this file used to reason from that: "the `Ref` holds a pointer to
it and publishing a new generation is a single pointer store". That is wrong.
Julia stores an immutable struct **inline** in a `RefValue` whenever it can, and
it can here — `sizeof(Base.RefValue{CrateGeneration})` is **24**, the struct
itself, not 8. So `gen_ref[] = published` is a 24-byte write and a reader's
deref is a 24-byte read, with nothing keeping them apart.

A reader therefore observed records that were never published: one generation's
handle with another's number and flag. Measured directly — one writer
alternating two records, one reader checking that the three fields came from the
same one — **137129 torn reads out of 13211045**. It surfaced as the reload
stress test pairing one generation number with two different returned values
(#402).

# How exposed this was, exactly

A generated module reaches its cell through a `StateView`, and `StateView`
reads take `STATE.lock` — which **is** `REGISTRY_LOCK` (`src/RustCall.jl`), the
lock `_update_handle_mirrors!` writes under. So no generated wrapper has ever
read a torn record: the two sides exclude each other by accident of the
container, not by the store being atomic.

What was exposed is everything this type says a caller may do. The paragraph
above promised a lock-free read, `register_handle_mirror!` takes a bare cell so
that a caller can have one, and `test/test_hot_reload_transaction.jl` reads
exactly that way — which is how #402 was found. Had a lock-free read been added
later, as #253 did for the *target* cache, it would have been the #291 hazard
with no test to catch it: a wrapper pairing a new handle with the previous
image's liveness flag, or an object capturing a destructor from one image and a
flag from another. The store is atomic now, so the promise is true rather than
true-by-coincidence.

`@atomic` on the field is the fix, and the `Union{Nothing, …}` is what makes it
cheap: an atomic field wider than a pointer falls back to a lock (measured:
`sizeof` 40 for a bare `@atomic record::CrateGeneration`), while a union with a
reference is stored as one pointer — `sizeof` **8**, one store, one load, no
lock and no allocation on the read path. `CrateTargetCache` above is the same
shape for the same reason.

`test/test_hot_reload_transaction.jl` asserts both halves: that the cell does not
tear under a writer, and that it is still pointer-sized, so that a later
simplification back to a `Ref` fails instead of silently reintroducing this.
"""
mutable struct CrateGenerationCell <: Ref{CrateGeneration}
    @atomic record::Union{Nothing, CrateGeneration}
    CrateGenerationCell(record::CrateGeneration = CrateGeneration()) = new(record)
end

@inline function Base.getindex(cell::CrateGenerationCell)
    record = @atomic :acquire cell.record
    # `nothing` is never stored — the constructor always writes a record — so
    # this branch exists only to give the field a reference type, which is what
    # makes it one pointer. A `const` empty record would be tidier and is not
    # used: `test/test_state.jl` rejects a module binding that reaches a `Ref`,
    # and `CrateGeneration` holds the liveness flag.
    return record === nothing ? CrateGeneration() : record
end

@inline function Base.setindex!(cell::CrateGenerationCell, record::CrateGeneration)
    @atomic :release cell.record = record
    return record
end

"""
    CachedCrateTarget

One `@rust_crate` call site's remembered snapshot, with the two things that say
whether it may still be used: the process that resolved it and the artifact
epoch it was resolved at.

`target` is whatever tuple the arm that produced it returns — a pointer and a
channel, those plus a release function, plus a liveness flag, and so on. It is
stored and handed back **whole**, never rebuilt from parts, so the generation
rule of #277 is untouched: what is cached is one snapshot of one image.
"""
struct CachedCrateTarget
    """The process that resolved this. See `SESSION_TOKEN`."""
    token::SessionToken
    """The artifact epoch it was resolved at."""
    epoch::Int
    """The arm's whole tuple, exactly as the call site will use it."""
    target::Any
end

"""
    CrateTargetCache()

One call site's memory of the snapshot it last took out of a generated
`@rust_crate` module (#253).

# Why a named binding and not a spliced object

The inline `rust\"\"\"` path (`CallTargetCache`, `src/macros/ruststr.jl`) splices its
cache straight into the expansion, so it needs no name. A `@rust_crate` module
cannot do that: `write_bindings_to_file` emits the same module as **source
text**, and an object has no source spelling. So each call site of a generated
module declares its cache as a `const` of that module, which both flavours can
write, and which `test/test_state.jl` accepts because a target cache is not a
registry — it holds one immutable snapshot and is invalidated wholesale.

# What makes an entry usable

Exactly what makes a `CachedTarget` usable, and for exactly the same reasons:

  * `ARTIFACT_EPOCH` must not have moved. Every write to the state container
    bumps it (`_state_mutate_storage!`), and so does every publication to a
    module's generation mirror, so a hot reload, an unload, an alias or a newly
    memoized symbol all invalidate every kept snapshot.
  * `SESSION_TOKEN` must be this process's. A generated module is routinely
    precompiled into a package, and a wrapper called from a precompile workload
    would otherwise serialise a populated cache — raw pointers included — into
    the `.ji`, where a matching epoch in the next process would hand a dead
    pointer to `ccall`.
"""
mutable struct CrateTargetCache
    # One atomic field holding an immutable record: a reader sees either the
    # whole previous answer or the whole new one, in one pointer load.
    @atomic entry::Union{Nothing, CachedCrateTarget}
    CrateTargetCache() = new(nothing)
end

"""
    crate_target_hit(cache, T) -> Union{T, Nothing}

`cache`'s snapshot if it is still current, `nothing` otherwise. The whole fast
path of a generated `@rust_crate` call: one atomic load, an identity comparison
and an integer comparison — no lock, and no symbol lookup.

`T` is the tuple type the arm that owns this cache stores, asserted on the way
out so the wrapper's `ccall` stays statically typed.
"""
@inline function crate_target_hit(cache::CrateTargetCache, ::Type{T}) where {T}
    entry = @atomic :acquire cache.entry
    entry === nothing && return nothing
    # This process first: an entry deserialised from a precompiled module holds
    # pointers of the process that wrote them, and the epoch alone would let one
    # through whenever the two counters happened to agree.
    entry.token === session_token() || return nothing
    entry.epoch === artifact_epoch() || return nothing
    return entry.target::T
end

"""
    publish_crate_target!(cache, epoch, target) -> target

Record `target` as `cache`'s answer for `epoch`.

`epoch` must have been sampled **before** the snapshot was taken. A write
landing in between then leaves the entry stamped with the older epoch and it is
resolved again; sampling afterwards could stamp a pre-write snapshot as current
and keep it for the life of the process.
"""
@inline function publish_crate_target!(cache::CrateTargetCache, epoch::Int, target::T) where {T}
    @atomic :release cache.entry = CachedCrateTarget(session_token(), epoch, target)
    return target
end

"""
    HANDLE_MIRRORS

`lib_name` → the module-local copies of that library's handle and liveness flag
that the loader keeps in sync.

A generated `@rust_crate` module resolves its symbols through its own
generation record. The module exposes an owner-qualified StateView and the
underlying cell is owned by STATE. A raw copy of a handle goes **stale**
the moment the library is replaced or unloaded: a hot reload retires the
previous image, and `unload_library` drops it, after which a raw copy of the
handle would be read against an image nothing points at any more. Registering the
module's owned cell here lets the transaction that swaps the handle swap the mirror
in the same critical section, so a single record read can never
point at a closed image (#277 Phase B).

The mirrors survive an unload rather than being dropped with it: a hot reload is
"unload then load under the same name", and the module that registered them is
still there waiting for the new handle.

Guarded by `REGISTRY_LOCK`.
"""
const HANDLE_MIRRORS = _state_view(:handle_mirrors,
    Dict{String, Vector{CrateGenerationCell}}())

"""
    register_handle_mirror!(lib_name, gen_ref)

Keep `gen_ref` — a generated `@rust_crate` module's `_LIB_GEN` — in step with
the library registered as `lib_name`, and set it to what is registered *now*.

Called by the module's `__init__`, **before** it loads the library, so that the
`load_artifact!` transaction is what publishes the first generation: an
assignment after the load would overwrite whatever a concurrent reload had
already published.

Idempotent: a module re-initialised in a new session registers the same `Ref`
again and it is not duplicated.
"""
function register_handle_mirror!(lib_name::AbstractString,
                                 gen_ref::CrateGenerationCell)
    name = String(lib_name)
    lock(REGISTRY_LOCK) do
        mirrors = get!(() -> CrateGenerationCell[], HANDLE_MIRRORS, name)
        any(m -> m === gen_ref, mirrors) || push!(mirrors, gen_ref)
        entry = get(RUST_LIBRARIES, name, nothing)
        if entry !== nothing
            gen_ref[] = CrateGeneration(entry[1],
                                        get!(() -> Ref(true), ARTIFACT_ALIVE, name),
                                        get(ARTIFACT_GENERATIONS, name, 0))
            _invalidate_kept_snapshots!()
        end
    end
    return nothing
end

# The container this used to accept, refused with the reason rather than a
# `MethodError`. A `Base.RefValue{CrateGeneration}` stores the 24-byte record
# inline, so publishing into one is not a single store and a reader can see a
# mixture of two generations (#402) — which is the whole reason the cell exists.
# Adapting the call by wrapping the caller's `Ref` in a cell would be worse than
# refusing it: publications would go to the cell and the caller's `Ref` would
# silently stop tracking the library.
#
# Nothing RustCall generates today calls this: a `@rust_crate` module registers
# its `StateView`, whose cell RustCall creates (`src/loading/module_state.jl`). What does
# call it is a bindings file written before the `StateView` (`const _LIB_GEN =
# Ref(RustCall.CrateGeneration())`), whose `__init__` passes that `Ref` — an
# integer-format file, which must get the regeneration refusal every other
# pre-#489 file gets (#489 review). The call cannot tell such a file from a
# hand-written caller, so the refusal leads with the regeneration and then
# gives the reason a hand-written mirror must be a cell. It says not to edit a
# generated file into passing a cell: that would skip the format check, which
# only the `StateView` registration performs.
function register_handle_mirror!(lib_name::AbstractString,
                                 ::Base.RefValue{CrateGeneration})
    throw(RustError(
        _bindings_format_message(nothing) *
        "\n\nA module that registers a `Ref{CrateGeneration}` as its generation " *
        "mirror is such a file: RustCall has not generated one since the mirror " *
        "became a `RustCall.StateView`. Do not edit a generated file to pass a " *
        "cell instead; regenerate it. If this call is hand-written, the mirror " *
        "must be a `RustCall.CrateGenerationCell`, not a `Ref{CrateGeneration}`: a " *
        "`Ref` stores the record inline, so publishing into it is not one store " *
        "and a reader can observe one generation's handle with another's " *
        "liveness flag (#402). Construct it with `RustCall.CrateGenerationCell()`; " *
        "it reads and writes as a `Ref`."))
end

# Generated modules expose only an immutable owner-qualified view. The cell
# itself lives in STATE; the loader's mirror list aliases that same owned cell.
function register_handle_mirror!(lib_name::AbstractString, view::StateView)
    view.owner !== nothing && view.name === :crate_generation ||
        throw(ArgumentError("A crate generation mirror requires a module-owned generation view"))
    # Every generated crate module registers through here from its `__init__`;
    # one written by another MAJOR.MINOR — or by the integer format of v0.6.x
    # and earlier, which declares no `_BINDINGS_FORMAT` — is refused (#489).
    _check_module_bindings_format(view.owner)
    gen_ref = _state_read(view, identity)
    return register_handle_mirror!(lib_name, gen_ref)
end

# Publish one generation to every mirror of `name`: one atomic pointer store
# each, so a reader's single load can never pair one generation's handle with
# another's flag (`CrateGenerationCell`, #402). Caller holds REGISTRY_LOCK.
function _update_handle_mirrors!(name::String, handle::Ptr{Cvoid},
                                 alive::Base.RefValue{Bool}, generation::Int)
    published = CrateGeneration(handle, alive, generation)
    for gen_ref in get(HANDLE_MIRRORS, name, ())
        gen_ref[] = published
    end
    _invalidate_kept_snapshots!()
    return nothing
end

# A mirror cell is state that a `CrateTargetCache` caches a read of, but it is
# written by storing into the cell rather than through `_state_mutate_storage!`,
# so it is the one such write that does not bump the epoch on its own (#253).
# Today every caller changes a registry row in the same transaction and the
# epoch moves for that reason; saying it here as well means a kept snapshot
# stays correct even if that stops being true. Bumped **after** the store, and
# under `REGISTRY_LOCK` — a reader samples the epoch before it derefs the
# mirror, which it can only do once this transaction has released the lock.
@inline _invalidate_kept_snapshots!() = (Threads.atomic_add!(ARTIFACT_EPOCH, 1); nothing)

# The library is gone: a mirror must say so rather than keep a handle that is
# about to be closed. The *mirror* stays registered — a reload under the same
# name fills it in again. Caller holds REGISTRY_LOCK.
function _retire_handle_mirrors!(name::String)
    retired = CrateGeneration(C_NULL, Ref(false), get(ARTIFACT_GENERATIONS, name, 0))
    for gen_ref in get(HANDLE_MIRRORS, name, ())
        gen_ref[] = retired
    end
    _invalidate_kept_snapshots!()
    return nothing
end
