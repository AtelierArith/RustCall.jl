# ============================================================================
# By-value aggregates are opt-in (issue #245 item 3)
# ============================================================================
#
# Included from `src/ffi/ffi_contract.jl`. Holds the opt-in layout assertion
# table (`FFIByValue`, `ffi_by_value_layout`, `register_ffi_struct`,
# `@register_ffi_struct`, `unregister_ffi_struct`, `ffi_check_by_value*`) and
# the runtime helpers for optional borrowed owners and owned-return adoption.

"""
    FFIByValue

Marker supertype for the `#[repr(C)]` mirror aggregates **RustCall itself
generates**: the `CResult_<fn>` / `COption_<fn>` structs the wrapper generators
emit next to a `Result`- or `Option`-returning function, in every flavour
(macro-expanded and source-emitted, crate and inline).

They need no registration at all, and must not depend on one: the generated
code may be precompiled into a downstream package, and a subtype relation is a
static property of the type — it survives because it *is* the type. (The
`ffi_by_value_layout` method table exists for the same reason, one level up: a
method is precompiled too. This is the cheaper answer for types RustCall itself
emits, because it needs no call at all.)
"""
abstract type FFIByValue end

"""
    ffi_by_value_layout(::Type{T}) -> Symbol

`:repr_c` when someone has asserted that `T` may cross the boundary **by
value**, `:unknown` otherwise. The registry of #245, expressed as a **method
table** rather than a container.

`is_supported_arg_type` used to be `isbitstype(T)`, and `ccall_arg_type` the
identity — so any isbits Julia struct or tuple was passed by value on the
assumption that its layout matches the Rust side's. Rust's default
`repr(Rust)` layout is explicitly unspecified (fields may be reordered, niches
exploited), so that assumption holds only until a rustc upgrade decides
otherwise, and then it is silent corruption rather than an error. This function
is the record of who asserted otherwise, and about which type.

# Why dispatch and not a `Set`

Because a registration has to survive precompilation. `register_ffi_struct` is
meant to be called at a package's top level, next to the struct it is about —
and a `push!` into a global that lives in **RustCall** happens during that
package's precompilation and is *not* replayed when the package is later loaded
from its cache. The assertion would hold in the session that compiled the
package and be gone in every session after it, with the by-value call failing
before it reached Rust.

A **method definition** is precompiled: `register_ffi_struct` defines
`ffi_by_value_layout(::Type{Point}) = :repr_c` in the module that owns `Point`,
so the method is stored in that module's cache image and reinstated on load,
exactly like any other method the package defines. Dispatch also expresses the
narrow and the wide assertion natively — `::Type{Point{Float64}}` for one
instantiation, `::Type{<:Point}` for all of them — which a keyed container has
to fake.

Withdrawal (`unregister_ffi_struct`) deletes the method it is about, and only
that one, so there is no exception list to keep in step with the table — and no
bookkeeping container of any kind beside it.
"""
ffi_by_value_layout(@nospecialize(::Type)) = :unknown

# RustCall's own boundary types mirror `#[repr(C)]` Rust definitions (see the
# comments beside each in `src/ffi/types.jl`), so the layout assertion #245 asks a
# user to make is one the package already makes about these. The parametric
# ones are asserted for *every* instantiation deliberately: `RustPtr{T}` is one
# pointer whatever `T` is.
ffi_by_value_layout(::Type{CRustResult}) = :repr_c
ffi_by_value_layout(::Type{CRustOption}) = :repr_c
ffi_by_value_layout(::Type{CRustString}) = :repr_c
ffi_by_value_layout(::Type{CRustStr}) = :repr_c
ffi_by_value_layout(::Type{CRustVec}) = :repr_c
ffi_by_value_layout(::Type{CRustSlice}) = :repr_c
ffi_by_value_layout(::Type{RustStr}) = :repr_c
ffi_by_value_layout(::Type{<:RustSlice}) = :repr_c
ffi_by_value_layout(::Type{<:RustPtr}) = :repr_c
ffi_by_value_layout(::Type{<:RustRef}) = :repr_c

"""
    _ffi_layout_signature(T) -> Type

The `ffi_by_value_layout` method signature `register_ffi_struct(T)` defines:
`Tuple{typeof(ffi_by_value_layout), Type{T}}`, for the one concrete type `T`
and nothing else. Reconstructed rather than remembered, so
`unregister_ffi_struct` can find a method a *previous* session defined and a
precompile cache restored.
"""
_ffi_layout_signature(@nospecialize(T::Type)) =
    Tuple{typeof(ffi_by_value_layout), Type{T}}

"""
    _ffi_layout_method(T) -> Union{Method, Nothing}

The `ffi_by_value_layout` method that `register_ffi_struct(T)` defined for
**exactly** `T`, or `nothing` when there is none.

Exactness is the point, twice over. A user registration is always for one
concrete type, but RustCall's own mirrors are asserted with covering methods
(`ffi_by_value_layout(::Type{<:RustPtr})`), and `which` alone would hand one of
those back — so a `register_ffi_struct` call could be elided as "already
asserted", or an `unregister_ffi_struct` could delete the package's own claim
about every `RustPtr{T}`. Comparing the signature to `_ffi_layout_signature`
means each operation sees only the assertion `register_ffi_struct(T)` itself
would make.

`invokelatest`, because the method may have been defined in this very world —
which is also what lets `ffi_by_value_registered` answer for a registration
made in the same top-level expression, with no bookkeeping on the side.
"""
function _ffi_layout_method(@nospecialize(T::Type))
    m = try
        Base.invokelatest(which, ffi_by_value_layout, (Type{T},))
    catch
        return nothing
    end
    return m.sig === _ffi_layout_signature(T) ? m : nothing
end

"""
    _ffi_registration_module(T) -> Module

Where the `ffi_by_value_layout` method for `T` is defined: the module that owns
`T`, so the method lands in **that** module's precompile cache and comes back
with it.

A type Julia itself owns (a `Tuple`, whose `parentmodule` is `Core`) has no
such home; the method goes to RustCall instead, and a registration of one from
a package's top level is therefore session-local. Register the struct rather
than the tuple when that matters.
"""
function _ffi_registration_module(@nospecialize(T::Type))
    owner = parentmodule(T)
    (owner === Core || owner === Base) && return @__MODULE__
    return owner
end

"""
    ffi_is_aggregate(T) -> Bool

Whether `T` is an *aggregate* at the C boundary — a struct with fields, or a
tuple — as opposed to a scalar whose ABI is fixed by its width.

Primitive types (`Int32`, `Float64`, a user `primitive type`), pointers and
zero-field singletons are not aggregates: there is nothing about them a layout
decision can change. Everything else has a field order, and Rust does not
promise one without `#[repr(C)]`.
"""
function ffi_is_aggregate(@nospecialize(T::Type))
    T <: Tuple && return true
    T <: Ptr && return false
    isconcretetype(T) || return false
    isprimitivetype(T) && return false
    isstructtype(T) || return false
    return fieldcount(T) > 0
end

"""
    _validate_ffi_by_value(T; repr_c = true, form = "register_ffi_struct")

Everything `register_ffi_struct` refuses, in one place, so the macro form
refuses exactly the same things. `form` is how the call was spelled, so the
message quotes back what the caller wrote.

Returns `T`, or throws `ArgumentError`.
"""
function _validate_ffi_by_value(@nospecialize(T::Type); repr_c::Bool = true,
                                form::AbstractString = "register_ffi_struct")
    call = form == "register_ffi_struct" ? "register_ffi_struct($T)" :
                                           "@register_ffi_struct $T"
    repr_c || throw(ArgumentError(
        "$call with `repr_c = false` asserts nothing: a type may " *
        "only be passed by value when the Rust type it mirrors is declared " *
        "`#[repr(C)]`. Fix the Rust definition, or pass the value behind a " *
        "pointer instead."))
    T isa UnionAll && throw(ArgumentError(
        "$call: a `UnionAll` cannot be registered. Its " *
        "instantiations do not share a layout — a type parameter changes field " *
        "sizes, alignment and even ABI register classes — so asserting one for " *
        "the whole family would license `$T{...}` instantiations you never " *
        "matched against a Rust struct, which is the fail-open behaviour this " *
        "opt-in exists to remove. Register each concrete type you actually " *
        "pass, e.g. `$T{Float64}`."))
    (isconcretetype(T) && isstructtype(T)) || throw(ArgumentError(
        "$call: only a concrete struct type can be passed by " *
        "value — $T is $(isabstracttype(T) ? "abstract, and its subtypes share " *
                                             "no layout" : "not a concrete struct type"). " *
        "Register the concrete types you actually pass."))
    isbitstype(T) || throw(ArgumentError(
        "$call: only an `isbitstype` type can be passed by " *
        "value — $T is not one" *
        (ismutabletype(T) ? " (it is mutable; a mutable struct is a Julia heap " *
                            "object, and Rust must receive it behind a " *
                            "pointer)." : ".")))
    return T
end

# The state-owned gate that serializes `ffi_by_value_layout` method-table edits
# (`register_ffi_struct`, `@register_ffi_struct`, `unregister_ffi_struct`). It
# is never taken while STATE is held: fetch it, release STATE, then lock it.
const FFI_METHOD_LOCK = _state_view(:ffi_method_lock, ReentrantLock())

"""
    _ffi_by_value_needs_method(T) -> Bool

Whether a `ffi_by_value_layout` method for **exactly** `T` still has to be
defined. See `register_ffi_struct` for why only an exact duplicate is skipped.

Uses the state-owned method-definition gate, never STATE, because the macro
form cannot hold the gate across
its definition: a method definition has to be a top-level expression in the
calling module, and a `lock(...) do ... end` body would make it a local.
Serializing the check alone is enough there — a macro used at a module's top
level expands while that module is being loaded, on one task.
"""
_ffi_by_value_needs_method(@nospecialize(T::Type)) =
    lock(() -> _ffi_layout_method(T) === nothing, FFI_METHOD_LOCK[])

"""
    _ffi_by_value_agrees(T, layout) -> Nothing

Raise when `T` already carries an *exact* assertion recording a different
layout than the one now being made.

A re-registration that says the same thing is idempotent — the same claim, made
twice — and silently redefining the method would warn under
`--warn-overwrite=yes` and be rejected during package precompilation. A
re-registration that says something *else* is not a duplicate at all: one of the
two callers is wrong about the Rust type, and quietly keeping either answer is
how a layout assertion stops meaning anything.

Today `:repr_c` is the only layout there is, so this can only fire if a future
kind is added — which is exactly when it must.
"""
function _ffi_by_value_agrees(@nospecialize(T::Type), layout::Symbol)
    existing = Base.invokelatest(ffi_by_value_layout, T)
    existing === layout && return nothing
    throw(ArgumentError(
        "$T is already asserted as `$existing`, and this registration says " *
        "`$layout`. Two different layouts for one type cannot both be true: " *
        "one of the two callers has the wrong Rust type in mind. Withdraw the " *
        "first with `unregister_ffi_struct($T)` if the second is the correct " *
        "one."))
end

"""
    register_ffi_struct(T::Type; repr_c::Bool = true) -> Type

Assert that values of `T` may be passed to and from Rust **by value**, because
the Rust type they correspond to is declared `#[repr(C)]` and its fields match
`T`'s in order and in type.

This is the opt-in issue #245 asks for. Without it, `@rust f(x)` with an
aggregate `x` raises rather than assuming the layouts agree: Rust's default
`repr(Rust)` layout is unspecified, so an unannotated Julia struct that "works"
today can be silently reordered by the next rustc.

The assertion is recorded as a **method** of `ffi_by_value_layout`, defined in
the module that owns `T`. Calling this at a package's top level therefore
survives precompilation — the method is stored in that package's cache image
and reinstated when it is loaded, in every later session:

```julia
module MyPkg
using RustCall

struct Point   # matches #[repr(C)] pub struct Point { x: f64, y: f64 }
    x::Float64
    y::Float64
end
RustCall.register_ffi_struct(Point)
end
```

You do **not** need this for:

- scalars, pointers, `Cstring`, `Char`, `Bool` — their ABI is their width;
- the struct wrappers RustCall generates from a `#[julia] struct`
  (`RustStructInfo`, `src/ffi/structs.jl`), which cross the boundary as an opaque
  handle, never as a field-by-field copy;
- RustCall's own `#[repr(C)]` mirrors: `CRustString`, `CRustSlice` and friends
  have `ffi_by_value_layout` methods here, and the `CResult_<fn>` /
  `COption_<fn>` aggregates the wrapper generators emit subtype `FFIByValue`.

`repr_c = false` is rejected: there is no layout to assert. The keyword exists
so the call site states what is being claimed.

# Concrete types only

`T` must be a concrete, immutable, `isbitstype` struct. A `UnionAll` or an
abstract type is rejected: instantiations of `Point{T}` do not share a layout —
a type parameter changes field sizes, alignment and even ABI register classes —
and subtypes of an `abstract type Shape{T}` share even less. Registering a
family would license values you never matched against a Rust struct, which is
the fail-open behaviour this opt-in exists to remove. Register each concrete
type you actually pass: `register_ffi_struct(Point{Float64})` says exactly that,
and says nothing about `Point{Int32}`.

!!! warning "Not precompile-safe for a type Julia owns"
    `parentmodule(Tuple{Int32, Float64})` is `Core`, and there is no method
    RustCall may add there — so the method lands in RustCall itself, which is a
    cross-module mutation of a dependency and is **not** replayed from a
    downstream package's precompile cache. The assertion would hold in the
    session that compiled the package and be gone in every one after it.

    Use `@register_ffi_struct` at a package's top level. It expands in the
    *calling* module and is precompile-safe for every `T`. This function is the
    runtime form: fine in the REPL, in a script, or inside a function.

See also `@register_ffi_struct`, `unregister_ffi_struct`,
`ffi_by_value_registered`, `ffi_by_value_layout`.
"""
function register_ffi_struct(@nospecialize(T::Type); repr_c::Bool = true)
    _validate_ffi_by_value(T; repr_c = repr_c)
    # Method-table edits are serialized separately from STATE. Capture the
    # gate first and release STATE before acquiring it; eval and method
    # invalidation must never execute inside a registry transaction.
    gate = FFI_METHOD_LOCK[]
    while true
        existing = lock(gate) do
            method = _ffi_layout_method(T)
            method === nothing || return method
            Core.eval(_ffi_registration_module(T),
                      :($(GlobalRef(@__MODULE__, :ffi_by_value_layout))(::Type{$T}) =
                            $(QuoteNode(:repr_c))))
            nothing
        end
        existing === nothing && return T
        # A caller-defined layout method is arbitrary Julia code. Run it with
        # neither STATE nor the definition gate held, then verify that it was
        # not replaced while we were outside the gate.
        _ffi_by_value_agrees(T, :repr_c)
        unchanged = lock(gate) do
            _ffi_layout_method(T) === existing
        end
        unchanged && return T
    end
end

"""
    @register_ffi_struct T

Assert that values of `T` may cross the boundary **by value** — the same claim
`register_ffi_struct(T)` makes, recorded in a way that survives *this* module's
precompilation whatever `T` is.

Use this at a package's top level. It expands to a method definition:

```julia
RustCall.ffi_by_value_layout(::Type{T}) = :repr_c
```

written **in the calling module**, so Julia stores it in that module's cache
image and reinstates it on load, like any other method the package defines.

# Why the macro exists

`register_ffi_struct(T)` is a function and cannot define a method in its
caller's module; it uses `parentmodule(T)` instead. For a struct the package
itself defines, that *is* the caller's module and everything works. For a type
Julia owns — a `Tuple{Int32, Float64}`, whose `parentmodule` is `Core` — there
is no such home, the method lands in RustCall, and a cross-module mutation of a
dependency is **not** replayed from a downstream package's cache: the assertion
would hold in the session that compiled the package and be gone in every one
after it (#245 review). A macro has the caller's module by construction and has
neither problem.

```julia
module MyPkg
using RustCall

struct Point
    x::Float64
    y::Float64
end

@register_ffi_struct Point
@register_ffi_struct Tuple{Int32, Float64}
end
```

The same rules apply as to the function: concrete, immutable, `isbitstype`
struct types only, and the Rust type it mirrors must be `#[repr(C)]`. A
`UnionAll` or an abstract type raises an `ArgumentError` where the macro's
expansion runs — during precompilation, if that is where you wrote it, so a bad
assertion fails the build rather than the first call.

See also `register_ffi_struct` (the runtime form), `unregister_ffi_struct`,
`ffi_by_value_layout`.
"""
macro register_ffi_struct(T)
    ty = esc(T)
    validate = GlobalRef(@__MODULE__, :_validate_ffi_by_value)
    layout = GlobalRef(@__MODULE__, :ffi_by_value_layout)
    needs = GlobalRef(@__MODULE__, :_ffi_by_value_needs_method)
    agrees = GlobalRef(@__MODULE__, :_ffi_by_value_agrees)
    return quote
        # Validation first, and as its own statement: a type that cannot be
        # asserted must raise rather than leave a method behind. `form` so the
        # message quotes the macro back at the caller, not the function.
        $validate($ty; form = "@register_ffi_struct")
        # Idempotent, exactly as the function form is. Expanding the macro
        # twice for one `T` — or after `register_ffi_struct(T)` already
        # registered it — would otherwise redefine the same method, which warns
        # under `--warn-overwrite=yes` and is rejected outright during package
        # precompilation, in the very place this macro is documented for
        # (#245 review). Only an *exact* duplicate is skipped; a broader method
        # that happens to cover `T` is a different assertion.
        if $needs($ty)
            $layout(::Type{$ty}) = $(QuoteNode(:repr_c))
        else
            # Already asserted. Idempotent when it says the same thing, an
            # error when it does not.
            $agrees($ty, $(QuoteNode(:repr_c)))
        end
        $ty
    end
end

"""
    unregister_ffi_struct(T::Type) -> Bool

Take back the `register_ffi_struct` assertion for `T`. Returns whether there was
one to take back.

It deletes the `ffi_by_value_layout` method that was defined for **exactly**
`T` — `register_ffi_struct` accepts only concrete types, so that is the one
`Type{T}` method — and nothing else: withdrawing `Point{Float64}` leaves a
separate `Point{Int32}` assertion standing, and a covering method RustCall
defines for its own mirrors is never matched. An assertion made in a *previous*
session (restored from a precompile cache) is withdrawn just as well: the method
is found by reconstructing its signature, not by remembering it.

Deleting a method invalidates code that dispatched through it, so this is not
something to do in a loop; it is a correction, made by a test or by a user who
changed their mind. It uses the same method-definition gate as
`register_ffi_struct`, without holding STATE.
"""
function unregister_ffi_struct(@nospecialize(T::Type))
    # One transaction, paired with `register_ffi_struct`: see the comment there.
    return lock(FFI_METHOD_LOCK[]) do
        m = _ffi_layout_method(T)
        m === nothing && return false
        Base.delete_method(m)
        return true
    end
end

"""
    ffi_by_value_registered(T) -> Bool

Whether `T` carries a by-value assertion — a `ffi_by_value_layout` method
covering it, whether that method was defined in an earlier session or a moment
ago in this one.
"""
function ffi_by_value_registered(@nospecialize(T::Type))
    # `invokelatest`, and no fast path in front of it. A plain call would be
    # answered in the caller's world, which is stale in **both** directions: it
    # cannot see a method `register_ffi_struct` defined a moment ago, and — the
    # half that matters — it still sees one `unregister_ffi_struct` has already
    # deleted. Being stale-true is fail-open, which is the whole thing this
    # check exists to prevent, so the latest world is the only acceptable
    # answer. The cost lands only on aggregates that are not `FFIByValue`, next
    # to a dynamic `ccall`.
    return Base.invokelatest(ffi_by_value_layout, T) === :repr_c
end

"""
    ffi_by_value_allowed(T) -> Bool

Whether a value of `T` may cross the boundary by value: true for everything
that is not an aggregate, for RustCall's own generated mirrors (`FFIByValue`),
and for other aggregates only once asserted.
"""
function ffi_by_value_allowed(@nospecialize(T::Type))
    return !ffi_is_aggregate(T) || T <: FFIByValue || ffi_by_value_registered(T)
end

"""
    ffi_by_value_error(T, position) -> RustError

The error raised when an unregistered aggregate reaches the boundary by value.
`position` names where it appeared, e.g. `"argument 2"` or `"the return type"`.
"""
function ffi_by_value_error(@nospecialize(T::Type), position::AbstractString)
    fields = join(["$(fieldname(T, i))::$(fieldtype(T, i))" for i in 1:fieldcount(T)], ", ")
    return RustError(
        "cannot pass `$T` to Rust by value as $position: RustCall has no " *
        "layout assertion for it (#245). Rust's default `repr(Rust)` layout " *
        "is unspecified — field order and niche placement may change between " *
        "compiler versions — so matching `$T`'s fields ($fields) against a " *
        "Rust struct is a claim only you can make.\n" *
        "If the Rust side declares that struct `#[repr(C)]` and its fields " *
        "line up in order and in type, opt in with " *
        "`RustCall.register_ffi_struct($T)`. Otherwise pass the value behind " *
        "a pointer, or define the struct on the Rust side with `#[julia]` and " *
        "let RustCall generate the wrapper (`RustStructInfo`, `src/ffi/structs.jl`), " *
        "which crosses as an opaque handle. The supported-type matrix is in " *
        "the type-mapping documentation.")
end

"""
    ffi_check_by_value(R, arg_types)

Fail closed on any unregistered aggregate in a call's signature, before a
`ccall` is generated for it. Called from `call_rust_function`, the one runtime
entry point every `@rust` call goes through — not from the `@generated` body
below it, because a generated method is not re-generated when
`register_ffi_struct` is called later.
"""
function ffi_check_by_value(@nospecialize(R::Type), arg_types)
    ffi_by_value_allowed(R) || throw(ffi_by_value_error(R, "the return type"))
    for (i, T) in enumerate(arg_types)
        ffi_by_value_allowed(T) || throw(ffi_by_value_error(T, "argument $i"))
    end
    return nothing
end

# Whether `ffi_by_value_allowed(T)` can only be answered by the registration
# table — the one part of it that changes at run time. A non-aggregate and an
# `FFIByValue` mirror (`CResult_*` / `COption_*`) are allowed by a static
# property of the type (#632).
_ffi_by_value_needs_registry(@nospecialize(T::Type)) =
    ffi_is_aggregate(T) && !(T <: FFIByValue)

"""
    ffi_check_by_value_signature(R, A)

`ffi_check_by_value` for a call whose whole signature is known as a
type: the return type `R` and the argument tuple type `A`.

Same decision, taken at compile time in the case where it cannot depend on
runtime state (#253). `ffi_by_value_allowed` is
`!ffi_is_aggregate(T) || T <: FFIByValue || ffi_by_value_registered(T)`, and only
the last of those three reads state `register_ffi_struct` may add to later — it
is reached only for an aggregate that is not an `FFIByValue` mirror. The first
two are static properties of the type, so they are decided here once per
signature; only the positions that fail both keep the runtime registry read,
which is what makes a later `register_ffi_struct` still take effect for them.

This is not a second copy of the policy: the predicates it branches on are
`ffi_is_aggregate` and `<: FFIByValue`, the same ones `ffi_by_value_allowed`
consults.

Scalar calls paid 128 ns per call for this, against the 5.1 ns `ccall` it
guards (#253). A `Result`-returning call (its `CResult_*` return is an
`FFIByValue` aggregate) still paid 150–400 ns for the full runtime check until
the `FFIByValue` half was decided statically as well.
"""
@generated function ffi_check_by_value_signature(::Type{R}, ::Type{A}) where {R, A <: Tuple}
    checks = Expr[]
    if _ffi_by_value_needs_registry(R)
        push!(checks, :(ffi_by_value_registered($R) ||
                        throw(ffi_by_value_error($R, "the return type"))))
    end
    for (i, T) in enumerate(A.parameters)
        _ffi_by_value_needs_registry(T) || continue
        position = "argument $i"
        push!(checks, :(ffi_by_value_registered($T) ||
                        throw(ffi_by_value_error($T, $position))))
    end
    # Every position left needs the registration table, and reads it on every
    # call; a signature with none of them compiles to `nothing`.
    return Expr(:block, checks..., :(nothing))
end

# ============================================================================
# Optional borrowed owners and owned-return adoption
# ============================================================================

# An optional owner is passed as an explicit nullable C pointer, never through
# Rust's native Option/niche ABI. Validate the producer on the captured image.
function _require_optional_owner_abi(handle::Ptr{Cvoid}, symbol::AbstractString)
    marker = Libdl.dlsym(handle, string(symbol, "_optional_owner_ptr_v1"); throw_error = false)
    if marker === nothing || marker == C_NULL
        error("incompatible optional borrowed-owner ABI for $symbol; rebuild the crate with rustcall_julia_macros >= 0.7.0")
    end
    return nothing
end

function _require_owned_return_abi(handle::Ptr{Cvoid}, symbol::AbstractString)
    marker = Libdl.dlsym(handle, string(symbol, "_owned_return_v1"); throw_error = false)
    if marker === nothing || marker == C_NULL
        error(
            "incompatible explicit owned-return ABI for $symbol; rebuild the crate with rustcall_julia_macros >= 0.7.0",
        )
    end
    return nothing
end

_uses_optional_owner_ffi(signature) = any(_is_optional_handle_abi, signature.arg_abis)
_present_call_borrows(objects::Tuple) = filter(obj -> obj !== nothing, objects)
# Dispose a newly produced owner that Julia could not adopt. Cleanup failures
# never replace the original Julia exception; consume the captured drop channel
# immediately, exactly as ownership finalizers do.
function _dispose_unadopted_owner(
    ptr::Ptr{Cvoid},
    free::Ptr{Cvoid},
    alive::Base.RefValue{Bool},
    channel::Ptr{Cvoid},
)
    ptr == C_NULL && return nothing
    if free != C_NULL && alive[]
        try
            ccall(free, Cvoid, (Ptr{Cvoid},), ptr)
            if channel != C_NULL
                failed =
                    ccall(channel, Csize_t, (Ptr{UInt8}, Csize_t), C_NULL, typemax(Csize_t))
                failed > 0 && Threads.atomic_add!(FINALIZER_FREE_FAILURES, 1)
            end
        catch
            Threads.atomic_add!(FINALIZER_FREE_FAILURES, 1)
        end
    end
    return nothing
end

"""
    AbstractEmitTarget

Abstract supertype for Julia wrapper emission targets (`InlineEmitTarget` for
`rust\"\"\"` inline blocks and `CrateEmitTarget` for `@rust_crate` / written
bindings modules).
"""
abstract type AbstractEmitTarget end

struct InlineEmitTarget <: AbstractEmitTarget end
struct CrateEmitTarget <: AbstractEmitTarget end

_emit_target(inline::Bool) = inline ? InlineEmitTarget() : CrateEmitTarget()
_emit_target_is_inline(::InlineEmitTarget) = true
_emit_target_is_inline(::CrateEmitTarget) = false

"""
    AbstractReturnSpec

Abstract supertype for classified Rust return lowering forms used to dispatch
wrapper and field-accessor code generation.
"""
abstract type AbstractReturnSpec end

struct _PlainReturnSpec <: AbstractReturnSpec end
struct _PreservingReturnSpec <: AbstractReturnSpec end

struct _OwnedStringReturnSpec <: AbstractReturnSpec
    free_symbol::String
end

struct _BorrowedStringReturnSpec <: AbstractReturnSpec end

struct _OwnedVecReturnSpec <: AbstractReturnSpec
    element_type::Type
    free_symbol::String
end

struct _ResultReturnSpec <: AbstractReturnSpec end
struct _PyResultReturnSpec <: AbstractReturnSpec end
struct _OptionReturnSpec <: AbstractReturnSpec end
struct _BoxedStructReturnSpec <: AbstractReturnSpec end
struct _BoxedResultReturnSpec <: AbstractReturnSpec end

function _classify_payload_return(return_kind::Symbol)::AbstractReturnSpec
    return_kind === :result && return _ResultReturnSpec()
    return_kind === :option && return _OptionReturnSpec()
    throw(ArgumentError("expected `:result` or `:option` payload return kind, got $(repr(return_kind))"))
end

abstract type AbstractMethodReceiver end

struct _ConstructorReceiver <: AbstractMethodReceiver end
struct _StaticReceiver <: AbstractMethodReceiver end
struct _InstanceReceiver <: AbstractMethodReceiver end

function _classify_contract_return(c::FFIContract)::AbstractReturnSpec
    if ffi_owned_string_return(c)
        return _OwnedStringReturnSpec(something(c.free_symbol, ""))
    elseif ffi_owned_vec_return(c)
        return _OwnedVecReturnSpec(c.surface_type.parameters[1], something(c.free_symbol, ""))
    elseif ffi_borrowed_string_return(c)
        return _BorrowedStringReturnSpec()
    end
    return _PlainReturnSpec()
end

_construct_adopted_owner(::InlineEmitTarget, T, ptr::Ptr{Cvoid}, lib::String,
                         free::Ptr{Cvoid}, alive::Base.RefValue{Bool}, channel::Ptr{Cvoid}) =
    T(ptr, lib, free, alive, channel)

_construct_adopted_owner(::CrateEmitTarget, T, ptr::Ptr{Cvoid}, ::String,
                         free::Ptr{Cvoid}, alive::Base.RefValue{Bool}, channel::Ptr{Cvoid}) =
    T(ptr, free, alive, channel)

function _adopt_owned_return(
    target::AbstractEmitTarget,
    T,
    ptr::Ptr{Cvoid},
    lib::String,
    free::Ptr{Cvoid},
    alive::Base.RefValue{Bool},
    channel::Ptr{Cvoid},
)
    ptr != C_NULL || throw(RustError("owned-return producer returned a null owner pointer"))
    try
        hook = get(task_local_storage(), :RustCall_before_owned_adoption, nothing)
        hook === nothing || hook(T, ptr)
        value = _construct_adopted_owner(target, T, ptr, lib, free, alive, channel)
        value isa T || throw(
            RustError("owned-return constructor did not produce its declared owner type"),
        )
        return value
    catch
        _dispose_unadopted_owner(ptr, free, alive, channel)
        rethrow()
    end
end

function _adopt_owned_return(
    T,
    ptr::Ptr{Cvoid},
    lib::String,
    free::Ptr{Cvoid},
    alive::Base.RefValue{Bool},
    channel::Ptr{Cvoid},
    inline::Bool,
)
    return _adopt_owned_return(_emit_target(inline), T, ptr, lib, free, alive, channel)
end

function _guard_owned_return_ptr(
    ptr::Ptr{Cvoid},
    channel::Ptr{Cvoid},
    name::AbstractString,
    free::Ptr{Cvoid},
    alive::Base.RefValue{Bool},
    free_channel::Ptr{Cvoid},
)
    # The existing boxed-result guard already distinguishes a panic sentinel
    # from a completed owner produced before a Julia callback exception.
    guard_boxed_result_panic_ptr(
        (is_ok = UInt8(1), ok_value = ptr, err_value = nothing),
        channel,
        name,
        C_NULL,
        free,
        alive,
        free_channel,
    )
    return ptr
end

# The Rust scope graph supplies this status and reason. Julia never tries to
# infer the pointee from a Rust spelling or from an opaque Julia value.
function ffi_unresolved_borrow_message(name::AbstractString, context::AbstractString,
                                       reason::AbstractString)
    detail = isempty(reason) ? "the defining Rust scope is unresolved" : String(reason)
    return "argument `$name` of `$context` is an unsupported borrowed-owner boundary: " * detail *
        "; an explicit import or qualified Rust type path can disambiguate a known concrete #[julia] owner, " *
        "but cannot prove an opaque rewriting context. " *
        "An explicit Ptr{Cvoid} remains an unsafe caller-validated pointer escape."
end

function ffi_unresolved_borrow_argument(value, message::AbstractString)
    value isa Ptr{Cvoid} && return value
    throw(RustError(String(message)))
end
