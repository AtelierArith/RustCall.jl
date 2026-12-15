"""
    RustCallState

The mutable process state of RustCall.  The value is held by `STATE`, a
`Base.Lockable`, so registry objects are never declared as independent module
globals.  `StateView` is a compatibility handle used by the older internal
names; every operation on it takes the state lock, including reads made by
tests and extensions.

Static lookup tables are immutable dictionaries or tuples, not mutable
registries. `test/test_state.jl` inspects all module bindings, including values
returned by factories and containers nested in immutable wrappers, so a newly
named mutable registry cannot bypass the declaration guard. The compiler's
documentation metadata and synchronization primitives are not application
registries; captured per-object liveness flags belong to the state-owned images.

Code under the state lock may only manipulate in-memory state. It must not
call user Julia code, compile, resolve symbols, open/close libraries, or execute
a `ccall`. Those operations happen before or after the locked transaction.
Fetch the FFI method-definition gate from STATE before acquiring it; never
acquire that gate while holding STATE, and run layout callbacks outside both.
"""
mutable struct RustCallState
    values::Dict{Symbol, Any}
end

const STATE = Base.Lockable(RustCallState(Dict{Symbol, Any}()))

"""
    SessionToken

The identity of one Julia process, for a cached answer that must not outlive it.
"""
mutable struct SessionToken end

"""
    SESSION_TOKEN

A freshly allocated `SessionToken`, replaced by `__init__` in every
process, and the first half of what makes a cached `CallTarget` valid.

# Why an object and not a number

A `CallTargetCache` is spliced into the body of the wrapper it belongs to, so a
package that calls a generated wrapper **from a precompile workload** serialises
that cache into its `.ji` file with a populated entry — and the entry holds raw
pointers belonging to the process that wrote them. `ARTIFACT_EPOCH`
cannot tell: it starts at the same value in every process, so a deserialised
epoch can equal a live one, and the entry would be accepted and its pointer
called. That is a `ccall` into a process that no longer exists (#390 review).

Identity settles it with certainty rather than probability. A deserialised entry
carries the token object of the process that wrote it; this process allocated its
own in `__init__`, and two distinct objects are never `===`. No counter
collision, and no random seed that is merely unlikely to repeat, can make a
foreign entry validate.
"""
global SESSION_TOKEN::SessionToken = SessionToken()

"""
    session_token() -> SessionToken

This process's `SESSION_TOKEN`.
"""
session_token() = SESSION_TOKEN

"""
    ARTIFACT_EPOCH

A counter bumped by **every** write to the state container, so a caller that
resolved something out of it can tell, without taking a lock, whether its answer
is still the current one (#253).

# Why a counter and not a flag

A call site may keep the `CallTarget` it resolved (`cached_call_target`,
`src/macros/ruststr.jl`) and reuse it instead of paying `resolve_call_target` again —
7 µs and a hundred allocations, on the way to a 5 ns `ccall`. That is only sound
while nothing the snapshot captured has changed: a hot reload, an adoption, an
alias, a retirement, a newly registered return type or panic channel all make a
kept snapshot a pointer into the wrong generation, which is the #277 bug class.

So the reuse has to be invalidated, and *nothing may be allowed to forget to
invalidate it*. The bump therefore lives in `_state_mutate_storage!`
(`src/loading/state_filter.jl`) — the one helper every state-container write already
goes through — rather than at the mutation sites, which are many and which grow.
A write that does not actually change what a snapshot would say costs a
re-resolution and nothing else; a write that does and went unnoticed would be a
call into an unmapped image. The counter is deliberately conservative in the
only direction that is safe.

It is read with a plain atomic load and never taken under `REGISTRY_LOCK`, which
is what takes the lock off the calling path entirely.
"""
const ARTIFACT_EPOCH = Threads.Atomic{Int}(1)

"""
    artifact_epoch() -> Int

The current value of `ARTIFACT_EPOCH`. Read this **before** resolving
anything that will be cached against it: a mutation landing between the read and
the resolution then invalidates the cached answer, where reading it afterwards
could stamp a stale snapshot with a current epoch.
"""
artifact_epoch() = ARTIFACT_EPOCH[]

struct StateView
    name::Symbol
    owner::Union{Nothing, Module}
end
StateView(name::Symbol) = StateView(name, nothing)

_state_value(view::StateView) = view.owner === nothing ? STATE.value.values[view.name] :
    STATE.value.values[:module_states][view.owner][view.name]

function _state_view(name::Symbol, value)
    STATE.value.values[name] = value
    return StateView(name)
end

function _state_read(view::StateView, f::Function)
    view.owner === nothing || _ensure_module_state!(view.owner)
    lock(STATE.lock) do
        f(_state_value(view))
    end
end
_state_read(f::Function, view::StateView) = _state_read(view, f)

# Named callables rather than `do`-block closures, for the reason `_StateMutation`
# (`state_filter.jl`) exists: a closure handed to `_state_read` is specialised on
# the concrete container type at the `f(::Any)` call inside it, so every
# registry read through `view[]`, `view[key]`, `get(view, key, default)`,
# `haskey(view, key)` or the probe of `get!(f, view, key)` paid a fresh compile
# per container type — several at `using`, several more on the first crate
# scan (#449). `@nospecialize` keeps one method per operation; the container
# dispatch inside is dynamic, which these lock-taking slow paths already were at
# their boundary, and the result type was `Any` either way.
struct _StateSnapshot <: Function end
(::_StateSnapshot)(@nospecialize(value)) =
    value isa Ref ? value[] :
        value isa Union{AbstractDict, AbstractVector, AbstractSet} ? copy(value) : value

struct _StateGetIndex <: Function
    key::Tuple
end
(g::_StateGetIndex)(@nospecialize(value)) = getindex(value, g.key...)

struct _StateGet <: Function
    key::Any
    default::Any
end
(g::_StateGet)(@nospecialize(value)) = get(value, g.key, g.default)

struct _StateHasKey <: Function
    key::Any
end
(g::_StateHasKey)(@nospecialize(value)) = haskey(value, g.key)

struct _StateProbe <: Function
    key::Any
end
(g::_StateProbe)(@nospecialize(value)) = haskey(value, g.key) ? Some(value[g.key]) : nothing

Base.getindex(view::StateView) = _state_read(view, _StateSnapshot())
Base.isassigned(view::StateView) = _state_read(view) do value
    value isa Ref ? isassigned(value) : true
end
Base.getindex(view::StateView, key...) = _state_read(view, _StateGetIndex(key))
Base.setindex!(view::StateView, value, key...) = _state_mutate(view, :setindex!, value, key...)
Base.get(view::StateView, key, default) = _state_read(view, _StateGet(key, default))
Base.get!(view::StateView, key, default) = _state_mutate(view, :get!, key, default)
function Base.get!(default::Function, view::StateView, key)
    cached = _state_read(view, _StateProbe(key))
    cached === nothing || return something(cached)
    # A default may run rustc/Cargo or arbitrary caller code. Do not hold
    # STATE during its evaluation; another publisher may win in the meantime.
    candidate = default()
    return get!(view, key, candidate)
end
Base.haskey(view::StateView, key) = _state_read(view, _StateHasKey(key))
Base.delete!(view::StateView, key) = _state_mutate(view, :delete!, key)
Base.deleteat!(view::StateView, indices) = _state_mutate(view, :deleteat!, indices)
Base.empty!(view::StateView) = _state_mutate(view, :empty!)
Base.push!(view::StateView, items...) = _state_mutate(view, :push!, items...)
Base.prepend!(view::StateView, items) = _state_mutate(view, :prepend!, collect(items))
Base.filter!(predicate::Function, view::StateView) = _filter_state!(predicate, view)
Base.isempty(view::StateView) = _state_read(view, isempty)
Base.length(view::StateView) = _state_read(view, length)
Base.copy(view::StateView) = _state_read(view, copy)
Base.keys(view::StateView) = _state_read(view) do value
    collect(keys(value))
end
Base.values(view::StateView) = _state_read(view) do value
    collect(values(value))
end

# Iteration uses a snapshot so the state lock is not held across user code.
function Base.iterate(view::StateView)
    snapshot = _state_read(view, copy)
    item = iterate(snapshot)
    item === nothing && return nothing
    value, cursor = item
    return value, (snapshot, cursor)
end
function Base.iterate(view::StateView, state::Tuple{Any, Any})
    snapshot, cursor = state
    item = iterate(snapshot, cursor)
    item === nothing && return nothing
    value, next_cursor = item
    return value, (snapshot, next_cursor)
end

# Thread-safety lock for the state container.  It remains named for internal
# compatibility, but the lock now belongs to STATE rather than to a free
# standing registry.
const REGISTRY_LOCK = STATE.lock
