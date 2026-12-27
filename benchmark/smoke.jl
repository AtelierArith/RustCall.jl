# Exercise the documented scripts with small samples. No timing assertions.
# Run with julia --threads=3 --project=benchmark benchmark/smoke.jl
const project_file = joinpath(@__DIR__, "Project.toml")
const original_project = read(project_file)
include(joinpath(@__DIR__, "setup.jl"))

using BenchmarkTools
using RustCall
using Test

module ScalarBench end
module ArrayBench end
module GenericBench end
module OwnershipBench end

let params = BenchmarkTools.DEFAULT_PARAMETERS
    previous = (params.samples, params.seconds, params.evals, params.evals_set)
    try
        params.samples, params.seconds, params.evals, params.evals_set = (2, 0.01, 1, true)
        Base.include(ScalarBench, joinpath(@__DIR__, "benchmarks.jl"))
        Base.include(ArrayBench, joinpath(@__DIR__, "benchmarks_arrays.jl"))
        Base.include(GenericBench, joinpath(@__DIR__, "benchmarks_generics.jl"))
        Base.include(OwnershipBench, joinpath(@__DIR__, "benchmarks_ownership.jl"))
    finally
        params.samples, params.seconds, params.evals, params.evals_set = previous
    end
end

@testset "Benchmark entry points" begin
    @test samefile(pkgdir(RustCall), joinpath(@__DIR__, ".."))
    @test read(project_file) == original_project
    @test ScalarBench.suite["add_i32"]["rust"] isa BenchmarkTools.Trial
    for (group, name) in (("rustvec_indexing", "sequential"), ("rustvec_iteration", "sum"),
                          ("rustvec_iteration", "rustslice"), ("array_conversion", "julia_to_rustvec"))
        @test ArrayBench.suite[group][name] isa BenchmarkTools.Trial
    end
    @test_throws DimensionMismatch ArrayBench.rust_dot([1.0], Float64[])
    @test ArrayBench.rust_dot(Float64[], Float64[]) === 0.0
    @test ArrayBench.rust_maximum(Int32[]) === Int32(0)
    for T in (Int32, Int64, Float64)
        @test ArrayBench.rust_sum(T[]) === zero(T)
    end
    for group in ("identity_i32", "identity_i64", "identity_f64", "add_i32")
        @test GenericBench.suite[group]["rust_generic"] isa BenchmarkTools.Trial
        @test GenericBench.suite[group]["rust_specialized"] isa BenchmarkTools.Trial
    end
    @test GenericBench.generic_add(Int32(4), Int32(5)) === Int32(9)
    @test OwnershipBench.suite["clone_and_drop"]["RustArc"] isa BenchmarkTools.Trial
    @test OwnershipBench.arc_batch(100, 3) == 100
    @test OwnershipBench.arc_batch(2, 4) == 2
end
