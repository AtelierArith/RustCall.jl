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
popfirst!(LOAD_PATH)
RustCallTestDepot.isolate!()

using RustCall
using ParallelTestRunner

if full_suite
    using PythonCall
    PythonCall.pyimport("numpy")
    ENV["PYO3_PYTHON"] = PythonCall.python_executable_path()
    ENV["RUSTCALL_REQUIRE_TOOLCHAIN"] = "true"
    for suite in ("SERDE", "REGEX", "UUID", "CHRONO", "HEAVY_INTEGRATION")
        ENV["RUSTCALL_RUN_$(suite)_TESTS"] = "true"
    end
end

args = parse_args(filter(!=("--full"), ARGS))
testsuite = find_tests(@__DIR__)
serial_testsuite = Dict{String, Expr}()
# `test_cargo` asserts that one evaluation leaves exactly **one** entry in the
# Cargo cache directory (#287), which only holds if nothing else is writing to
# it at the same time. `test_pyo3_wrapper` builds Cargo projects and caches
# them (#275 Phase 2), so it runs here rather than in the parallel phase.
serial_test_names = ("test_cache", "test_core_api", "test_cargo", "test_pyo3_wrapper",
                     "test_pyo3_host")

for test_name in collect(keys(testsuite))
    basename = split(test_name, '/')[end]
    if !startswith(basename, "test_")
        delete!(testsuite, test_name)
    end
end

if args.list !== nothing
    println("Available tests:")
    for test in sort(collect(keys(testsuite)))
        println(" - $test")
    end
    exit(0)
end

filter_tests!(testsuite, args)

# CI runners with two workers move their longest test files to a second
# runner; all unlisted (including newly added) files stay in shard 1.
# Each runner has its own depot, so the serial cache tests remain isolated.
ci_slow_tests = Set(("test_crate_build_paths", "test_rust_crate_precompile",
                     "test_hot_reload_record", "test_build_env_snapshot",
                     "test_module_name_shadowing", "test_direct_build_target",
                     "test_pyo3_link_plan"))
shard = get(ENV, "RUSTCALL_CI_SHARD", "")
shard in ("", "1", "2") || error("Invalid RUSTCALL_CI_SHARD: $shard")
if !isempty(shard)
    for name in collect(keys(testsuite))
        in_slow_shard = name in ci_slow_tests
        if in_slow_shard != (shard == "2")
            delete!(testsuite, name)
        end
    end
end

# CPython is process-global. A wrapper can initialize it through PyO3, after
# which importing PythonCall in that worker can crash during PythonCall.__init__.
# Give each file that uses the host extension its own interpreter, regardless
# of test ordering or which files ParallelTestRunner schedules together.
const python_host_tests = ("test_pyo3_host", "test_module_name_shadowing",
                           "test_readonly_crate_flavours")
const have_pythoncall = Base.find_package("PythonCall") !== nothing

# Preserve the original result and fail in its own file if a nested test
# skipped or reported a known failure. Test.get_test_counts counts both.
if full_suite
    for (name, body) in testsuite
        needs_host = name in python_host_tests
        testsuite[name] = quote
            # Check worker isolation before any test file imports PythonCall.
            @test RustCall.pyo3_host_available() == $needs_host
            $body
            let counts = Test.get_test_counts(Test.get_testset())
                @test counts.broken + counts.cumulative_broken == 0
            end
        end
    end
end

for test_name in serial_test_names
    if haskey(testsuite, test_name)
        serial_testsuite[test_name] = pop!(testsuite, test_name)
    end
end

# ParallelTestRunner starts each worker with JULIA_NUM_THREADS=1. Forward the
# parent pool size explicitly, including for serial files such as test_cache.
# --jobs controls the number of processes, independently of their threads.
worker_threads = full_suite ? max(2, Threads.nthreads()) : Threads.nthreads()
exeflags = ["--threads=$worker_threads"]
function test_worker(name)
    have_pythoncall && name in python_host_tests || return nothing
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
