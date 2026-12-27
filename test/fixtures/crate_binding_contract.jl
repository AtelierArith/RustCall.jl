# Run in a fresh Main so the module visibility checks are independent of
# bindings loaded by other testsets.
using RustCall
using Test

const SampleCrateContract = @rust_crate ARGS[1] name="SampleCrateInjected"

@testset "Top-Level Explicit Binding" begin
    @test SampleCrateContract.add(Int32(2), Int32(3)) == Int32(5)
    @test SampleCrateContract.Point isa DataType
    point = SampleCrateContract.Point(3.0, 4.0)
    @test point isa SampleCrateContract.Point
    point_display = sprint(show, point)
    @test occursin("SampleCrateInjected.Point(", point_display)
    @test !occursin("RustCallCrateRuntime", point_display)
    @test SampleCrateContract.distance_from_origin(point) == 5.0
    @test point.x == 3.0
    # `name=` names the generated module and defines nothing in the
    # caller (#222); `submodule=` is what defines it (#339).
    @test !isdefined(Main, :SampleCrateInjected)
end

@testset "Property Access Syntax" begin
    # Point struct
    p = SampleCrateContract.Point(3.0, 4.0)
    @test p.x ≈ 3.0
    @test p.y ≈ 4.0
    p.x = 10.0
    @test p.x ≈ 10.0
    p.y = 20.0
    @test p.y ≈ 20.0
    @test :x in propertynames(p)
    @test :y in propertynames(p)

    # Counter struct
    c = SampleCrateContract.Counter(Int32(5))
    @test c.value == 5
    c.value = Int32(100)
    @test c.value == 100

    # Rectangle struct
    r = SampleCrateContract.Rectangle(3.0, 4.0)
    @test r.width ≈ 3.0
    @test r.height ≈ 4.0
    r.width = 5.0
    r.height = 6.0
    @test r.width ≈ 5.0
    @test r.height ≈ 6.0
end
