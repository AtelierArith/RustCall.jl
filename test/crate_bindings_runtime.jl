# Component tests loaded by test_crate_bindings.jl.

@testset "Crate bindings in a fresh Julia process" begin
    project = dirname(@__DIR__)
    script = joinpath(@__DIR__, "fixtures", "crate_binding_contract.jl")
    # Use the public macro so generated expressions retain their GlobalRefs.
    # A failed assertion or load must fail the parent suite as well.
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project $script $SAMPLE_CRATE_PATH`
    @test success(run(ignorestatus(cmd)))
end

@testset "Result and Option Runtime Wrappers" begin
    if !isdir(SAMPLE_CRATE_PATH)
        @test_skip "Sample crate not found, skipping Result/Option wrapper tests"
        return
    end

    try
        run(pipeline(`$(cargo()) --version`, devnull))
    catch
        @test_skip "Cargo not available, skipping Result/Option wrapper tests"
        return
    end

    let bindings = @rust_crate SAMPLE_CRATE_PATH name="SampleCrateResultOption"
        ok = bindings.safe_divide(10.0, 2.0)
        err = bindings.safe_divide(10.0, 0.0)
        some = bindings.safe_sqrt(4.0)
        none = bindings.safe_sqrt(-1.0)

        @test ok isa RustCall.RustResult{Float64, Int32}
        @test RustCall.is_ok(ok)
        @test RustCall.unwrap(ok) == 5.0

        @test err isa RustCall.RustResult{Float64, Int32}
        @test RustCall.is_err(err)
        @test RustCall.unwrap_or(err, 0.0) == 0.0

        @test some isa RustCall.RustOption{Float64}
        @test RustCall.is_some(some)
        @test RustCall.unwrap(some) == 2.0

        @test none isa RustCall.RustOption{Float64}
        @test RustCall.is_none(none)
        @test RustCall.unwrap_or(none, 0.0) == 0.0
    end
end

@testset "Function Scope Usage" begin
    if !isdir(SAMPLE_CRATE_PATH)
        @test_skip "Sample crate not found, skipping function scope usage tests"
        return
    end

    try
        run(pipeline(`$(cargo()) --version`, devnull))
    catch
        @test_skip "Cargo not available, skipping function scope usage tests"
        return
    end

    function use_bindings_in_function(crate_path)
        bindings = @rust_crate crate_path name="SampleCrateFunctionScope"

        sum_result = bindings.add(Int32(2), Int32(3))
        point_type = bindings.Point
        point = Base.invokelatest(point_type, 3.0, 4.0)
        distance = bindings.distance_from_origin(point)
        original_x = Base.invokelatest(getproperty, point, :x)
        Base.invokelatest(setproperty!, point, :x, 10.0)

        return (sum_result, distance, original_x, Base.invokelatest(getproperty, point, :x))
    end

    @test use_bindings_in_function(SAMPLE_CRATE_PATH) == (Int32(5), 5.0, 3.0, 10.0)
end

# The Julia demo of `test/fixtures/sample_crate_pyo3` is the package
# `examples/SampleCratePyO3.jl`, whose `Pkg.test()` the Examples workflow runs
# in CI; it is no longer run from inside this suite.
