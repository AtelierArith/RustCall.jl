# CI runs each CPython version in a fresh process. Require a real wrapper
# even when the default test environment lacks a linkable Python.
using RustCall
using Test
include(joinpath(@__DIR__, "..", "pyo3_task_stack.jl"))

const fixture = joinpath(@__DIR__, "sample_crate_pyo3_only")
const plan = RustCall.pyo3_link_plan(fixture)
@test plan.mode === :link_libpython
@test isdir(plan.rpath)
@test plan.interpreter == ENV["PYO3_PYTHON"]
if Sys.iswindows()
    @test isfile(only(plan.runtime_libraries))
    @test any(endswith(".lib"), readdir(plan.rpath))
end
const M = @rust_crate fixture

function dispatch_error(f)
    try
        f()
    catch e
        return e
    end
    return nothing
end

@testset "CPython 3.14 on Julia tasks ($(only(ARGS)))" begin
    # Direct Rust calls do not initialize Python, even on 3.14.0.
    @test M.add(Int32(2), Int32(3)) == 5
    if only(ARGS) == "refuse"
        @test startswith(plan.interpreter_config, "CPython|3.14.0|")
        # This sequence used to initialize CPython on one stack and abort
        # the process when the constructor ran on another.
        first_call = dispatch_error(M.defaulted)
        on_task = fetch(@async dispatch_error(M.InheritedCounter))
        for err in (first_call, on_task)
            @test err isa RustCall.RustPanicError
            @test occursin("CPython 3.14.0", sprint(showerror, err))
            @test occursin("PYO3_PYTHON", sprint(showerror, err))
        end
        @test M.add(Int32(3), Int32(4)) == 7
        @test M.dropped_inherited() == 0
    else
        @test only(ARGS) == "dispatch"
        @test startswith(plan.interpreter_config, "CPython|3.14.")
        # Initialize on the caller's stack, then switch to another stack.
        @test M.defaulted() == 37
        check_task_stack_drop(M)
    end
end
