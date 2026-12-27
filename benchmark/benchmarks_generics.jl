# Compare an inline generic Rust call with a concrete Rust function and Julia.
# Run with julia --project=benchmark benchmark/benchmarks_generics.jl
include(joinpath(@__DIR__, "setup.jl"))

using BenchmarkTools
using RustCall

rust"""
pub fn bench_generic_identity<T: Copy>(x: T) -> T { x }
pub fn bench_generic_add<T: Copy + std::ops::Add<Output = T>>(a: T, b: T) -> T { a + b }

#[no_mangle]
pub extern "C" fn bench_identity_i32(x: i32) -> i32 { x }
#[no_mangle]
pub extern "C" fn bench_identity_i64(x: i64) -> i64 { x }
#[no_mangle]
pub extern "C" fn bench_identity_f64(x: f64) -> f64 { x }
#[no_mangle]
pub extern "C" fn bench_add_i32(a: i32, b: i32) -> i32 { a + b }
"""

generic_identity(x::T) where {T} = @rust bench_generic_identity(x)::T
generic_add(a::T, b::T) where {T} = @rust bench_generic_add(a, b)::T
specialized_identity(x::Int32) = @rust bench_identity_i32(x)::Int32
specialized_identity(x::Int64) = @rust bench_identity_i64(x)::Int64
specialized_identity(x::Float64) = @rust bench_identity_f64(x)::Float64
specialized_add(a::Int32, b::Int32) = @rust bench_add_i32(a, b)::Int32

# BenchmarkTools warms up the expression before sampling. Time the first
# invocation separately. It includes Julia compilation and may hit a disk cache.
first_call = @timed generic_identity(Int32(42))
@assert first_call.value === Int32(42)
println("First generic Int32 call in this process (ms): ", 1000 * first_call.time)

function benchmark_generics()
    suite = BenchmarkGroup()
    for (label, x) in (("i32", Int32(42)), ("i64", Int64(42)), ("f64", 42.0))
        @assert generic_identity(x) === x
        @assert specialized_identity(x) === x
        group = suite["identity_" * label] = BenchmarkGroup()
        group["julia"] = @benchmark identity($x)
        group["rust_generic"] = @benchmark generic_identity($x)
        group["rust_specialized"] = @benchmark specialized_identity($x)
    end

    a, b = Int32(10), Int32(20)
    @assert generic_add(a, b) === a + b
    @assert specialized_add(a, b) === a + b
    group = suite["add_i32"] = BenchmarkGroup()
    group["julia"] = @benchmark $a + $b
    group["rust_generic"] = @benchmark generic_add($a, $b)
    group["rust_specialized"] = @benchmark specialized_add($a, $b)
    return suite
end

println("Warm identity and addition calls")
suite = benchmark_generics()
display(median(suite))
