# Run with julia --threads=4 --project=benchmark benchmark/benchmarks_ownership.jl
include(joinpath(@__DIR__, "setup.jl"))

using BenchmarkTools
using RustCall
using RustCall: RustArc, RustBox, RustRc, clone, drop!

RustCall.is_rust_helpers_available() ||
    error("Missing Rust helpers. Run julia --project deps/build.jl from the checkout.")

function clone_and_drop(owner, indices)
    copies = [clone(owner) for _ in indices]
    foreach(drop!, copies)
    return length(copies)
end

# Keep the number of clones constant even when the number of threads does
# not divide the batch size. Join every task before dropping the shared Arc.
function arc_batch(count, workers)
    workers > 0 || throw(ArgumentError("workers must be positive"))
    owner = RustArc(Int32(42))
    try
        workers == 1 && return clone_and_drop(owner, 1:count)
        ntasks = min(count, workers)
        totals = Vector{Int}(undef, ntasks)
        @sync for i in 1:ntasks
            Threads.@spawn totals[i] = clone_and_drop(owner, i:ntasks:count)
        end
        return sum(totals)
    finally
        drop!(owner)
    end
end

function benchmark_ownership()
    suite = BenchmarkGroup()
    allocation = suite["create_and_drop"] = BenchmarkGroup()
    for value in (Int32(42), Int64(42), 3.14, true)
        allocation["RustBox{$(typeof(value))}"] = @benchmark drop!(RustBox($value))
    end
    allocation["RustArc{Float64}"] = @benchmark drop!(RustArc(3.14))

    clones = suite["clone_and_drop"] = BenchmarkGroup()
    for (label, constructor) in (("RustRc", RustRc), ("RustArc", RustArc))
        allocation[label * "{Int32}"] = @benchmark drop!($constructor(Int32(42)))
        owner = constructor(Int32(42))
        try
            clones[label] = @benchmark drop!(clone($owner))
            clones[label * " × 10"] = @benchmark clone_and_drop($owner, 1:10)
        finally
            drop!(owner)
        end
    end

    batch = suite["100_arc_clones"] = BenchmarkGroup()
    batch["single_thread"] = @benchmark arc_batch(100, 1)
    workers = Threads.nthreads()
    if workers > 1
        @assert arc_batch(100, workers) == 100
        batch["$workers threads"] = @benchmark arc_batch(100, $workers)
    else
        @info "Run with --threads=4 to compare concurrent Arc cloning."
    end
    return suite
end

# Sys.maxrss tracks the process peak, including Julia compilation and allocator
# retention. It cannot show whether dropping an object returned memory to Rust.
function peak_rss()
    before = Int(Sys.maxrss())
    for _ in 1:10_000
        drop!(RustBox(Int32(42)))
        for constructor in (RustRc, RustArc)
            owner = constructor(Int32(42))
            other = clone(owner)
            drop!(owner)
            drop!(other)
        end
    end
    after_batches = Int(Sys.maxrss())
    live = [RustArc(Int32(i)) for i in 1:1000]
    with_live_arcs = Int(Sys.maxrss())
    foreach(drop!, live)
    @assert all(RustCall.is_dropped, live)
    return (; before, after_batches, with_live_arcs, after_drop = Int(Sys.maxrss()))
end

println("Ownership benchmarks")
suite = benchmark_ownership()
display(median(suite))
println("Peak process RSS (bytes): ", peak_rss())
