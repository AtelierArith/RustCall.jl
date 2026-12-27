using Test

pushfirst!(LOAD_PATH, joinpath(@__DIR__, "support"))
import RustCallTestPlan as Plan
popfirst!(LOAD_PATH)

@testset "A full run must select real tests" begin
    suite = Dict("test_cache" => 1, "test_crate_build_paths" => 2, "test_new" => 3)
    @test isnothing(Plan.check_prefixes(keys(suite), ["test_c", "!test_cache"]))
    @test_throws ArgumentError Plan.check_prefixes(keys(suite), ["test_missing"])
    @test_throws ArgumentError Plan.check_prefixes(keys(suite), ["test_c", "test_typo"])
    @test_throws ArgumentError Plan.partition(empty(suite), ""; require_tests = true)
    @test_throws ArgumentError Plan.partition(Dict("test_cache" => 1), "2"; require_tests = true)
    @test_throws ArgumentError Plan.partition(suite, "3")
    @test Plan.partition(suite, "1") == (Dict("test_new" => 3), Dict("test_cache" => 1))
    @test Plan.partition(suite, "2") == (Dict("test_crate_build_paths" => 2), empty(suite))
    @test length(suite) == 3
end

@testset "Each test file runs once across both CI shards" begin
    suite = Dict(splitext(file)[1] => file for file in readdir(@__DIR__)
                 if startswith(file, "test_") && endswith(file, ".jl"))
    for group in (Plan.SERIAL, Plan.SHARD_TWO, Plan.PYTHON_HOST)
        @test allunique(group)
        @test isempty(setdiff(group, keys(suite)))
    end
    parallel, serial = Plan.partition(suite, "")
    @test Set(keys(serial)) == Set(Plan.SERIAL)
    @test merge(parallel, serial) == suite
    @test isempty(intersect(keys(parallel), keys(serial)))
    first = Plan.partition(suite, "1")
    second = Plan.partition(suite, "2")
    @test first[2] == serial
    @test isempty(second[2])
    @test Set(keys(second[1])) == Set(Plan.SHARD_TWO)
    for (whole, a, b) in zip((parallel, serial), first, second)
        @test merge(a, b) == whole
        @test isempty(intersect(keys(a), keys(b)))
    end
end
