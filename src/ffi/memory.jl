# Memory management for Rust ownership types
# Phase 2: Automatic integration with Rust memory management

using Libdl

# Registry for Rust helper library
const RUST_HELPERS_LIB = _state_view(:rust_helpers_lib,
    Ref{Union{Ptr{Cvoid}, Nothing}}(nothing))

# Resolve only at construction, never from a finalizer. A raw-pointer wrapper
# may have no supported helper; it still captures an inert target rather than
# trying to discover a library during GC.
_ownership_type_for_kind(::Type{T}, kind::Symbol) where {T} =
    kind === :box ? RustBox{T} :
    kind === :rc ? RustRc{T} :
    kind === :arc ? RustArc{T} :
    kind === :vec ? RustVec{T} :
    throw(ArgumentError("Unsupported ownership kind: :$kind"))

function _ownership_drop_target(::Type{O},
                                lib::Union{Ptr{Cvoid}, Nothing} = get_rust_helpers_lib()) where {O <: AbstractRustOwned}
    lib === nothing && return (Ptr{Cvoid}(C_NULL), Ref(false))
    symbol = _ownership_drop_symbol(O)
    symbol === nothing && return (Ptr{Cvoid}(C_NULL), Ref(false))
    pointer = Libdl.dlsym(lib, symbol; throw_error=false)
    pointer === nothing && return (Ptr{Cvoid}(C_NULL), Ref(false))
    alive = (lock(REGISTRY_LOCK) do
        alive_ref_for_handle(lib, "rustcall_helpers")
    end)::Base.RefValue{Bool}
    return (pointer, alive)
end

_ownership_drop_target(::Type{T}, kind::Symbol,
                       lib::Union{Ptr{Cvoid}, Nothing} = get_rust_helpers_lib()) where {T} =
    _ownership_drop_target(_ownership_type_for_kind(T, kind), lib)

function _ownership_free(x::AbstractRustSmartPtr, pointer::Ptr{Cvoid})
    ccall(x.free_ptr, Cvoid, (Ptr{Cvoid},), pointer)
    return nothing
end

function _ownership_free(x::RustVec, pointer::Ptr{Cvoid})
    ccall(x.free_ptr, Cvoid, (CRustVec,), CRustVec(pointer, x.len, x.cap))
    return nothing
end

# The atomic claim is shared by explicit drop and GC, so neither can release
# an allocation twice. Only construction-time pointers and liveness are read.
function _finalize_ownership!(x)
    Threads.atomic_cas!(x.drop_claimed, false, true) && return nothing
    x.dropped && return nothing
    pointer = x.ptr
    x.ptr = C_NULL
    x.dropped = true
    pointer == C_NULL && return nothing
    x.free_ptr == C_NULL && return nothing
    x.alive[] || return nothing
    try
        _ownership_free(x, pointer)
    catch
        Threads.atomic_add!(FINALIZER_FREE_FAILURES, 1)
    end
    return nothing
end

"""
    safe_dlsym(lib::Ptr{Cvoid}, sym::Symbol) -> Ptr{Cvoid}

Look up a symbol in a shared library, raising a clear error instead of returning
NULL (which would cause a segfault when passed to `ccall`).
"""
function safe_dlsym(lib::Ptr{Cvoid}, sym::Symbol)
    ptr = Libdl.dlsym(lib, sym; throw_error=false)
    if ptr === nothing || ptr == C_NULL
        error("Symbol :$sym not found in Rust helpers library. " *
              "Try rebuilding with: using Pkg; Pkg.build(\"RustCall\")")
    end
    return ptr
end

# Deferred pointer tracking for cleanup when library becomes available
struct DeferredDrop
    ptr::Ptr{Cvoid}
    type_name::String      # e.g. "RustBox{Int32}"
    drop_symbol::Symbol    # e.g. :rust_box_drop_i32
    # For RustVec, we need len/cap to reconstruct CRustVec
    vec_len::UInt
    vec_cap::UInt
    is_vec::Bool
end

# Convenience constructor for non-vec types
DeferredDrop(ptr::Ptr{Cvoid}, type_name::String, drop_symbol::Symbol) =
    DeferredDrop(ptr, type_name, drop_symbol, UInt(0), UInt(0), false)

# Explicit drops of raw pointers may be deferred. Finalizers never enqueue:
# they use their captured target without consulting process state (#251).
mutable struct DeferredDropQueue
    entries::Vector{DeferredDrop}
end

const DEFERRED_DROPS = _state_view(:deferred_drops, DeferredDropQueue(DeferredDrop[]))
const DEFERRED_DROPS_LOCK = STATE.lock

# Maximum number of deferred drops before a warning is issued and a flush is attempted.
# This prevents unbounded memory growth when the Rust helpers library is unavailable.
const MAX_DEFERRED_DROPS = _state_view(:max_deferred_drops, Ref{Int}(1000))

function _enqueue_deferred_drop!(entry::DeferredDrop)
    should_flush = lock(DEFERRED_DROPS_LOCK) do
        queue = _state_value(DEFERRED_DROPS)::DeferredDropQueue
        _state_mutate_storage!(queue.entries, :push!, entry)
        return length(queue.entries) >= (MAX_DEFERRED_DROPS[]::Int)
    end
    if should_flush
        @warn "Deferred drop queue reached $(MAX_DEFERRED_DROPS[]) entries, attempting flush" maxlog=5
        flush_deferred_drops()
    end
    @warn "Deferring drop for $(entry.type_name) at $(entry.ptr) — Rust helpers library unavailable. " *
          "Build with: using Pkg; Pkg.build(\"RustCall\")" maxlog=10
end

"""
    _defer_drop(ptr::Ptr{Cvoid}, type_name::String, drop_symbol::Symbol)

Record a pointer for deferred deallocation when the Rust helpers library becomes available.
If the queue exceeds `MAX_DEFERRED_DROPS`, attempts a flush first.
"""
_defer_drop(ptr::Ptr{Cvoid}, type_name::String, drop_symbol::Symbol) =
    _enqueue_deferred_drop!(DeferredDrop(ptr, type_name, drop_symbol))

"""
    _defer_vec_drop(ptr::Ptr{Cvoid}, len::UInt, cap::UInt, type_name::String, drop_symbol::Symbol)

Record a RustVec pointer for deferred deallocation (needs len/cap for CRustVec reconstruction).
If the queue exceeds `MAX_DEFERRED_DROPS`, attempts a flush first.
"""
_defer_vec_drop(ptr::Ptr{Cvoid}, len::UInt, cap::UInt, type_name::String, drop_symbol::Symbol) =
    _enqueue_deferred_drop!(DeferredDrop(ptr, type_name, drop_symbol, len, cap, true))

"""
    get_deferred_drop_count() -> Int

Return the number of ownership objects waiting for deferred deallocation.
A non-zero value indicates objects that could not be freed because the Rust
helpers library was unavailable at drop time. The same count as
`deferred_drop_count` (#646), under its older name.
"""
get_deferred_drop_count() = deferred_drop_count()

"""
    flush_deferred_drops() -> Int

Attempt to free all deferred pointers using the Rust helpers library.
Returns the number of successfully freed pointers.
Call this after rebuilding/reloading the helpers library.
"""
function flush_deferred_drops()
    lib = get_rust_helpers_lib()
    if lib === nothing
        return 0
    end

    drops = lock(DEFERRED_DROPS_LOCK) do
        queue = _state_value(DEFERRED_DROPS)::DeferredDropQueue
        d = copy(queue.entries)
        _state_mutate_storage!(queue.entries, :empty!)
        d
    end

    freed = 0
    failed = DeferredDrop[]
    for dd in drops
        fn_ptr = Libdl.dlsym(lib, dd.drop_symbol; throw_error=false)
        if fn_ptr !== nothing && fn_ptr != C_NULL
            try
                if dd.is_vec
                    cvec = CRustVec(dd.ptr, dd.vec_len, dd.vec_cap)
                    ccall(fn_ptr, Cvoid, (CRustVec,), cvec)
                else
                    ccall(fn_ptr, Cvoid, (Ptr{Cvoid},), dd.ptr)
                end
                freed += 1
            catch
                push!(failed, dd)
            end
        else
            push!(failed, dd)
        end
    end

    if !isempty(failed)
        lock(DEFERRED_DROPS_LOCK) do
            queue = _state_value(DEFERRED_DROPS)::DeferredDropQueue
            _state_mutate_storage!(queue.entries, :prepend!, failed)
        end
    end

    if freed > 0
        @info "Flushed $freed deferred drops" remaining=length(failed)
    end

    return freed
end

"""
    deferred_drop_count() -> Int

Return the number of pointers awaiting deferred deallocation.
"""
function deferred_drop_count()
    return lock(DEFERRED_DROPS_LOCK) do
        length(_state_value(DEFERRED_DROPS).entries)
    end
end

"""
    set_max_deferred_drops(n::Int)

Set the maximum number of deferred drops before an automatic flush is attempted.
Default is 1000.
"""
function set_max_deferred_drops(n::Int)
    n > 0 || error("MAX_DEFERRED_DROPS must be positive, got $n")
    MAX_DEFERRED_DROPS[] = n
end

"""
    get_max_deferred_drops() -> Int

Return the current maximum deferred drop queue size.
"""
function get_max_deferred_drops()
    return MAX_DEFERRED_DROPS[]
end

"""
    require_rust_helpers(operation) -> Ptr{Cvoid}

The ownership helper library's handle, or a refusal that says exactly how to
get one.

Every `RustBox` / `RustRc` / `RustArc` / `RustVec` / `RustSlice` operation goes
through here **before** it allocates anything (#249). Refusing up front is the
whole point: a value constructed without the library has no way to free itself,
so the alternative to an error at construction is a leak, or a finalizer that
calls into a library that is not there.

The message names the operation and the one command that fixes it, because
"Rust helpers library not loaded" alone leaves the reader to guess whether they
must install Rust, rebuild the package, or restart Julia.
"""
function require_rust_helpers(operation::AbstractString)
    lib = get_rust_helpers_lib()
    lib === nothing && throw(RustError("""
        $(operation) needs the RustCall ownership helper library, which is not loaded.

        Build it once, then restart Julia:

            using Pkg; Pkg.build("RustCall")

        The helper library (deps/rustcall_helpers) implements Box / Rc / Arc / Vec
        allocation and release. It is deliberately required *before* the value
        exists: a value allocated without it could never be freed.
        """))
    return lib
end

"""
    get_rust_helpers_lib() -> Union{Ptr{Cvoid}, Nothing}

Get or load the Rust helpers library.
This library provides FFI functions for Box, Rc, Arc operations.
Returns nothing if the library is not available.
"""
function get_rust_helpers_lib()
    return RUST_HELPERS_LIB[]::Union{Ptr{Cvoid}, Nothing}
end

"""
    is_rust_helpers_available() -> Bool

Check if the Rust helpers library is available.
"""
function is_rust_helpers_available()
    return RUST_HELPERS_LIB[] !== nothing
end

"""
    load_rust_helpers_lib(lib_path::String)

Load the Rust helpers library from a file path.
"""
function load_rust_helpers_lib(lib_path::String)
    if !isfile(lib_path)
        error("Rust helpers library not found at: $lib_path")
    end

    try
        # The flag set is the helper library's policy, not this call site's
        # (#277 Phase B): `helper_library_policy()` decides it, and
        # `load_artifact!` opens the image. The policy registers nowhere —
        # the handle's home is `RUST_HELPERS_LIB` — so nothing else happens.
        artifact = load_artifact!(helper_library_policy(), lib_path;
                                  lib_name = "rustcall_helpers")
        RUST_HELPERS_LIB[] = artifact.handle
        return artifact.handle
    catch e
        error("Failed to load Rust helpers library from $lib_path: $e")
    end
end

"""
    get_rust_helpers_lib_path() -> Union{String, Nothing}

Path to the ownership helper library built by `Pkg.build("RustCall")`, or
`nothing` when no copy of it exists.

Every candidate location, and their order, is `native_product_candidates`
(#258): `RUSTCALL_HELPERS` first, then this package tree's own build directory
— a scratch space for an installed package, `deps/rustcall_helpers/target` for
a checkout — then the legacy in-package locations a pre-v0.3.5 build left
behind. The pre-v0.4 name `librust_helpers` and the alias `RUSTCALL_RUST_HELPERS`
(#387) stopped being looked for in v0.5 (#417): a tree built by v0.3.x is
rebuilt once with `Pkg.build("RustCall")`.
"""
get_rust_helpers_lib_path() = native_product_path(:rustcall_helpers)

"""
    verify_rust_helpers_functions(lib::Ptr{Cvoid}) -> Bool

Verify that required functions are available in the loaded library.
Returns true if all required functions are found, false otherwise.
"""
function verify_rust_helpers_functions(lib::Ptr{Cvoid})
    # List of required functions (subset of most commonly used ones)
    required_functions = [
        :rust_box_new_i32,
        :rust_box_drop_i32,
        :rust_rc_new_i32,
        :rust_rc_clone_i32,
        :rust_rc_drop_i32,
        :rust_arc_new_i32,
        :rust_arc_clone_i32,
        :rust_arc_drop_i32,
        :rust_vec_new_from_array_i32,
        :rust_vec_drop_i32,
    ]

    missing_functions = String[]
    for func_name in required_functions
        func_ptr = Libdl.dlsym(lib, func_name; throw_error=false)
        if func_ptr === nothing || func_ptr == C_NULL
            push!(missing_functions, string(func_name))
        end
    end

    if !isempty(missing_functions)
        @debug "Missing functions in Rust helpers library: $(join(missing_functions, ", "))"
        return false
    end

    return true
end

"""
    try_load_rust_helpers() -> Bool

Try to load the Rust helpers library. Returns true if successful, false otherwise.
This function will not throw errors, making it safe to call during module initialization.
"""
function try_load_rust_helpers()
    if is_rust_helpers_available()
        return true  # Already loaded
    end

    lib_path = get_rust_helpers_lib_path()
    if lib_path === nothing
        return false  # Library not found
    end

    if !isfile(lib_path)
        return false  # Library file doesn't exist
    end

    try
        # Same policy as `load_rust_helpers_lib` (#277 Phase B).
        lib_handle = load_artifact!(helper_library_policy(), lib_path;
                                    lib_name = "rustcall_helpers").handle

        # Verify that required functions are available
        if !verify_rust_helpers_functions(lib_handle)
            @debug "Rust helpers library loaded but required functions are missing"
            # Don't fail completely - some functions might still work
            # But log the issue for debugging
        end

        RUST_HELPERS_LIB[] = lib_handle
        # Flush any deferred drops now that the library is available
        flush_deferred_drops()
        return true
    catch e
        @debug "Failed to load Rust helpers library from $lib_path: $e"
        return false
    end
end

# ============================================================================
# Type-dispatch helpers for Rust helper symbols and ccall signatures
# ============================================================================

const _RustNumericHelperType = Union{Int32, Int64, Float32, Float64}
const _RustBoxHelperType = Union{_RustNumericHelperType, Bool}

_rust_helper_type_suffix(::Type{Int32}) = :i32
_rust_helper_type_suffix(::Type{Int64}) = :i64
_rust_helper_type_suffix(::Type{Float32}) = :f32
_rust_helper_type_suffix(::Type{Float64}) = :f64
_rust_helper_type_suffix(::Type{Bool}) = :bool
_rust_helper_type_suffix(::Type) = nothing

_ownership_helper_prefix(::Type{<:RustBox}) = :rust_box
_ownership_helper_prefix(::Type{<:RustRc}) = :rust_rc
_ownership_helper_prefix(::Type{<:RustArc}) = :rust_arc
_ownership_helper_prefix(::Type{<:RustVec}) = :rust_vec

_ownership_label(::Type{<:RustBox}) = "RustBox"
_ownership_label(::Type{<:RustRc}) = "RustRc"
_ownership_label(::Type{<:RustArc}) = "RustArc"
_ownership_label(::Type{<:RustVec}) = "RustVec"

# Box<T> supports Bool in addition to numeric primitives.
_ownership_supported_eltype(::Type{<:RustBox}) = _RustBoxHelperType
_ownership_supported_eltype(::Type{<:AbstractRustOwned}) = _RustNumericHelperType

# No typed helper, no drop. The helpers library used to export an untyped
# `rust_box_drop`, which freed a `Box<c_void>` — a 1-byte layout with no
# destructor — so handing it a `Box<T>` of any real `T` was undefined
# behaviour (#460); it is gone since #463. Like `RustRc` / `RustArc`, an
# unsupported `T` has no drop target and is never freed from Julia;
# `RustBox{T}(value)` refuses such a `T` up front (`_ownership_new_symbol`).
function _ownership_drop_symbol(::Type{O}) where {T, O <: AbstractRustOwned{T}}
    T <: _ownership_supported_eltype(O) || return nothing
    suffix = _rust_helper_type_suffix(T)
    suffix === nothing && return nothing
    return Symbol(_ownership_helper_prefix(O), :_drop_, suffix)
end
_ownership_drop_symbol(::Type) = nothing

function _ownership_new_symbol(::Type{O}) where {T, O <: AbstractRustSmartPtr{T}}
    suffix = T <: _ownership_supported_eltype(O) ? _rust_helper_type_suffix(T) : nothing
    suffix === nothing && error("Unsupported type for $(_ownership_label(O)): $T")
    return Symbol(_ownership_helper_prefix(O), :_new_, suffix)
end

function _ownership_clone_symbol(::Type{O}) where {T, O <: AbstractRustRefCounted{T}}
    suffix = T <: _ownership_supported_eltype(O) ? _rust_helper_type_suffix(T) : nothing
    suffix === nothing && error("Unsupported type for $(_ownership_label(O)) clone: $T")
    return Symbol(_ownership_helper_prefix(O), :_clone_, suffix)
end

function _ownership_vec_symbol(op::Symbol, ::Type{T}, error_context::AbstractString) where {T}
    suffix = T <: _RustNumericHelperType ? _rust_helper_type_suffix(T) : nothing
    suffix === nothing && error("Unsupported type for $error_context: $T")
    return Symbol(:rust_vec_, op, :_, suffix)
end

# Compatibility symbol helpers delegating to orthogonal ownership dispatch.
_rust_box_new_symbol(::Type{T}) where {T} = _ownership_new_symbol(RustBox{T})
_rust_box_drop_symbol(::Type{T}) where {T} = _ownership_drop_symbol(RustBox{T})
_rust_rc_new_symbol(::Type{T}) where {T} = _ownership_new_symbol(RustRc{T})
_rust_rc_clone_symbol(::Type{T}) where {T} = _ownership_clone_symbol(RustRc{T})
_rust_rc_drop_symbol(::Type{T}) where {T} = _ownership_drop_symbol(RustRc{T})
_rust_arc_new_symbol(::Type{T}) where {T} = _ownership_new_symbol(RustArc{T})
_rust_arc_clone_symbol(::Type{T}) where {T} = _ownership_clone_symbol(RustArc{T})
_rust_arc_drop_symbol(::Type{T}) where {T} = _ownership_drop_symbol(RustArc{T})

function _rust_vec_new_symbol(::Type{T}) where {T}
    suffix = T <: _RustNumericHelperType ? _rust_helper_type_suffix(T) : nothing
    suffix === nothing &&
        error("Unsupported type for RustVec: $T. Supported types: Int32, Int64, Float32, Float64")
    return Symbol(:rust_vec_new_from_array_, suffix)
end
_rust_vec_drop_symbol(::Type{T}) where {T} = _ownership_drop_symbol(RustVec{T})
_rust_vec_get_symbol(::Type{T}) where {T} = _ownership_vec_symbol(:get, T, "RustVec get")
_rust_vec_set_symbol(::Type{T}) where {T} = _ownership_vec_symbol(:set, T, "RustVec set")
_rust_vec_push_symbol(::Type{T}) where {T} = _ownership_vec_symbol(:push, T, "RustVec push")
_rust_vec_copy_symbol(::Type{T}) where {T} = _ownership_vec_symbol(:copy_to_array, T, "RustVec copy")

# Concrete ccall signatures for operations that cannot use TypeVars in tuple signatures.
for T in (Int32, Int64, Float32, Float64, Bool)
    @eval _ccall_smart_ptr_new(fn_ptr::Ptr{Cvoid}, value::$T) =
        ccall(fn_ptr, Ptr{Cvoid}, ($T,), value)
end

_ccall_box_new(fn_ptr::Ptr{Cvoid}, value::_RustBoxHelperType) = _ccall_smart_ptr_new(fn_ptr, value)
_ccall_rc_new(fn_ptr::Ptr{Cvoid}, value::_RustNumericHelperType) = _ccall_smart_ptr_new(fn_ptr, value)
_ccall_arc_new(fn_ptr::Ptr{Cvoid}, value::_RustNumericHelperType) = _ccall_smart_ptr_new(fn_ptr, value)

for T in (Int32, Int64, Float32, Float64)
    @eval begin
        _ccall_vec_new(fn_ptr::Ptr{Cvoid}, data_ptr::Ptr{$T}, len::Integer) =
            ccall(fn_ptr, CRustVec, (Ptr{$T}, UInt), data_ptr, len)
        _ccall_vec_get(fn_ptr::Ptr{Cvoid}, cvec::CRustVec, index::Integer, ::Type{$T}) =
            ccall(fn_ptr, $T, (CRustVec, UInt), cvec, index)
        _ccall_vec_set(fn_ptr::Ptr{Cvoid}, cvec::CRustVec, index::Integer, value::$T) =
            ccall(fn_ptr, UInt8, (CRustVec, UInt, $T), cvec, index, value)
        _ccall_vec_push(fn_ptr::Ptr{Cvoid}, cvec::CRustVec, value::$T) =
            ccall(fn_ptr, CRustVec, (CRustVec, $T), cvec, value)
        _ccall_vec_copy(fn_ptr::Ptr{Cvoid}, cvec::CRustVec, dest_ptr::Ptr{$T}, dest_len::Integer) =
            Int(ccall(fn_ptr, UInt, (CRustVec, Ptr{$T}, UInt), cvec, dest_ptr, dest_len))
    end
end

# ============================================================================
# Shared ownership lifecycle (creation, cloning, and dropping)
# ============================================================================

function _create_smart_ptr(::Type{O}, value::T) where {T, O <: AbstractRustSmartPtr{T}}
    lib = require_rust_helpers("Create $(_ownership_label(O))")
    target = _ownership_drop_target(O, lib)
    fn_ptr = safe_dlsym(lib, _ownership_new_symbol(O))
    ptr = _ccall_smart_ptr_new(fn_ptr, value)
    return O(ptr, target)
end

_ownership_type_name(::O) where {T, O <: AbstractRustOwned{T}} = "$(_ownership_label(O)){$T}"

_defer_ownership_drop!(x::AbstractRustSmartPtr, drop_sym::Symbol) =
    _defer_drop(x.ptr, _ownership_type_name(x), drop_sym)

_defer_ownership_drop!(x::RustVec, drop_sym::Symbol) =
    _defer_vec_drop(x.ptr, UInt(x.len), UInt(x.cap), _ownership_type_name(x), drop_sym)

_ccall_ownership_drop(x::AbstractRustSmartPtr, fn_ptr::Ptr{Cvoid}) =
    ccall(fn_ptr, Cvoid, (Ptr{Cvoid},), x.ptr)

# The descriptor borrows the allocation. Preserve its Julia owner for every call.
_vec_descriptor(vec::RustVec) = CRustVec(vec.ptr, vec.len, vec.cap)

_ccall_ownership_drop(x::RustVec, fn_ptr::Ptr{Cvoid}) =
    ccall(fn_ptr, Cvoid, (CRustVec,), _vec_descriptor(x))

"""
    drop!(x::AbstractRustOwned)

Drop a Rust ownership wrapper (`RustBox`, `RustRc`, `RustArc`, or `RustVec`),
invoking its Rust-side destructor or deferring cleanup when the helpers library
is unavailable. An atomic claim synchronizes with the GC finalizer; `drop_lock`
serializes explicit drops.
"""
function drop!(x::O) where {T, O <: AbstractRustOwned{T}}
    lock(x.drop_lock) do
        if x.free_ptr != C_NULL
            return _finalize_ownership!(x)
        end
        Threads.atomic_cas!(x.drop_claimed, false, true) && return nothing
        if x.dropped
            @debug "Attempted to drop an already-dropped $(_ownership_type_name(x))"
            return nothing
        end
        if x.ptr == C_NULL
            return nothing
        end

        drop_sym = _ownership_drop_symbol(O)
        if drop_sym === nothing
            @debug "No Rust drop function for $(_ownership_type_name(x)), marking as dropped"
            x.dropped = true
            x.ptr = C_NULL
            return nothing
        end

        lib = get_rust_helpers_lib()
        if lib === nothing
            _defer_ownership_drop!(x, drop_sym)
            x.dropped = true
            return nothing
        end

        fn_ptr = safe_dlsym(lib, drop_sym)
        _ccall_ownership_drop(x, fn_ptr)

        x.dropped = true
        x.ptr = C_NULL
        return nothing
    end
end

"""
    clone(x::AbstractRustRefCounted)

Clone a reference-counted Rust wrapper (`RustRc` or `RustArc`), incrementing
its reference count.
"""
function clone(x::O) where {T, O <: AbstractRustRefCounted{T}}
    label = _ownership_label(O)
    if x.dropped || x.ptr == C_NULL
        error("Cannot clone a dropped $label")
    end

    lib = require_rust_helpers("Clone $label")
    target = _ownership_drop_target(O, lib)

    fn_ptr = safe_dlsym(lib, _ownership_clone_symbol(O))
    new_ptr = GC.@preserve x ccall(fn_ptr, Ptr{Cvoid}, (Ptr{Cvoid},), x.ptr)
    return O(new_ptr, target)
end

# ============================================================================
# Box<T>, Rc<T>, Arc<T>, and Vec<T> entry points
# ============================================================================

"""
    create_rust_box(value::T) -> RustBox{T} where T

Create a RustBox from a Julia value.
Automatically calls the appropriate Rust Box::new function.
"""
create_rust_box(value::T) where {T} = _create_smart_ptr(RustBox{T}, value)

"""
    drop_rust_box(box::RustBox{T}) where T

Drop a RustBox, calling the appropriate Rust drop function.
"""
drop_rust_box(box::RustBox) = drop!(box)

"""
    create_rust_rc(value::T) -> RustRc{T} where T

Create a RustRc from a Julia value.
Automatically calls the appropriate Rust Rc::new function.
"""
create_rust_rc(value::T) where {T} = _create_smart_ptr(RustRc{T}, value)

"""
    drop_rust_rc(rc::RustRc{T}) where T

Drop a RustRc, decrementing the reference count.
"""
drop_rust_rc(rc::RustRc) = drop!(rc)

"""
    create_rust_arc(value::T) -> RustArc{T} where T

Create a RustArc from a Julia value.
Automatically calls the appropriate Rust Arc::new function.
"""
create_rust_arc(value::T) where {T} = _create_smart_ptr(RustArc{T}, value)

"""
    drop_rust_arc(arc::RustArc{T}) where T

Drop a RustArc, decrementing the atomic reference count.
"""
drop_rust_arc(arc::RustArc) = drop!(arc)

"""
    drop_rust_vec(vec::RustVec{T}) -> Nothing

Drop a RustVec by calling the Rust-side drop function.
"""
drop_rust_vec(vec::RustVec) = drop!(vec)

# Convenience constructors
RustBox(value::_RustBoxHelperType) = create_rust_box(value)
RustRc(value::_RustNumericHelperType) = create_rust_rc(value)
RustArc(value::_RustNumericHelperType) = create_rust_arc(value)

# ============================================================================
# RustVec creation from Julia arrays
# ============================================================================

"""
    create_rust_vec(v::Vector{T}) -> RustVec{T}

Create a `RustVec` from a Julia `Vector` by copying data to Rust-managed memory.

# Arguments
- `v::Vector{T}`: A Julia Vector to convert. Supported types: `Int32`, `Int64`, `Float32`, `Float64`

# Returns
- `RustVec{T}`: A new RustVec containing a copy of the data

# Throws
- `ErrorException`: If the Rust helpers library is not loaded
- `ErrorException`: If the element type is not supported

# Example
```julia
julia_vec = Int32[1, 2, 3, 4, 5]
rust_vec = create_rust_vec(julia_vec)
@assert length(rust_vec) == 5
drop!(rust_vec)  # Clean up when done
```

# Note
The data is copied to Rust-managed memory. The original Julia array is not modified.
An empty array creates a live, empty `RustVec` that can be copied or grown with `push!`.
Remember to call `drop!(rust_vec)` when done to free Rust memory.

See also: [`to_julia_vector`](@ref), [`drop!`](@ref)
"""
function create_rust_vec(v::Vector{T}) where T
    lib = require_rust_helpers("Create RustVec")
    target = _ownership_drop_target(RustVec{T}, lib)
    fn_ptr = safe_dlsym(lib, _rust_vec_new_symbol(T))
    cvec = GC.@preserve v _ccall_vec_new(fn_ptr, pointer(v), length(v))

    return RustVec{T}(cvec.ptr, UInt(cvec.len), UInt(cvec.cap), target)
end

# ============================================================================
# RustVec element access via Rust FFI
# ============================================================================

"""
    rust_vec_get(vec::RustVec{T}, index::Integer) -> T

Get an element from `RustVec` using Rust FFI with **0-based indexing**.

# Arguments
- `vec::RustVec{T}`: The RustVec to access
- `index::Integer`: 0-based index of the element to retrieve

# Returns
- `T`: The element at the specified index

# Throws
- `ErrorException`: If the vec has been dropped
- `BoundsError`: If index is out of bounds
- `ErrorException`: If the Rust helpers library is not loaded

# Example
```julia
rust_vec = create_rust_vec(Int32[10, 20, 30])
value = rust_vec_get(rust_vec, 0)  # Returns 10
value = rust_vec_get(rust_vec, 2)  # Returns 30
drop!(rust_vec)
```

# Note
This function uses **0-based indexing** to match Rust's convention.
For 1-based indexing, use `vec[i]` syntax instead.

See also: [`rust_vec_set!`](@ref), `getindex`
"""
function rust_vec_get(vec::RustVec{T}, index::Integer) where T
    if vec.dropped || vec.ptr == C_NULL
        error("Cannot access a dropped RustVec")
    end
    if index < 0 || index >= vec.len
        throw(BoundsError(vec, index + 1))  # Convert to 1-indexed for error
    end

    lib = require_rust_helpers("Reading a RustVec element")
    fn_ptr = safe_dlsym(lib, _rust_vec_get_symbol(T))
    return GC.@preserve vec _ccall_vec_get(fn_ptr, _vec_descriptor(vec), index, T)
end

"""
    rust_vec_set!(vec::RustVec{T}, index::Integer, value::T) -> Bool

Set an element in RustVec using Rust FFI (0-indexed).
Returns true if successful.
"""
function rust_vec_set!(vec::RustVec{T}, index::Integer, value::T) where T
    if vec.dropped || vec.ptr == C_NULL
        error("Cannot modify a dropped RustVec")
    end
    if index < 0 || index >= vec.len
        throw(BoundsError(vec, index + 1))
    end

    lib = require_rust_helpers("Writing a RustVec element")
    fn_ptr = safe_dlsym(lib, _rust_vec_set_symbol(T))
    result = GC.@preserve vec _ccall_vec_set(fn_ptr, _vec_descriptor(vec), index, value)
    return result != 0x00
end

# ============================================================================
# RustVec push operations
# ============================================================================

"""
    push!(vec::RustVec{T}, value::T) -> RustVec{T}

Push a value to RustVec. Note: This modifies the vec in place by updating
its internal pointer, length, and capacity.
"""
function Base.push!(vec::RustVec{T}, value::T) where T
    if vec.dropped
        error("Cannot push to a dropped RustVec")
    end

    lib = require_rust_helpers("push! on a RustVec")
    fn_ptr = safe_dlsym(lib, _rust_vec_push_symbol(T))
    new_cvec = GC.@preserve vec _ccall_vec_push(fn_ptr, _vec_descriptor(vec), value)

    # Update vec in place
    vec.ptr = new_cvec.ptr
    vec.len = UInt(new_cvec.len)
    vec.cap = UInt(new_cvec.cap)

    return vec
end

# ============================================================================
# RustVec copy to Julia array
# ============================================================================

"""
    copy_to_julia!(vec::RustVec{T}, dest::Vector{T}) -> Int

Copy `RustVec` contents to a pre-allocated Julia `Vector` using efficient Rust FFI.

This is the most efficient way to transfer data from Rust to Julia when you already
have a destination buffer allocated.

# Arguments
- `vec::RustVec{T}`: Source RustVec to copy from
- `dest::Vector{T}`: Pre-allocated destination Julia Vector

# Returns
- `Int`: Number of elements actually copied (min of source and dest lengths)

# Throws
- `ErrorException`: If the vec has been dropped
- `ErrorException`: If the Rust helpers library is not loaded

# Example
```julia
rust_vec = create_rust_vec(Int32[1, 2, 3, 4, 5])

# Copy all elements
dest = Vector{Int32}(undef, 5)
n = copy_to_julia!(rust_vec, dest)
@assert n == 5 && dest == Int32[1, 2, 3, 4, 5]

# Copy to smaller buffer (partial copy)
small_dest = Vector{Int32}(undef, 3)
n = copy_to_julia!(rust_vec, small_dest)
@assert n == 3 && small_dest == Int32[1, 2, 3]

drop!(rust_vec)
```

# Performance
This function uses a single FFI call to copy all data, making it much more
efficient than element-by-element access for large vectors.

See also: [`to_julia_vector`](@ref), [`create_rust_vec`](@ref)
"""
function copy_to_julia!(vec::RustVec{T}, dest::Vector{T}) where T
    if vec.dropped || vec.ptr == C_NULL
        error("Cannot copy from a dropped RustVec")
    end

    lib = require_rust_helpers("Copying a RustVec to a Julia Vector")
    fn_ptr = safe_dlsym(lib, _rust_vec_copy_symbol(T))
    return GC.@preserve vec dest begin
        cvec = _vec_descriptor(vec)
        _ccall_vec_copy(fn_ptr, cvec, pointer(dest), length(dest))
    end
end

"""
    to_julia_vector(vec::RustVec{T}) -> Vector{T}

Convert a `RustVec` to a new Julia `Vector` using efficient Rust FFI copy.

This is the recommended way to convert `RustVec` data to Julia when you don't
have a pre-allocated buffer.

# Arguments
- `vec::RustVec{T}`: The RustVec to convert

# Returns
- `Vector{T}`: A new Julia Vector containing a copy of the data

# Throws
- `ErrorException`: If the vec has been dropped

# Example
```julia
rust_vec = create_rust_vec(Int32[1, 2, 3, 4, 5])
julia_vec = to_julia_vector(rust_vec)
@assert julia_vec == Int32[1, 2, 3, 4, 5]
drop!(rust_vec)
```

# Note
This function allocates a new Julia Vector. If you already have a buffer,
use `copy_to_julia!` instead for better performance.

See also: [`copy_to_julia!`](@ref), [`create_rust_vec`](@ref)
"""
function to_julia_vector(vec::RustVec{T}) where T
    if vec.dropped || vec.ptr == C_NULL
        error("Cannot convert a dropped RustVec to a Vector")
    end

    result = Vector{T}(undef, vec.len)
    if vec.len > 0
        copy_to_julia!(vec, result)
    end
    return result
end
