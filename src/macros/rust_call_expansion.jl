# Lower `@rust` syntax into calls to the cached dispatchers in rustmacro.jl.

isexpr(x, head) = x isa Expr && x.head === head

const RUST_COMPARISON_OPS = (
    Symbol("=="),
    Symbol("==="),
    Symbol("!="),
    Symbol("!=="),
    Symbol("<"),
    Symbol("<="),
    Symbol(">"),
    Symbol(">="),
    Symbol("≈"),
    Symbol("≉"),
    # The Unicode spellings of the operators above (#644): `Meta.parse` keeps
    # them as their own call heads, so without them `@rust f(x) ≠ g(y)` was
    # expanded as a call to a Rust function named `≠`.
    Symbol("≠"),
    Symbol("≤"),
    Symbol("≥"),
    Symbol("≡"),
    Symbol("≢"),
)

"""
    _rust_comparison_operand(mod, expr)

Process an operand of a comparison in `@rust`.  If the expression looks
like a Rust call (or qualified call), expand it via `rust_impl`; otherwise
just escape it so plain Julia values pass through unchanged.
"""
function _rust_comparison_operand(mod, expr)
    call = expr
    if isexpr(expr, :(::)) && length(expr.args) == 2
        call, annotation = expr.args
        # In lib::f(x) the call sits on the right. Require a library name
        # and a bare function name here. The same syntax also represents
        # Julia assertions such as xs[1]::eltype(xs) and y::Core.typeof(x).
        if call isa Union{Symbol, String} && isexpr(annotation, :call) &&
           !isempty(annotation.args) && annotation.args[1] isa Symbol
            return rust_impl(mod, expr)
        end
    end
    _parse_qualified_call(call) !== nothing && return rust_impl(mod, expr)
    if isexpr(call, :call) && !isempty(call.args)
        name = call.args[1]
        if name isa Symbol && !Base.isoperator(name)
            return rust_impl(mod, expr)
        end
    end
    return esc(expr)
end

"""
    rust_impl(mod, expr)

Implementation of the @rust macro.
"""
function rust_impl(mod, expr)
    if isexpr(expr, :call)
        isempty(expr.args) && error("Invalid @rust syntax: missing call target")
        op = expr.args[1]
        if op isa Symbol && op in RUST_COMPARISON_OPS
            if length(expr.args) != 3
                error("Invalid @rust syntax: $expr")
            end
            lhs = expr.args[2]
            rhs = expr.args[3]
            rust_lhs = _rust_comparison_operand(mod, lhs)
            rust_rhs = _rust_comparison_operand(mod, rhs)
            return Expr(:call, op, rust_lhs, rust_rhs)
        end
    end
    # A chained comparison, `@rust a < f(x) <= b` (#644): operands at the odd
    # positions, operators between them.
    if isexpr(expr, :comparison) && isodd(length(expr.args)) && length(expr.args) >= 3
        ops = expr.args[2:2:end]
        all(op -> op isa Symbol && op in RUST_COMPARISON_OPS, ops) ||
            error("Invalid @rust syntax: $expr")
        return Expr(:comparison,
                    (isodd(i) ? _rust_comparison_operand(mod, a) : a
                     for (i, a) in enumerate(expr.args))...)
    end

    # Handle return type annotation:
    # - @rust func(args...)::Type
    # - @rust lib::func(args...)::Type
    if isexpr(expr, :(::))
        length(expr.args) == 2 || error("Invalid @rust syntax: expected a call before ::Type")
        lhs, ret_type = expr.args

        # Qualified call with explicit return type
        qualified = _parse_qualified_call(lhs)
        if qualified !== nothing
            lib_name, call_expr = qualified
            return rust_impl_qualified(mod, lib_name, call_expr, ret_type)
        end

        # Regular typed call
        if isexpr(lhs, :call)
            return rust_impl_with_type(mod, lhs, ret_type)
        end

        # Qualified call without return type: @rust lib::func(args...)
        qualified = _parse_qualified_call(expr)
        if qualified !== nothing
            lib_name, call_expr = qualified
            return rust_impl_qualified(mod, lib_name, call_expr, nothing)
        end

        error("Expected function call before ::Type, got: $lhs")
    end

    # Handle library-qualified call: @rust lib::func(args...)
    qualified = _parse_qualified_call(expr)
    if qualified !== nothing
        lib_name, call_expr = qualified
        return rust_impl_qualified(mod, lib_name, call_expr, nothing)
    end

    # Handle simple function call: @rust func(args...)
    if isexpr(expr, :call)
        return rust_impl_call(mod, expr, nothing)
    end

    error("Invalid @rust syntax: $expr")
end

"""
    rust_impl_call(mod, expr, ret_type)

Handle a simple function call.
"""
function rust_impl_call(mod, expr, ret_type)
    # An empty library name selects the calling module's active library.
    return rust_impl_qualified(mod, "", expr, ret_type)
end

"""
    rust_impl_with_type(mod, call_expr, ret_type)

Handle a function call with explicit return type.
"""
function rust_impl_with_type(mod, call_expr, ret_type)
    if !isexpr(call_expr, :call)
        error("Expected function call before ::Type, got: $call_expr")
    end

    return rust_impl_call(mod, call_expr, ret_type)
end

"""
    rust_impl_qualified(mod, lib_name, call_expr, ret_type)

Handle a library-qualified function call: lib::func(args...)
"""
function rust_impl_qualified(mod, lib_name, call_expr, ret_type)
    isempty(call_expr.args) && error("Invalid @rust syntax: missing call target")
    func_name = call_expr.args[1]
    args = call_expr.args[2:end]
    lib_name_str = string(lib_name)
    func_name_str = string(func_name)
    escaped_args = map(esc, args)

    # Each expansion owns a cache. The call site resolves the library and
    # target again only when its artifact epoch changes.
    cache = CallTargetCache()
    if ret_type === nothing
        return Expr(
            :call,
            GlobalRef(RustCall, :_rust_call_dynamic_cached),
            cache, mod, lib_name_str,
            func_name_str,
            escaped_args...
        )
    end

    return Expr(
        :call,
        GlobalRef(RustCall, :_rust_call_typed_cached),
        cache, mod, lib_name_str,
        func_name_str,
        esc(ret_type),
        escaped_args...
    )
end

"""
    _parse_qualified_call(expr) -> Union{Tuple{Any, Expr}, Nothing}

Parse `lib::func(args...)` into `(lib, call_expr)`.
"""
function _parse_qualified_call(expr)
    if isexpr(expr, :(::)) && length(expr.args) == 2
        lib_name = expr.args[1]
        call_expr = expr.args[2]
        if isexpr(call_expr, :call)
            return (lib_name, call_expr)
        end
    end

    if isexpr(expr, :call) && !isempty(expr.args) && isexpr(expr.args[1], :(::))
        qualified_name = expr.args[1]
        if length(qualified_name.args) == 2
            lib_name = qualified_name.args[1]
            func_name = qualified_name.args[2]
            call_expr = Expr(:call, func_name, expr.args[2:end]...)
            return (lib_name, call_expr)
        end
    end

    return nothing
end
