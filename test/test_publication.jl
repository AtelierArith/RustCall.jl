# File publication regressions. Exercise the real paths with tiny, disposable
# payloads. No loader opens the fixture bytes as a shared library.
using RustCall
using Test

include("lease_holder.jl")

function check_directory_collision(publish, path)
    mkpath(path)
    marker = joinpath(path, "keep")
    write(marker, "fixture")
    @test_throws Base.IOError publish()
    @test isfile(marker) && read(marker, String) == "fixture"
    @test !any(endswith(".tmp"), readdir(dirname(path)))
end

@testset "publishing a file preserves directories" begin
    mktempdir() do dir
        built = joinpath(dir, "native" * RustCall.get_library_extension())
        write(built, "library")
        bindings = joinpath(dir, "Bindings.jl")
        check_directory_collision(joinpath(dir, "lib", basename(built))) do
            RustCall._copy_to_relative_lib(built, bindings, "lib")
        end

        # Either the store or the project's copy can be obstructed.
        for block_store in (true, false)
            mktempdir(dir) do project
                stored = joinpath(project, "stored.lock")
                target = joinpath(project, "Cargo.lock")
                good, blocked = block_store ? (target, stored) : (stored, target)
                write(good, "resolution")
                check_directory_collision(blocked) do
                    RustCall._publish_lockfile!(stored, target)
                end
                @test read(good, String) == "resolution"
                @test !ispath(stored * ".claim")
            end
        end

        project = RustCall._new_shaped_project_dir(dir)
        claim = RustCall.generation_lease_path(project)
        mkpath(claim)
        marker = joinpath(claim, "keep")
        write(marker, "lease fixture")
        io = RustCall._publish_shaped_project_lease(dir, project)
        @test isnothing(io)
        io === nothing || close(io)
        @test isfile(marker) && read(marker, String) == "lease fixture"
        @test !any(startswith(".rustcall-lease-"), readdir(dir))

        reserved = RustCall.process_generation_path(built, RustCall.RELOAD_GENERATION[] + 1)
        mkpath(reserved)
        write(joinpath(reserved, "keep"), "directory")
        copied = RustCall.loadable_library_copy(built)
        @test copied != reserved && copied != built
        @test isfile(joinpath(reserved, "keep"))
        @test read(copied, String) == "library"
        empty_dir = mkdir(joinpath(dir, "empty"))
        RustCall._remove_generation_copy(empty_dir)
        @test isdir(empty_dir)
    end
end

@testset "a failed copy releases its generation lease" begin
    mktempdir() do dir
        built = joinpath(dir, "source")
        dest = joinpath(dir, "generation")
        before = length(RustCall._GENERATION_LEASES)
        # Simulate the build output disappearing between isfile and cp.
        for _ in 1:3
            @test_throws ArgumentError RustCall._try_copy_generation(built, dest)
        end
        @test isempty(readdir(dir))
        @test length(RustCall._GENERATION_LEASES) == before

        write(built, "available")
        @test RustCall._try_copy_generation(built, dest)
        @test read(dest, String) == "available"
        if Sys.iswindows()
            @test RustCall._lease_state(dest) === :none
            @test length(RustCall._GENERATION_LEASES) == before
        else
            @test RustCall._lease_state(dest) === :held
            @test length(RustCall._GENERATION_LEASES) == before + 1
        end
    end

    mktempdir() do dir
        # A replacement at the original name is someone else's file.
        dest = joinpath(dir, "replaced")
        replacement = RustCall.generation_lease_path(dest)
        write(replacement, "new owner")
        old = open(joinpath(dir, "old.lease"), "w")
        RustCall._discard_generation_lease(old, dest)
        @test !isopen(old)
        @test read(replacement, String) == "new owner"
    end
end

@testset "every generation candidate must be available" begin
    mktempdir() do dir
        built = joinpath(dir, "generation" * RustCall.get_library_extension())
        write(built, "library")
        # The loop used to skip eight busy leases, then copy to a ninth
        # name without checking whether another process had claimed it.
        start = RustCall.RELOAD_GENERATION[]
        taken = [RustCall.process_generation_path(built, start + i) for i in 1:9]
        if Sys.iswindows()
            # Ownership on Windows is by pid, without advisory locks.
            foreach(p -> write(p, "occupied"), taken)
            @test RustCall.loadable_library_copy(built) == built
            @test all(p -> read(p, String) == "occupied", taken)
            return
        end
        script = """
        using RustCall
        leases = IOStream[]
        for path in $(repr(taken))
            lease = RustCall._acquire_generation_lease(path)
            lease === nothing && (print("nolock"); exit(0))
            @assert lease isa IOStream
            write(lease, "owned")
            flush(lease)
            push!(leases, lease)
        end
        println("ready"); flush(stdout)
        GC.@preserve leases readline(stdin)
        """
        held = with_lease_holder(script) do _
            @test RustCall.loadable_library_copy(built) == built
            @test all(!isfile, taken)
            @test all(p -> read(RustCall.generation_lease_path(p), String) == "owned", taken)
        end
        if held === nothing
            @test_skip "this file system offers no advisory locking"
        end
    end
end

@testset "reject directory inputs without leaving a staged copy" begin
    mktempdir() do dir
        folder = mkdir(joinpath(dir, "library"))
        write(joinpath(folder, "entry"), "fixture")
        target = joinpath(dir, "output")
        @test_throws ArgumentError RustCall._replace_with_copy(folder, target)
        @test_throws ArgumentError RustCall._publish_cache_file(folder, target)
        @test_throws ArgumentError RustCall._private_artifact_copy(folder)
        @test readdir(dir) == ["library"]

        withenv("RUSTCALL_CACHE_DIR" => joinpath(dir, "cache")) do
            RustCall._reset_cache_dir_memo!()
            try
                cache = RustCall.get_cargo_cache_dir()
                before = readdir(cache)
                for source in (folder, joinpath(dir, "missing"))
                    @test_throws ArgumentError RustCall._uncached_library_home(source)
                    @test readdir(cache) == before
                end
            finally
                RustCall._reset_cache_dir_memo!()
            end
        end
    end
end

@testset "library copies keep the bytes across a rebuild" begin
    mktempdir() do dir
        withenv("RUSTCALL_CACHE_DIR" => joinpath(dir, "cache")) do
            RustCall._reset_cache_dir_memo!()
            try
                built = joinpath(dir, "library" * RustCall.get_library_extension())
                payload = joinpath(dir, "payload")
                write(payload, "first")
                # Creating a symlink requires special privileges on Windows.
                if Sys.iswindows()
                    Base.Filesystem.hardlink(payload, built)
                else
                    symlink(basename(payload), built)
                end
                cached = RustCall._publish_cache_file(built, joinpath(dir, "dst", "cached")).path
                relative = RustCall._copy_to_relative_lib(built, joinpath(dir, "api.jl"), "lib")
                uncached = RustCall._uncached_library_home(built)
                private = RustCall._private_artifact_copy(built)
                generation = RustCall.loadable_library_copy(built)
                write(payload, "second")
                @test read(built, String) == "second"
                for path in (cached, relative, uncached, private, generation)
                    @test !islink(path)
                    @test isfile(path) && read(path, String) == "first"
                end
            finally
                RustCall._reset_cache_dir_memo!()
            end
        end
    end
end
