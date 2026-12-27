# --full opts into PythonCall and network tests without changing the default
# package test environment. Resolve the optional environment before isolation
# so it is reusable across runs.
full_suite = "--full" in ARGS
if full_suite
    using Pkg
    Pkg.activate(joinpath(@__DIR__, "full"))
    Pkg.instantiate()
end

# Isolate Scratch caches before importing RustCall, including direct file runs.
# The support directory is an implicit test-only environment, not a dependency.
pushfirst!(LOAD_PATH, joinpath(@__DIR__, "support"))
using RustCallTestDepot
import RustCallTestPlan
popfirst!(LOAD_PATH)
RustCallTestDepot.isolate!()

using RustCall
using ParallelTestRunner

args = parse_args(filter(!=("--full"), ARGS))
catalog = find_tests(@__DIR__)
filter!(entry -> startswith(basename(first(entry)), "test_"), catalog)

if args.list !== nothing
    println("Available tests:")
    for test in sort(collect(keys(catalog)))
        println(" - $test")
    end
    exit(0)
end

full_suite && RustCallTestPlan.check_prefixes(keys(catalog), args.positionals)
filter_tests!(catalog, args)
shard = get(ENV, "RUSTCALL_CI_SHARD", "")
testsuite, serial_testsuite = RustCallTestPlan.partition(catalog, shard; require_tests = full_suite)

if full_suite
    using PythonCall
    PythonCall.pyimport("numpy")
    ENV["PYO3_PYTHON"] = PythonCall.python_executable_path()
    ENV["RUSTCALL_REQUIRE_TOOLCHAIN"] = "true"
    for suite in ("SERDE", "REGEX", "UUID", "CHRONO", "HEAVY_INTEGRATION")
        ENV["RUSTCALL_RUN_$(suite)_TESTS"] = "true"
    end
end

# Preserve the original result and fail in its own file if a nested test
# skipped or reported a known failure. Test.get_test_counts counts both.
if full_suite
    for suite in (testsuite, serial_testsuite), (name, body) in suite
        needs_host = name in RustCallTestPlan.PYTHON_HOST
        suite[name] = quote
            # Check worker isolation before any test file imports PythonCall.
            @test RustCall.pyo3_host_available() == $needs_host
            $body
            let counts = Test.get_test_counts(Test.get_testset())
                @test counts.broken + counts.cumulative_broken == 0
            end
        end
    end
end

# ParallelTestRunner starts each worker with JULIA_NUM_THREADS=1. Forward the
# parent pool size explicitly, including for serial files such as test_cache.
# --jobs controls the number of processes, independently of their threads.
worker_threads = full_suite ? max(2, Threads.nthreads()) : Threads.nthreads()
exeflags = ["--threads=$worker_threads"]
const have_pythoncall = Base.find_package("PythonCall") !== nothing
function test_worker(name)
    have_pythoncall && name in RustCallTestPlan.PYTHON_HOST || return nothing
    # Custom workers need the same flags as the shared worker pool.
    return addworker(; exeflags, init_worker_code = :(import PythonCall))
end

init_code = quote
    using Test
    using RustCall
    # A lost flag would silently skip the concurrency tests in the 4-thread CI job.
    @test Threads.nthreads() == $worker_threads
end

parallel_error = Ref{Any}(nothing)
serial_error = Ref{Any}(nothing)

if !isempty(testsuite)
    try
        runtests(RustCall, args; testsuite, init_code, exeflags, test_worker)
    catch err
        err isa InterruptException && rethrow()
        parallel_error[] = err
    end
end

if !isempty(serial_testsuite)
    serial_argv = String["--jobs=1"]
    args.verbose !== nothing && push!(serial_argv, "--verbose")
    args.quickfail !== nothing && push!(serial_argv, "--quickfail")
    append!(serial_argv, args.positionals)
    serial_args = parse_args(serial_argv)
    try
        runtests(RustCall, serial_args; testsuite=serial_testsuite, init_code, exeflags, test_worker)
    catch err
        err isa InterruptException && rethrow()
        serial_error[] = err
    end
end

if parallel_error[] !== nothing && serial_error[] !== nothing
    throw(CompositeException(Any[parallel_error[], serial_error[]]))
elseif parallel_error[] !== nothing
    throw(parallel_error[])
elseif serial_error[] !== nothing
    throw(serial_error[])
end
