# Front-door parsing of `@rust` and `@rust_crate` (#644).
#
# 1. `@rust` recognised `!=`, `<=`, `>=`, `===` and `!==` but not their Unicode
#    spellings, which `Meta.parse` keeps as their own call heads: `@rust f(x) ≠ y`
#    was expanded as a call to a Rust function named `≠`. A chained comparison
#    (`Expr(:comparison, ...)`) was "Invalid @rust syntax".
# 2. `@rust_crate` dropped an option it did not know (`relase = false` built the
#    release profile) and interpolated `name`, `submodule`, `release` and `cache`
#    unescaped, so `release = IS_RELEASE` was resolved inside RustCall.
using RustCall
using Test

# The Rust call an `@rust` expansion makes: every call routed to Rust goes
# through the call-site cache, whose expansion names the function as a string.
_rust_callee_strings(ex) = _collect_strings!(String[], ex)
function _collect_strings!(acc, ex)
    if ex isa String
        push!(acc, ex)
    elseif ex isa Expr
        foreach(a -> _collect_strings!(acc, a), ex.args)
    end
    return acc
end

@testset "@rust comparison operators (#644)" begin
    for op in (:≈, :≉, :≠, :≤, :≥, :≡, :≢)
        ex = Expr(:call, op, :(f(x)), :y)
        expanded = RustCall.rust_impl(@__MODULE__, ex)
        # The operator stays a Julia comparison of the Rust call and `y` ...
        @test expanded isa Expr && expanded.head === :call && expanded.args[1] === op
        strings = _rust_callee_strings(expanded)
        # ... it is never itself treated as a Rust function name.
        @test "f" in strings
        @test !(string(op) in strings)
    end

    chained = RustCall.rust_impl(@__MODULE__, :(0 < f(x) <= 10))
    @test chained isa Expr && chained.head === :comparison
    @test chained.args[2] === :< && chained.args[4] === :<=
    @test "f" in _rust_callee_strings(chained)
    # A Julia value in a chain passes through unchanged.
    @test chained.args[1] == esc(0)

    # A chain through an operator `@rust` does not compare with is refused.
    @test_throws ErrorException RustCall.rust_impl(@__MODULE__, :(a < f(x) in b))
end

@testset "@rust diagnoses incomplete calls at expansion time" begin
    @test_throws "expected a call before ::Type" macroexpand(@__MODULE__, :(@rust ::Int))
    for ex in (Expr(:call), Expr(:(::), :lib, Expr(:call)))
        @test_throws "missing call target" RustCall.rust_impl(@__MODULE__, ex)
    end
end

_rust_crate_expansion(ex) = macroexpand(@__MODULE__, ex; recursive = false)

# The keyword arguments of the `load_crate_bindings` call an expansion makes.
function _load_crate_kwargs(expanded)
    found = Ref{Any}(nothing)
    walk(x) = x isa Expr ? (x.head === :parameters ? (found[] = x) : foreach(walk, x.args)) : nothing
    walk(expanded)
    return Dict(kw.args[1] => kw.args[2] for kw in found[].args if kw isa Expr && kw.head === :kw)
end

@testset "@rust_crate options (#644)" begin
    @testset "an unknown option is refused" begin
        err = try
            _rust_crate_expansion(:(@rust_crate "p" relase = false))
            nothing
        catch e
            e
        end
        @test err !== nothing
        msg = sprint(showerror, err isa LoadError ? err.error : err)
        @test occursin("unknown option `relase`", msg)

        err = try
            _rust_crate_expansion(:(@rust_crate "p" false))
            nothing
        catch e
            e
        end
        @test err !== nothing
        @test occursin("key = value", sprint(showerror, err isa LoadError ? err.error : err))
    end

    @testset "option values are the caller's expressions" begin
        expanded = _rust_crate_expansion(
            :(@rust_crate "p" name = NAME submodule = SUB release = IS_RELEASE cache = USE_CACHE))
        kwargs = _load_crate_kwargs(expanded)
        for (kw, sym) in ((:output_module_name, :NAME), (:submodule_name, :SUB),
                          (:build_release, :IS_RELEASE), (:cache_enabled, :USE_CACHE))
            # Escaped, the expanded name is the caller's bare symbol; unescaped
            # it was resolved to `RustCall.<sym>`.
            @test kwargs[kw] === sym
        end
        # Literal values keep working.
        kwargs = _load_crate_kwargs(_rust_crate_expansion(:(@rust_crate "p" submodule = "B" release = false)))
        @test kwargs[:submodule_name] == "B"
        @test kwargs[:build_release] === false
    end
end

@testset "@rust distinguishes Julia assertions from Rust calls" begin
    for operand in (:(y::Int32), :((x + 1)::Int), :(Base.abs(x)::Int),
                    :((x + 1)::typeof(x)), :(Base.abs(x)::typeof(x)),
                    :(xs[1]::eltype(xs)), :(t.value::typeof(x)), :(y::Core.typeof(x)))
        expr = Expr(:call, :(==), :(f(x)), operand)
        expanded = RustCall.rust_impl(@__MODULE__, expr)
        @test expanded.args[3] == esc(operand)
    end

    for call in (:(lib::f(x)), :((lib::f)(x)), :((lib::f)(x)::Int32))
        comparison = RustCall.rust_impl(@__MODULE__, :(0 < $call <= y))
        @test comparison.args[3].args[1] == RustCall.rust_impl(@__MODULE__, call).args[1]
        @test _rust_callee_strings(comparison) == ["lib", "f"]
    end
    typed = RustCall.rust_impl(@__MODULE__, :(0 < f(x)::typeof(y) <= z))
    @test _rust_callee_strings(typed) == ["", "f"]
    @test typed.args[3].args[6] == esc(:(typeof(y)))
end

@testset "@rust_crate validates options before building" begin
    @test_throws "duplicate option `release`" _rust_crate_expansion(
        :(@rust_crate "p" release = true release = false))
    @test_throws "duplicate option `features`" _rust_crate_expansion(
        :(@rust_crate "p" features = ["a"] features = ["b"]))
    # A caller may define its own String. The default must use RustCall's String.
    kwargs = _load_crate_kwargs(_rust_crate_expansion(:(@rust_crate "p")))
    @test Core.eval(@__MODULE__, :(let String = nothing
        $(kwargs[:features])
    end)) == String[]
end
