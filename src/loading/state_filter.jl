# Active filter operations observe mutations under STATE. Observation lasts
# only for the operation; completed/throwing predicates leave no retained log.
abstract type AbstractStateFilterWatch end

mutable struct _VectorFilterWatch <: AbstractStateFilterWatch
    positions::Vector{Int}
end

struct _DictFilterWatch <: AbstractStateFilterWatch
    changed::Set{Any}
end

struct _SetFilterWatch <: AbstractStateFilterWatch
    changed::Set{Any}
end

const STATE_FILTERS = _state_view(:state_filters, IdDict{Any, Vector{AbstractStateFilterWatch}}())

_filter_storage(view::StateView, @nospecialize(value)) =
    view.name === :deferred_drops && view.owner === nothing ? getfield(value, :entries) : value

_make_state_filter_watch(@nospecialize(value::AbstractVector)) =
    _VectorFilterWatch(collect(eachindex(value)))
_make_state_filter_watch(@nospecialize(::AbstractDict)) = _DictFilterWatch(Set{Any}())
_make_state_filter_watch(@nospecialize(::AbstractSet)) = _SetFilterWatch(Set{Any}())
_make_state_filter_watch(@nospecialize(::Any)) =
    throw(ArgumentError("filter! requires a dictionary, vector or set StateView"))

# Caller holds STATE. Tokens identify original vector occurrences, not values:
# removing an occurrence and adding an identical value gives it token zero.
function _observe_state_mutation!(watch::_VectorFilterWatch, @nospecialize(value::AbstractVector),
                                  op::Symbol, @nospecialize(args))
    if op === :empty!
        empty!(watch.positions)
    elseif op === :push!
        append!(watch.positions, zeros(Int, length(args)))
    elseif op === :prepend!
        prepend!(watch.positions, zeros(Int, length(args[1])))
    elseif op === :deleteat!
        deleteat!(watch.positions, args[1])
    elseif op === :setindex!
        indices = LinearIndices(value)[args[2:end]...]
        for index in (indices isa Integer ? (indices,) : indices)
            watch.positions[index] = 0
        end
    end
    return nothing
end

function _observe_state_mutation!(watch::_DictFilterWatch, @nospecialize(value::AbstractDict),
                                  op::Symbol, @nospecialize(args))
    if op === :empty!
        union!(watch.changed, keys(value))
    elseif op === :delete!
        push!(watch.changed, args[1])
    elseif op === :setindex!
        push!(watch.changed, length(args) == 2 ? args[2] : args[2:end])
    elseif op === :get!
        haskey(value, args[1]) || push!(watch.changed, args[1])
    elseif op === :push!
        for item in args
            push!(watch.changed, first(item))
        end
    end
    return nothing
end

function _observe_state_mutation!(watch::_SetFilterWatch, @nospecialize(value::AbstractSet),
                                  op::Symbol, @nospecialize(args))
    if op === :empty!
        union!(watch.changed, value)
    elseif op === :delete!
        push!(watch.changed, args[1])
    elseif op === :push!
        for item in args
            item in value || push!(watch.changed, item)
        end
    end
    return nothing
end

function _reset_state_watch!(watch::_VectorFilterWatch, @nospecialize(value::AbstractVector))
    watch.positions = zeros(Int, length(value))
    return nothing
end

function _reset_state_watch!(watch::_DictFilterWatch, @nospecialize(value::AbstractDict))
    union!(watch.changed, keys(value))
    return nothing
end

function _reset_state_watch!(watch::_SetFilterWatch, @nospecialize(value::AbstractSet))
    union!(watch.changed, value)
    return nothing
end

function _apply_filter_rejection!(watch::_VectorFilterWatch, @nospecialize(value::AbstractVector),
                                  token::Int, @nospecialize(::Any))
    index = findfirst(==(token), watch.positions)
    index === nothing || _state_mutate_storage!(value, :deleteat!, index)
    return nothing
end

function _apply_filter_rejection!(watch::_DictFilterWatch, @nospecialize(value::AbstractDict),
                                  ::Int, @nospecialize(entry))
    key, previous = entry
    if !(key in watch.changed) && haskey(value, key) && value[key] === previous
        _state_mutate_storage!(value, :delete!, key)
    end
    return nothing
end

function _apply_filter_rejection!(watch::_SetFilterWatch, @nospecialize(value::AbstractSet),
                                  ::Int, @nospecialize(entry))
    if !(entry in watch.changed) && entry in value
        _state_mutate_storage!(value, :delete!, entry)
    end
    return nothing
end

# All state-container writes, including the deferred queue and module metadata,
# pass through this helper. Mutation bookkeeping shares their transaction.
function _state_mutate_storage!(@nospecialize(value), op::Symbol, @nospecialize(args...))
    filters = _state_value(STATE_FILTERS)::IdDict{Any, Vector{AbstractStateFilterWatch}}
    watches = get(filters, value, nothing)
    if watches !== nothing
        for watch in watches
            _observe_state_mutation!(watch, value, op, args)
        end
    end
    try
        return getfield(Base, op)(value, args...)
    catch
        # A container operation can fail after a partial write (e.g. element
        # conversion during push!). Protect the remaining occurrences rather
        # than applying a stale positional plan to the partially changed value.
        if watches !== nothing
            for watch in watches
                _reset_state_watch!(watch, value)
            end
        end
        rethrow()
    finally
        # Every state write invalidates every cached `CallTarget` (#253). Here,
        # rather than at the mutation sites, because this is the one helper they
        # all already pass through — a new registry or a new call to an existing
        # one cannot forget to do it. In `finally`, so the partially-applied
        # write of the `catch` branch above invalidates too, and **after** the
        # write: a reader that sampled the epoch before it and resolved before
        # the write now holds a stale epoch and will re-resolve, where bumping
        # first would let that reader stamp a stale snapshot as current.
        Threads.atomic_add!(ARTIFACT_EPOCH, 1)
    end
end

# A named callable rather than a `do`-block closure. The closure form was keyed
# by the concrete state-container type, so every distinct registry (`Dict` of
# handles, of liveness flags, a `Ref`, the deferred-drop vector) cost a separate
# 40–80 ms compile the first time it was written — and `__init__` writes them
# all at `using`. `@nospecialize` keeps one method for all containers; writes
# are off the call path, so the dynamic dispatch costs nothing that matters.
struct _StateMutation <: Function
    view::StateView
    op::Symbol
    args::Tuple
end

function (m::_StateMutation)(@nospecialize(value))
    _state_mutate_storage!(_filter_storage(m.view, value), m.op, m.args...)
end

_state_mutate(view::StateView, op::Symbol, args...) =
    _state_read(view, _StateMutation(view, op, args))

function _filter_state!(predicate::Function, view::StateView)
    value, entries, watch = _state_read(view) do raw
        value = _filter_storage(view, raw)
        watch = _make_state_filter_watch(value)
        entries = collect(value)
        filters = _state_value(STATE_FILTERS)::IdDict{Any, Vector{AbstractStateFilterWatch}}
        push!(get!(() -> AbstractStateFilterWatch[], filters, value), watch)
        (value, entries, watch)
    end
    try
        rejected = findall(entry -> !predicate(entry), entries)
        _state_read(view) do raw
            for token in rejected
                _apply_filter_rejection!(watch, value, token, entries[token])
            end
        end
    finally
        _state_read(view) do raw
            filters = _state_value(STATE_FILTERS)::IdDict{Any, Vector{AbstractStateFilterWatch}}
            watches = filters[value]
            deleteat!(watches, findfirst(w -> w === watch, watches))
            isempty(watches) && delete!(filters, value)
        end
    end
    return view
end
