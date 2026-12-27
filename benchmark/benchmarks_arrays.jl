# Measure the raw @rust pointer ABI, RustVec ownership, and borrowed RustSlice.
# Run with julia --project=benchmark benchmark/benchmarks_arrays.jl
include(joinpath(@__DIR__, "setup.jl"))

using BenchmarkTools
using RustCall
using RustCall: RustSlice, RustVec, drop!

rust"""
#[no_mangle]
pub extern "C" fn bench_vec_sum_i32(ptr: *const i32, len: usize) -> i32 {
    if len == 0 {
        return 0;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    slice.iter().sum()
}

#[no_mangle]
pub extern "C" fn bench_vec_sum_i64(ptr: *const i64, len: usize) -> i64 {
    if len == 0 {
        return 0;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    slice.iter().sum()
}

#[no_mangle]
pub extern "C" fn bench_vec_sum_f64(ptr: *const f64, len: usize) -> f64 {
    if ptr.is_null() || len == 0 {
        return 0.0;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    slice.iter().sum()
}

#[no_mangle]
pub extern "C" fn bench_vec_max_i32(ptr: *const i32, len: usize) -> i32 {
    if len == 0 {
        return 0;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    *slice.iter().max().unwrap_or(&0)
}

#[no_mangle]
pub extern "C" fn bench_vec_dot_product(ptr1: *const f64, ptr2: *const f64, len: usize) -> f64 {
    if len == 0 {
        return 0.0;
    }
    let slice1 = unsafe { std::slice::from_raw_parts(ptr1, len) };
    let slice2 = unsafe { std::slice::from_raw_parts(ptr2, len) };
    slice1.iter().zip(slice2.iter()).map(|(a, b)| a * b).sum()
}
"""

# Keep Julia storage alive until each raw-pointer call returns.
function rust_sum(v::Vector{Int32})
    GC.@preserve v (@rust bench_vec_sum_i32(pointer(v), Csize_t(length(v)))::Int32)
end

function rust_sum(v::Vector{Int64})
    GC.@preserve v (@rust bench_vec_sum_i64(pointer(v), Csize_t(length(v)))::Int64)
end

function rust_sum(v::Vector{Float64})
    GC.@preserve v (@rust bench_vec_sum_f64(pointer(v), Csize_t(length(v)))::Float64)
end

function rust_maximum(v::Vector{Int32})
    GC.@preserve v (@rust bench_vec_max_i32(pointer(v), Csize_t(length(v)))::Int32)
end

function rust_dot(v::Vector{Float64}, w::Vector{Float64})
    length(v) == length(w) || throw(DimensionMismatch("dot product requires equal lengths"))
    GC.@preserve v w (@rust bench_vec_dot_product(pointer(v), pointer(w), Csize_t(length(v)))::Float64)
end

julia_dot(v, w) = sum(i -> v[i] * w[i], eachindex(v, w))
indexed_sum(v, indices) = sum(i -> v[i], indices)

function iterated_sum(v)
    total = zero(eltype(v))
    for value in v
        total += value
    end
    return total
end

function benchmark_ownership!(suite, input)
    vec = RustVec(input)
    try
        @assert Vector(vec) == input
        @assert sum(vec) == sum(input)
        indices = (1, 500, 100, 700, 200, 800, 300, 900, 400, 1000, 600)
        @assert indexed_sum(vec, indices) == indexed_sum(input, indices)

        group = suite["rustvec_indexing"] = BenchmarkGroup()
        group["sequential"] = @benchmark indexed_sum($vec, 1:length($vec))
        group["julia_vector"] = @benchmark indexed_sum($input, eachindex($input))
        group["scattered"] = @benchmark indexed_sum($vec, $indices)

        group = suite["rustvec_iteration"] = BenchmarkGroup()
        @assert iterated_sum(vec) == sum(input)
        group["for_loop"] = @benchmark iterated_sum($vec)
        group["sum"] = @benchmark sum($vec)
        group["julia_vector"] = @benchmark iterated_sum($input)
        GC.@preserve input begin
            slice = RustSlice(pointer(input), UInt(length(input)))
            @assert sum(slice) == sum(input)
            group["rustslice"] = @benchmark sum($slice)
        end

        group = suite["array_conversion"] = BenchmarkGroup()
        # One allocation per sample. Keep the owner in a slot that the
        # untimed teardown can also access.
        slot = Ref{typeof(vec)}()
        group["julia_to_rustvec"] = @benchmark begin
            $slot[] = RustVec($input)
        end teardown=(drop!($slot[])) evals=1
        group["rustvec_to_julia"] = @benchmark Vector($vec)
        group["rustvec_copy"] = @benchmark RustCall.to_julia_vector($vec)
        group["julia_copy"] = @benchmark copy($input)
    finally
        drop!(vec)
    end
    return suite
end

function benchmark_arrays()
    suite = BenchmarkGroup()
    ints = Int32[1:1000;]
    floats = Float64[1:1000;]
    for (label, v) in (("i32", ints), ("i64", Int64[1:1000;]), ("f64", floats))
        @assert rust_sum(v) == sum(v)
        group = suite["vec_sum_" * label] = BenchmarkGroup()
        group["julia"] = @benchmark sum($v)
        group["rust"] = @benchmark rust_sum($v)
    end

    @assert rust_maximum(ints) == maximum(ints)
    group = suite["vec_max_i32"] = BenchmarkGroup()
    group["julia"] = @benchmark maximum($ints)
    group["rust"] = @benchmark rust_maximum($ints)

    other = floats .* 2.0
    @assert rust_dot(floats, other) == julia_dot(floats, other)
    group = suite["vec_dot_product"] = BenchmarkGroup()
    group["julia"] = @benchmark julia_dot($floats, $other)
    group["rust"] = @benchmark rust_dot($floats, $other)

    if RustCall.is_rust_helpers_available()
        benchmark_ownership!(suite, ints)
    else
        @info "Build RustCall with Pkg.build to include RustVec and RustSlice benchmarks."
    end
    return suite
end

println("Array operations on 1000 elements")
suite = benchmark_arrays()
display(median(suite))
