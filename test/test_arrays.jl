# Tests for array and collection types (RustVec, RustSlice)

using RustCall
using Test

@testset "Array and Collection Types" begin
    @testset "Iterator and conversion interfaces" begin
        for V in (RustCall.RustVec{Int32}, RustCall.RustSlice{Int32})
            @test Base.IteratorSize(V) == Base.HasLength()
            @test Base.IteratorEltype(V) == Base.HasEltype()
            @test eltype(V) == Int32
            @test hasmethod(iterate, Tuple{V})
            @test hasmethod(iterate, Tuple{V, Int})
        end
        @test hasmethod(Vector, Tuple{RustCall.RustVec{Int32}})
        @test hasmethod(collect, Tuple{RustCall.RustVec{Int32}})
    end

    @testset "RustSlice indexing and iteration" begin
        data = Int32[1, 2, 3, 4, 5]
        GC.@preserve data begin
            slice = RustCall.RustSlice{Int32}(pointer(data), UInt(length(data)))
            @test length(slice) == 5
            @test slice[1] == 1
            @test slice[5] == 5
            @test collect(slice) == data
            for i in (-1, 0, 6)
                @test_throws BoundsError slice[i]
            end
        end
    end

    @testset "RustVec isbitstype validation" begin
        # isbits types should work
        @test_nowarn RustCall.RustVec{Int32}(C_NULL, UInt(0), UInt(0))
        @test_nowarn RustCall.RustVec{Float64}(C_NULL, UInt(0), UInt(0))

        # Non-isbits types should be rejected
        @test_throws ErrorException RustCall.RustVec{String}(C_NULL, UInt(0), UInt(0))
        @test_throws ErrorException RustCall.RustVec{Any}(C_NULL, UInt(0), UInt(0))
        @test_throws ErrorException RustCall.RustVec{Vector{Int}}(C_NULL, UInt(0), UInt(0))
    end

    @testset "RustVec Type Constructors" begin
        # Test generic constructor handles all supported types via type inference
        # The generic RustVec(v::Vector{T}) where T handles these automatically
        @test hasmethod(RustCall.RustVec, Tuple{Vector{Int32}})
        @test hasmethod(RustCall.RustVec, Tuple{Vector{Int64}})
        @test hasmethod(RustCall.RustVec, Tuple{Vector{Float32}})
        @test hasmethod(RustCall.RustVec, Tuple{Vector{Float64}})
    end

    if !RustCall.is_rust_helpers_available()
        @test_throws ErrorException RustCall.RustVec(Int32[1, 2, 3])
    else
        @testset "RustVec Full Integration" begin
            @testset "Empty RustVec{$T}" for T in (Int32, Int64, Float32, Float64)
                vec = RustCall.RustVec(T[])
                try
                    @test RustCall.is_valid(vec)
                    @test !RustCall.is_dropped(vec)
                    @test isempty(vec)
                    @test iterate(vec) === nothing
                    @test Vector(vec) == T[]
                    @test collect(vec) == T[]
                    @test RustCall.to_julia_vector(vec) == T[]
                    dest = T[7]
                    @test RustCall.copy_to_julia!(vec, dest) == 0
                    @test dest == T[7]
                    @test_throws BoundsError vec[1]
                    @test_throws BoundsError vec[1] = T(2)
                    @test_throws BoundsError RustCall.rust_vec_get(vec, 0)
                    @test_throws BoundsError RustCall.rust_vec_set!(vec, 0, T(2))
                    @test push!(vec, T(42)) === vec
                    @test vec[1] == T(42)
                    @test RustCall.copy_to_julia!(vec, T[]) == 0
                    @test RustCall.to_julia_vector(vec) == T[42]
                finally
                    RustCall.drop!(vec)
                end
                @test RustCall.is_dropped(vec)
                @test !RustCall.is_valid(vec)
                @test_throws ErrorException push!(vec, T(9))

                empty_vec = RustCall.create_rust_vec(T[])
                RustCall.drop!(empty_vec)
                @test RustCall.is_dropped(empty_vec)
                @test_throws ErrorException Vector(empty_vec)
                @test_throws ErrorException iterate(empty_vec)
            end

            @testset "Vector to RustVec{$T} round trip" for T in (Int32, Int64, Float32, Float64)
                input = T[1, 2, 3, 4, 5]
                vec = RustCall.RustVec(input)
                try
                    @test RustCall.is_valid(vec)
                    @test length(vec) == 5
                    @test vec[1] == 1 && vec[5] == 5
                    @test Vector(vec) == input
                    @test [v for v in vec] == input
                    @test sum(vec) == sum(input)
                    for i in (-1, 0, 6)
                        @test_throws BoundsError vec[i]
                        @test_throws BoundsError vec[i] = T(2)
                    end
                    vec[1] = T(9)
                    @test input[1] == 1
                    @test collect(vec) == T[9, 2, 3, 4, 5]
                finally
                    RustCall.drop!(vec)
                end
                @test_throws ErrorException vec[1]
                @test_throws ErrorException vec[1] = T(42)
                @test_throws ErrorException Vector(vec)
                @test_throws ErrorException collect(vec)
                @test_throws ErrorException iterate(vec)
                @test_throws ErrorException iterate(vec, 2)
                @test_throws ErrorException sum(vec)
            end

            @testset "create_rust_vec" begin
                # Int32
                julia_vec = Int32[1, 2, 3, 4, 5]
                rust_vec = RustCall.create_rust_vec(julia_vec)
                @test length(rust_vec) == 5
                @test !rust_vec.dropped
                RustCall.drop!(rust_vec)
                @test rust_vec.dropped

                # Int64
                julia_vec64 = Int64[10, 20, 30]
                rust_vec64 = RustCall.create_rust_vec(julia_vec64)
                @test length(rust_vec64) == 3
                RustCall.drop!(rust_vec64)

                # Float32
                julia_vecf32 = Float32[1.0f0, 2.0f0, 3.0f0]
                rust_vecf32 = RustCall.create_rust_vec(julia_vecf32)
                @test length(rust_vecf32) == 3
                RustCall.drop!(rust_vecf32)

                # Float64
                julia_vecf64 = [1.0, 2.0, 3.0]
                rust_vecf64 = RustCall.create_rust_vec(julia_vecf64)
                @test length(rust_vecf64) == 3
                RustCall.drop!(rust_vecf64)
            end

            @testset "RustVec finalizer calls Rust drop" begin
                rust_vec = RustCall.create_rust_vec(Int32[1, 2, 3])
                @test !rust_vec.dropped
                finalize(rust_vec)
                @test rust_vec.dropped
                @test rust_vec.ptr == C_NULL
            end

            @testset "rust_vec_get and rust_vec_set!" begin
                julia_vec = Int32[10, 20, 30, 40, 50]
                rust_vec = RustCall.create_rust_vec(julia_vec)

                # Test get (0-indexed)
                @test RustCall.rust_vec_get(rust_vec, 0) == 10
                @test RustCall.rust_vec_get(rust_vec, 2) == 30
                @test RustCall.rust_vec_get(rust_vec, 4) == 50

                # Test bounds error
                @test_throws BoundsError RustCall.rust_vec_get(rust_vec, 5)
                @test_throws BoundsError RustCall.rust_vec_get(rust_vec, -1)

                # Test set (0-indexed)
                @test RustCall.rust_vec_set!(rust_vec, 0, Int32(100))
                @test RustCall.rust_vec_get(rust_vec, 0) == 100

                @test RustCall.rust_vec_set!(rust_vec, 4, Int32(500))
                @test RustCall.rust_vec_get(rust_vec, 4) == 500

                RustCall.drop!(rust_vec)
            end

            @testset "copy_to_julia!" begin
                julia_vec = Int32[1, 2, 3, 4, 5]
                rust_vec = RustCall.create_rust_vec(julia_vec)

                # Copy to exact-size array
                dest = Vector{Int32}(undef, 5)
                copied = RustCall.copy_to_julia!(rust_vec, dest)
                @test copied == 5
                @test dest == julia_vec

                # Copy to smaller array
                small_dest = Vector{Int32}(undef, 3)
                copied_small = RustCall.copy_to_julia!(rust_vec, small_dest)
                @test copied_small == 3
                @test small_dest == Int32[1, 2, 3]

                # Copy to larger array (only fills first 5)
                large_dest = Vector{Int32}(undef, 10)
                fill!(large_dest, Int32(0))
                copied_large = RustCall.copy_to_julia!(rust_vec, large_dest)
                @test copied_large == 5
                @test large_dest[1:5] == julia_vec
                @test large_dest[6:10] == zeros(Int32, 5)

                RustCall.drop!(rust_vec)
            end

            @testset "to_julia_vector" begin
                julia_vec = Int32[100, 200, 300]
                rust_vec = RustCall.create_rust_vec(julia_vec)

                result = RustCall.to_julia_vector(rust_vec)
                @test result == julia_vec
                @test typeof(result) == Vector{Int32}

                RustCall.drop!(rust_vec)
            end

            @testset "push!" begin
                julia_vec = Int32[1, 2, 3]
                rust_vec = RustCall.create_rust_vec(julia_vec)

                @test length(rust_vec) == 3

                # Push elements
                push!(rust_vec, Int32(4))
                @test length(rust_vec) == 4

                push!(rust_vec, Int32(5))
                @test length(rust_vec) == 5

                # Verify contents
                result = RustCall.to_julia_vector(rust_vec)
                @test result == Int32[1, 2, 3, 4, 5]

                RustCall.drop!(rust_vec)
            end

            @testset "Multiple Types Operations" begin
                # Int64
                vec64 = RustCall.create_rust_vec(Int64[100, 200, 300])
                @test RustCall.rust_vec_get(vec64, 1) == 200
                RustCall.rust_vec_set!(vec64, 1, Int64(999))
                @test RustCall.rust_vec_get(vec64, 1) == 999
                RustCall.drop!(vec64)

                # Float32
                vecf32 = RustCall.create_rust_vec(Float32[1.5f0, 2.5f0])
                @test RustCall.rust_vec_get(vecf32, 0) ≈ 1.5f0
                push!(vecf32, Float32(3.5))
                @test length(vecf32) == 3
                RustCall.drop!(vecf32)

                # Float64
                vecf64 = RustCall.create_rust_vec([1.1, 2.2, 3.3])
                @test RustCall.rust_vec_get(vecf64, 2) ≈ 3.3
                result = RustCall.to_julia_vector(vecf64)
                @test result ≈ [1.1, 2.2, 3.3]
                RustCall.drop!(vecf64)
            end

            @testset "Memory Safety" begin
                # Create and drop many vectors
                for i in 1:100
                    v = RustCall.create_rust_vec(Int32[i, i+1, i+2])
                    @test length(v) == 3
                    RustCall.drop!(v)
                    @test v.dropped
                end

                # Test error on dropped vec operations
                v = RustCall.create_rust_vec(Int32[1, 2, 3])
                RustCall.drop!(v)
                @test_throws ErrorException RustCall.rust_vec_get(v, 0)
                @test_throws ErrorException RustCall.rust_vec_set!(v, 0, Int32(1))
                @test_throws ErrorException RustCall.to_julia_vector(v)
            end
        end
    end
end
