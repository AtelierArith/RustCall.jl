# ============================================================================
# The collecting mode of the wrapper generators (#454)
# ============================================================================
#
# Included from `src/ffi/ffi_contract.jl`. Records every argument and return
# position examined during wrapper generation so `boundary_report` reflects the
# generators' own rules by construction, together with the `RUST_CODEGEN_REFUSALS`
# table mirrored from `rustcall_julia_core::refusal` (#503).

"""
    BoundaryPosition

One argument or return position a wrapper generator examined: the item it
belongs to, the position's label (``"argument `x`"``, `"return"`,
`"Ok payload"`, `"Err payload"`, `"Some payload"`, `"field getter"`,
`"field setter"`), the Rust spelling, the manifest `abi` column, and `reason`
— `nothing` when the FFI contract describes it, otherwise why it does not.
"""
const BoundaryPosition = NamedTuple{(:item, :position, :rust_type, :abi, :reason),
                                    Tuple{String, String, String, String, Union{Nothing, String}}}

"""
    BoundaryNote

Something a generator decided that the FFI contract *does* describe but that
leaves a responsibility with the author (#490): the item, the position or
`"entry point"` it concerns, the Rust spelling, and what to check. A note is
not a refusal and is not counted among the positions; `boundary_report` lists
notes after the findings. Recorded by `_boundary_note!`, from the generator
that made the decision — the rules are `_boundary_raw_pointer_return!` and
`_boundary_unguarded_export!` below.
"""
const BoundaryNote = NamedTuple{(:item, :position, :rust_type, :note), NTuple{4, String}}

"""
    BoundaryCollector

What `boundary_report` is computed from (#454): every argument and return
position the wrapper generators examined while they ran in collecting mode,
in the order they examined them, with the reason for each one the contract
cannot describe.

The generators *are* the report. Each records the positions it decides as it
decides them: `_string_arg_plan` its arguments; `_ffi_function_return`,
`_ffi_method_return`, `_ffi_field_return` and the `ffi_*_or_throw` family a
return position; `ffi_payload_symbols` a `Result` / `Option` payload. A
refusal that raises a `RustError` outside collecting mode is recorded instead
(`_boundary_refuse`, `_ffi_unsupported_return`) and generation carries on with
a placeholder, so the item's remaining positions are still examined. A rule
added to a generator is therefore in the report by construction; nothing
walks the manifest a second time.

`item` is the Rust item being generated — module-qualified, `Struct::member`
for a method or a field (`_boundary_label`) — named by each emitter's entry
point through `_boundary_item!`. A position recorded while no item is named
is an error, so an emitter that forgets fails the report instead of misfiling
its findings. Positions are keyed by `(item, position)`: the emitters decide
one position more than once (the surface symbol and the C slot, a field's
getter and its setter, an expression and its source text), and the first
refusal recorded for a key is the one kept.
"""
mutable struct BoundaryCollector
    item::String
    positions::Vector{BoundaryPosition}
    index::Dict{Tuple{String, String}, Int}
    notes::Vector{BoundaryNote}
end

BoundaryCollector() = BoundaryCollector("", BoundaryPosition[], Dict{Tuple{String, String}, Int}(),
                                        BoundaryNote[])

const _BOUNDARY_COLLECTOR_KEY = :rustcall_boundary_collector

"""
    _boundary_collector() -> Union{Nothing, BoundaryCollector}

The collector of the current task, or `nothing` outside collecting mode — the
generators' normal case, in which every recording helper below is a no-op and
every refusal raises exactly as it always has.
"""
_boundary_collector() =
    get(task_local_storage(), _BOUNDARY_COLLECTOR_KEY, nothing)::Union{Nothing, BoundaryCollector}

_boundary_collecting() = _boundary_collector() !== nothing

"""
    _collect_boundary(f) -> BoundaryCollector

Run `f()` — the wrapper generators — in collecting mode on the current task
and return what they examined. Task-local, like the callback frame stack
(#296): a `rust\"\"\"` block expanding on another task meanwhile generates
normally. Does not nest: a report is one run of the generators.
"""
function _collect_boundary(f)
    tls = task_local_storage()
    haskey(tls, _BOUNDARY_COLLECTOR_KEY) &&
        throw(ArgumentError("the generators' collecting mode does not nest (#454)"))
    collector = BoundaryCollector()
    tls[_BOUNDARY_COLLECTOR_KEY] = collector
    try
        f()
    finally
        delete!(tls, _BOUNDARY_COLLECTOR_KEY)
    end
    return collector
end

"""
    _boundary_item!(label)

Name the Rust item whose wrapper the emitter is about to generate; every
position recorded until the next call is filed under it. Called at each
emitter's entry point — before its argument plan, which is the first thing
that records. A no-op outside collecting mode.
"""
function _boundary_item!(label::AbstractString)
    c = _boundary_collector()
    c === nothing || (c.item = String(label))
    return nothing
end

"""
    _boundary_examined!(position, rust_type, abi, reason)

Record that generation examined `position` of the current item; `reason` is
`nothing` when the contract describes it and the reason otherwise. Recording
the same `(item, position)` again keeps the first reason and adds one where
the earlier record had none, so a helper that examines a position on the way
to the decision (the contract lookup) and the decision itself (an `or_throw`)
count as one. A no-op outside collecting mode.
"""
function _boundary_examined!(position::AbstractString, rust_type::AbstractString,
                             abi::AbstractString, reason::Union{Nothing, AbstractString})
    c = _boundary_collector()
    c === nothing && return nothing
    isempty(c.item) && throw(ArgumentError(
        "a wrapper generator examined $(position) (`$(rust_type)`) with no item named; " *
        "the emitter's entry point must call `_boundary_item!` first (#454)"))
    key = (c.item, String(position))
    i = get(c.index, key, 0)
    if i == 0
        push!(c.positions, (; item = c.item, position = String(position),
                              rust_type = String(rust_type), abi = String(abi),
                              reason = reason === nothing ? nothing : String(reason)))
        c.index[key] = length(c.positions)
    elseif reason !== nothing && c.positions[i].reason === nothing
        c.positions[i] = merge(c.positions[i], (; reason = String(reason)))
    end
    return nothing
end

"""
    _boundary_note!(position, rust_type, note)

Record a note (`BoundaryNote`) against the current item: a decision the
contract accepts that still leaves something to the author. The same
`(item, position, note)` recorded twice — by the surface and the slot helper,
say — is one note. A no-op outside collecting mode.
"""
function _boundary_note!(position::AbstractString, rust_type::AbstractString,
                         note::AbstractString)
    c = _boundary_collector()
    c === nothing && return nothing
    isempty(c.item) && throw(ArgumentError(
        "a wrapper generator noted $(position) (`$(rust_type)`) with no item named; " *
        "the emitter's entry point must call `_boundary_item!` first (#454)"))
    entry = BoundaryNote((c.item, String(position), String(rust_type), String(note)))
    any(n -> n.item == entry.item && n.position == entry.position && n.note == entry.note,
        c.notes) || push!(c.notes, entry)
    return nothing
end

const _RAW_POINTER_RETURN_NOTE =
    "returns a raw pointer, and RustCall derives no release function for one; if it " *
    "transfers ownership, export a matching release function from the Rust side " *
    "(e.g. `#[no_mangle] pub extern \"C\" fn <name>_free(p)`) and call it from Julia"

"""
    _boundary_raw_pointer_return!(position, rust_type, c::FFIContract)

Note a position that hands a raw pointer (`*const T` / `*mut T`) back to Julia
(#490). Every owned value RustCall generates carries its release symbol
(`free_symbol`, derived in one place); a raw pointer carries none, and whether
it transfers ownership is not in the signature — so this is a note, not a
refusal. Called by the generators that decide a return or payload position
(`_ffi_item_return`, `ffi_payload_symbols`, `_manifest_return_type`); a field
getter's pointer is borrowed from its struct and is not noted.
"""
function _boundary_raw_pointer_return!(position::AbstractString, rust_type::AbstractString,
                                       c::FFIContract)
    (c.known && c.abi === :pointer) || return nothing
    _boundary_note!(position, rust_type, _RAW_POINTER_RETURN_NOTE)
    return nothing
end

const _UNGUARDED_EXPORT_NOTE =
    "a hand-written `#[no_mangle] extern \"C\"` function: RustCall generates no panic " *
    "boundary for it, so a panic aborts the process instead of raising `RustPanicError`; " *
    "put the entry point behind `#[julia]`, or catch the panic in its body"

"""
    _boundary_unguarded_export!(rust_type)

Note a hand-written `#[no_mangle] extern "C"` export that `@rust` can call with
no generated panic boundary (#490). Called by `_manifest_registry_entries`, the
generator that registers such an export's name and return type for `@rust`.
"""
_boundary_unguarded_export!(rust_type::AbstractString) =
    _boundary_note!("entry point", rust_type, _UNGUARDED_EXPORT_NOTE)

"""
    _boundary_refuse(position, rust_type, abi, message)

How a wrapper generator refuses a position of its own accord — beyond what
the contract's `or_throw` helpers decide. Outside collecting mode this throws
`RustError(message)`, exactly as the generator always has; in collecting mode
the refusal is recorded against the current item and the generator continues
(the caller skips the position). Every such refusal goes through here, so it
is in the report by construction.
"""
function _boundary_refuse(position::AbstractString, rust_type::AbstractString,
                          abi::AbstractString, message::AbstractString)
    _boundary_collecting() || throw(RustError(message))
    _boundary_examined!(position, rust_type, abi, message)
    return nothing
end

"""
    RUST_CODEGEN_REFUSALS

Every `skip_reason` kind with which the Rust codegen refuses a `#[julia]` item
outright — a `compile_error!` at the item — mapped to how the boundary report
spells the refused item (`"unsafe fn danger"`). The kinds are
`rustcall_julia_core::manifest::skip_reason::CODEGEN_REFUSALS`, decided in one
place on the Rust side (`rustcall_julia_core::refusal`, #503);
`test/test_boundary_report.jl` checks that the extractor produces each of them
and that the report lists it.
"""
const RUST_CODEGEN_REFUSALS = Base.ImmutableDict(Base.ImmutableDict{String, String}(),
    "unsafe_fn" => "unsafe fn",                      # #491
    "generic_signature" => "generic",                # #462, #471, #477
    "impl_trait" => "impl Trait in",                 # #462, #471
    "non_ffi_payload" => "non-FFI payload of",       # #159
    "self_trait_path" => "trait-path `Self::` in",   # #482
    "unspellable_self" => "unspellable `Self` in",   # #482
    "lowered_str_borrow" => "borrowed `&str` return of", # #484
    "lowered_str_lifetime" => "`&str` lifetime of",  # #482
    "slice_signature" => "unsupported slice signature of", # #570
    "optional_owner_signature" => "unsupported optional owner signature of", # #571
    "owned_return" => "explicit owned return of", # #572
    "receiver_type" => "receiver type of",           # #497, #509
    # v0.7.1's name for `receiver_type` (trait impls only): no longer emitted,
    # kept so a manifest of that extractor still reads as refused (schema 0.7
    # is additive, PR #511 review).
    "trait_receiver" => "trait receiver of",         # #497
)

"""
    _rust_refuses(skip_reason) -> Bool

Whether a manifest `skip_reason` says the Rust codegen refuses the item
outright (a kind of `RUST_CODEGEN_REFUSALS`: an `unsafe fn`, a generic or
`impl Trait` signature the flavour cannot bind, a payload or a `Self` or a
lowered `&str` the wrapper cannot express — #491, #503), so it gets no Julia
binding. Pure: the recording form is `_rust_refused_item!`.
"""
_rust_refuses(skip_reason::AbstractString) =
    haskey(RUST_CODEGEN_REFUSALS, partition_skip_reason(skip_reason)[1])

"""
    _rust_refused_item!(skip_reason, name; crate_item = nothing) -> Bool

Whether the Rust codegen refuses the current item outright, as the manifest's
`skip_reason` says (`_rust_refuses`) — a `#[julia]` function, method or struct
the codegen refuses with a `compile_error!` (#491, #503). A wrapper generator
asks at its entry point, after `_boundary_item!`, and emits no wrapper for such
an item.

In collecting mode the refusal is a finding, recorded through
`_boundary_refuse` at the item's `"entry point"`; the item's argument and
return positions are not examined, since no wrapper exists to have them.
Outside it the refusal is the codegen's own — a `compile_error!` at the item,
gated by the item's `#[cfg]` — so nothing is raised here: a crate is scanned
leniently, and raising would refuse a build that configures the item away.
"""
function _rust_refused_item!(skip_reason::AbstractString, name::AbstractString; crate_item = nothing)
    _rust_refuses(skip_reason) || return false
    if _boundary_collecting()
        kind, _ = partition_skip_reason(skip_reason)
        reason = pyo3_skip_explanation(skip_reason)
        if crate_item !== nothing && kind in ("generic_signature", "impl_trait")
            hint = if crate_item === :function
                "Expose a concrete `#[julia]` facade. For a dependency's generic free function, use `RustCall.generate_crate_functions`, write the source into the facade crate, and bind it with `@rust_crate`."
            elseif crate_item === :struct
                "Expose a concrete `#[julia]` wrapper type. For a dependency's generic struct, see `RustCall.generate_crate_instances`."
            else
                "Expose concrete `#[julia]` wrapper types and methods."
            end
            reason = string(reason, ". ", hint)
        end
        _boundary_refuse("entry point", "$(RUST_CODEGEN_REFUSALS[kind]) $(name)", "", reason)
    end
    return true
end
