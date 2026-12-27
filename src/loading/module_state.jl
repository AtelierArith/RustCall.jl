# Runtime state for modules containing inline rust blocks. Only immutable
# block records are serialized into a caller's precompile image; the mutable
# library/symbol/active tables are owned by the process STATE.
struct ModuleBlockRecord
    lib_name::String
    block::RustBlockSnapshot
    symbols::Tuple{Vararg{String}}
    order::Int
end

const MODULE_STATES = _state_view(:module_states, Dict{Module, Dict{Symbol, Any}}())
const MODULE_BLOCK_SEQUENCE = _state_view(:module_block_sequence, Ref(0))

function _module_block_records(mod::Module)
    records = ModuleBlockRecord[]
    for name in Base.invokelatest(names, mod; all = true, imported = false)
        startswith(String(name), "##__RUSTCALL_BLOCK_SNAPSHOT#") || continue
        value = Base.invokelatest(getfield, mod, name)
        value isa ModuleBlockRecord && push!(records, value)
    end
    sort!(records; by = record -> record.order)
end

function _ensure_module_state!(mod::Module)
    existing = get(MODULE_STATES, mod, nothing)
    existing === nothing || return existing

    # Read precompile records and old-style user-provided containers outside
    # STATE. Copy legacy bindings into concrete owned storage; adopting an
    # arbitrary AbstractDict/Ref would invoke its methods under STATE and
    # retain an unguarded mutable alias in the caller module.
    libs = _module_binding(mod, :__RUSTCALL_LIBS)
    symbols = _module_binding(mod, :__RUSTCALL_SYMBOL_LIB)
    active = _module_binding(mod, :__RUSTCALL_ACTIVE_LIB)
    libs = libs isa AbstractDict ? Dict{String, Any}(String(k) => v for (k, v) in libs) :
           Dict{String, Any}()
    symbols = symbols isa AbstractDict ? Dict{String, String}(String(k) => String(v) for (k, v) in symbols) :
              Dict{String, String}()
    active = Ref(active isa Ref ? String(active[]) : "")
    # When each block was last recorded, by library: `resolve_rust_call` asks
    # the module's blocks most recent first (#520).
    order = Dict{String, Int}()
    for record in _module_block_records(mod)
        libs[record.lib_name] = record.block
        order[record.lib_name] = record.order
        for symbol in record.symbols
            symbols[symbol] = record.lib_name
        end
        active[] = record.lib_name
    end
    candidate = Dict{Symbol, Any}(
        :libs => libs, :symbols => symbols, :active => active, :order => order,
        :crate_generation => CrateGenerationCell(),
        :crate_symbols => Dict{Tuple{Ptr{Cvoid}, String}, Ptr{Cvoid}}())
    return lock(REGISTRY_LOCK) do
        chosen = get!(MODULE_STATES, mod, candidate)
        # A precompiled caller's records carry the precompiling process's
        # sequence; a block recorded here from now on must still come later.
        latest = maximum(values(chosen[:order]); init = 0)
        latest > MODULE_BLOCK_SEQUENCE[] && (MODULE_BLOCK_SEQUENCE[] = latest)
        isempty(chosen[:active][]) || get!(MODULE_ACTIVE_LIB, mod, chosen[:active][])
        chosen
    end
end

function _define_module_state_views!(mod::Module)
    for (binding, kind) in ((:__RUSTCALL_LIBS, :libs),
                            (:__RUSTCALL_SYMBOL_LIB, :symbols),
                            (:__RUSTCALL_ACTIVE_LIB, :active))
        # A legacy caller may have just created its own table.
        if !Base.invokelatest(isdefined, mod, binding)
            view = StateView(kind, mod)
            Core.eval(mod, Expr(:const, Expr(:(=), binding, QuoteNode(view))))
        end
    end
    return nothing
end

# Caller holds STATE. Check every name before changing any of the table.
function _module_symbol_conflict(table, lib_name::String, symbols)
    for symbol in symbols
        owner = get(table, symbol, "")
        if !isempty(owner) && owner != lib_name && haskey(RUST_LIBRARIES, owner)
            return (symbol, owner)
        end
    end
    return nothing
end

function _throw_module_symbol_conflict(conflict, module_name)
    symbol, owner = conflict
    throw(RustError("""
        `$(symbol)` is already exported by another `rust\"\"\"` block in module $(module_name).

        Two blocks of one module exporting the same name is an ambiguity, not an
        override: the Julia wrapper of the second would replace the first while both
        libraries stayed loaded, and which one a call reached would depend on the
        order they were compiled in.

        Either rename the Rust function, or drop the earlier block first:

            RustCall.unload_library("$(owner)")
        """))
end

function _record_module_block!(mod::Module, lib_name::String,
                               block::RustBlockSnapshot, symbols)
    names = Tuple(String.(symbols))
    _define_module_state_views!(mod)
    _ensure_module_state!(mod)
    result = lock(REGISTRY_LOCK) do
        data = MODULE_STATES[mod]
        conflict = _module_symbol_conflict(data[:symbols], lib_name, names)
        conflict === nothing || return conflict
        for symbol in names
            _state_mutate_storage!(data[:symbols], :setindex!, lib_name, symbol)
        end
        _state_mutate_storage!(data[:libs], :setindex!, block, lib_name)
        data[:active][] = lib_name
        MODULE_ACTIVE_LIB[mod] = lib_name
        MODULE_BLOCK_SEQUENCE[] += 1
        _state_mutate_storage!(data[:order], :setindex!, MODULE_BLOCK_SEQUENCE[], lib_name)
        ModuleBlockRecord(lib_name, block, names, MODULE_BLOCK_SEQUENCE[])
    end
    result isa ModuleBlockRecord || _throw_module_symbol_conflict(result, nameof(mod))

    # Record actual execution order during precompilation, including repeated
    # executions of a literal. Ordinary runtime cache hits create no bindings.
    if Base.generating_output()
        binding = gensym(:__RUSTCALL_BLOCK_SNAPSHOT)
        Core.eval(mod, Expr(:const, Expr(:(=), binding, QuoteNode(result))))
    end
    return nothing
end

function _record_module_symbols_transaction!(table, lib_name, symbols, module_name)
    name = String(lib_name)
    names = Tuple(String.(symbols))
    update = function (values)
        conflict = _module_symbol_conflict(values, name, names)
        conflict === nothing || return conflict
        for symbol in names
            _state_mutate_storage!(values, :setindex!, name, symbol)
        end
        return nothing
    end
    conflict = if table isa StateView
        _state_read(table, update)
    else
        lock(REGISTRY_LOCK) do
            update(table)
        end
    end
    conflict === nothing || _throw_module_symbol_conflict(conflict, module_name)
    return nothing
end

"""
    _module_block_snapshot(mod) -> Union{Vector{String}, Nothing}

The library names of `mod`'s blocks, most recently recorded first, read with
their order in one STATE transaction; `nothing` for a module with no owned
state (a legacy caller's raw containers).
"""
function _module_block_snapshot(mod::Module)
    haskey(MODULE_STATES, mod) || return nothing
    names, order = lock(REGISTRY_LOCK) do
        data = MODULE_STATES[mod]
        (String[name for name in keys(data[:libs])], copy(data[:order]))
    end
    return sort!(names; by = name -> (-get(order, name, 0), name))
end

"""
    _rebind_module_block!(mod, libs, from, to, block)

Rebind one of `mod`'s blocks from the library name a precompiled module stored
(`from`) to the one the reload derived (`to`): the `__RUSTCALL_LIBS` key and the
block's recorded order (read by `_module_block_snapshot`) move in **one** state
transaction. Two steps let a concurrent call see `to` with no order yet, rank
the module's newest block last and call an older block's `f` (#520 review).

`libs` is what `_module_binding(mod, :__RUSTCALL_LIBS)` returned. A legacy
caller not adopted into STATE keeps its own raw table and records no order, so
only its key moves.
"""
function _rebind_module_block!(mod::Module, libs, from::String, to::String, block)
    if !(libs isa StateView) || !haskey(MODULE_STATES, mod)
        libs[to] = block
        delete!(libs, from)
        return nothing
    end
    lock(REGISTRY_LOCK) do
        data = MODULE_STATES[mod]
        _state_mutate_storage!(data[:libs], :setindex!, block, to)
        _state_mutate_storage!(data[:libs], :delete!, from)
        seq = get(data[:order], from, nothing)
        if seq !== nothing
            _state_mutate_storage!(data[:order], :setindex!, seq, to)
            _state_mutate_storage!(data[:order], :delete!, from)
        end
        return nothing
    end
    return nothing
end
