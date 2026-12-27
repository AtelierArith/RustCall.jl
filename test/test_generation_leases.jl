# Generation copies across pid namespaces (#321): the copy name carries a
# per-process instance token, and the owner holds `<copy>.lease` locked for
# its whole life, so a sweep in another process — even one whose process
# table cannot see the owner — never takes a live copy for abandoned.
using RustCall
using Test

include("source_helpers.jl")
include("lease_holder.jl")

const _GL_PROJECT = dirname(@__DIR__)

@testset "concurrent first users share one generation token" begin
    # Never reset a token that another test's live copies may still use.
    # Give this child several first-use races, even in single-threaded CI.
    script = raw"""
    using RustCall
    tokens = fill("", Threads.nthreads())
    for _ in 1:256
        RustCall._GENERATION_COPY_INSTANCE[] = ""
        Threads.@threads :static for i in eachindex(tokens)
            tokens[i] = RustCall._generation_copy_instance()
        end
        published = RustCall._GENERATION_COPY_INSTANCE[]
        @assert !isempty(published) && all(==(published), tokens)
    end
    """
    child = `$(Base.julia_cmd()) --startup-file=no --project=$_GL_PROJECT --threads=4`
    @test success(`$child -e $script`)
end

@testset "Only a successful nolock response can skip a lease test" begin
    @test with_lease_holder(identity, "print(\"nolock\")") === nothing
    @test_throws ErrorException with_lease_holder(identity, "print(\"unexpected\")")
    @test_throws Base.ProcessFailedException with_lease_holder(identity, "print(\"nolock\"); exit(23)")
    failed = """
    println("ready"); flush(stdout)
    readline(stdin)
    exit(23)
    """
    @test_throws Base.ProcessFailedException with_lease_holder(identity, failed)
end

@testset "generation copy leases (#321)" begin
    host = RustCall._generation_copy_host()
    instance = RustCall._generation_copy_instance()

    @testset "the name" begin
        # Equal host, pid and generation, different instances: different paths.
        a = RustCall._generation_copy_name("libx", ".so", host, 4242, "0000aaaa", 7)
        b = RustCall._generation_copy_name("libx", ".so", host, 4242, "0000bbbb", 7)
        @test a != b
        @test a == "libx.rustcall.$(host).4242.0000aaaa.7.so"
        @test RustCall.generation_lease_path("/d/libx.rustcall.x.1.a.1.so") == "/d/libx.rustcall.x.1.a.1.so.lease"
        @test length(instance) == RustCall.GENERATION_COPY_INSTANCE_LEN
    end

    @testset "a generation stays live for the life of the process" begin
        mktempdir() do dir
            built = joinpath(dir, "libheld.so")
            write(built, "not a library")
            copied = RustCall.loadable_library_copy(built)
            lease = RustCall.generation_lease_path(copied)
            state = RustCall._lease_state(copied)
            if Sys.iswindows()
                # Windows tracks the owner by pid. No sidecar can obstruct
                # cleanup of a temporary tree once the library is unloaded.
                @test copied != built
                @test state === :none
                @test !isfile(lease)
                RustCall._sweep_stale_generation_copies(built)
                @test isfile(copied)
                rm(copied)
                @test !isfile(copied)
            elseif state === :none
                @test_skip "this file system offers no advisory locking"
            else
                # Held: a second description of the same lease cannot lock it,
                # in this process or in another one.
                @test isfile(lease)
                @test state === :held
                probe = """
                using RustCall
                print(RustCall._lease_state($(repr(copied))))
                """
                out = read(`$(Base.julia_cmd()) --startup-file=no --project=$(_GL_PROJECT) -e $probe`, String)
                @test out == "held"
                # The lease stream is kept by RustCall, not by the caller.
                @test any(io -> io.name == "<file $(lease)>", RustCall._GENERATION_LEASES)
            end
        end
    end

    @testset "a sweep keeps another process's copy until its owner exits" begin
        mktempdir() do dir
            built = joinpath(dir, "libns.so")
            write(built, "not a library")
            # A pid that is gone from *this* process table: an exited child.
            gone = open(`$(Base.julia_cmd()) --startup-file=no -e 0`)
            dead_pid = getpid(gone)
            wait(gone)
            @test !RustCall._process_alive(dead_pid)
            # On Unix a pid in another namespace can look dead here. Only
            # the lease says otherwise. Windows has a shared process table,
            # so use the actual child pid and exercise its fallback instead.
            planted = joinpath(dir, "libns.rustcall.$(host).$(dead_pid).0badcafe.5.so")
            script = """
            using RustCall
            lease = nothing
            if Sys.iswindows()
                path = RustCall.loadable_library_copy($(repr(built)))
            else
                path = $(repr(planted))
                lease = RustCall._acquire_generation_lease(path)
                lease isa IOStream || (print("nolock"); exit(0))
                write(path, "planted")
            end
            println("ready"); println(path); flush(stdout)
            GC.@preserve lease readline(stdin)
            """
            held = with_lease_holder(script) do holder
                path = readline(holder)
                @test isfile(path) && path != built
                if Sys.iswindows()
                    @test RustCall._process_alive(getpid(holder))
                    @test occursin(".$(getpid(holder)).", basename(path))
                    @test RustCall._lease_state(path) === :none
                else
                    @test path == planted
                    @test RustCall._lease_state(path) === :held
                end
                RustCall._sweep_stale_generation_copies(built)
                @test isfile(path)
                @test isfile(RustCall.generation_lease_path(path)) == !Sys.iswindows()
                # Through the public entry point too.
                copied = RustCall.loadable_library_copy(built)
                @test copied != path && isfile(copied) && isfile(path)
                return path
            end
            if held === nothing
                @test_skip "this file system offers no advisory locking"
            else
                path = something(held)
                @test RustCall._lease_state(path) === (Sys.iswindows() ? :none : :free)
                RustCall._sweep_stale_generation_copies(built)
                @test !isfile(path)
                @test !isfile(RustCall.generation_lease_path(path))
            end
            # A copy without a lease is still judged by the process table.
            unleased = joinpath(dir, "libns.rustcall.$(host).$(dead_pid).0badcafe.6.so")
            write(unleased, "no lease")
            RustCall._sweep_stale_generation_copies(built)
            @test !isfile(unleased)
            # ...and one with this process's pid but another instance and no
            # lease stays: from another namespace it could be live.
            twin = joinpath(dir, "libns.rustcall.$(host).$(getpid()).0badcafe.6.so")
            write(twin, "twin")
            RustCall._sweep_stale_generation_copies(built)
            @test isfile(twin)
        end
    end

    @testset "a new generation leaves earlier copies intact" begin
        mktempdir() do dir
            built = joinpath(dir, "libbusy.so")
            write(built, "not a library")
            # Occupy the very next name this process would pick, from another
            # process, then copy: the copy lands on the following generation.
            next = RustCall.process_generation_path(built, RustCall.RELOAD_GENERATION[] + 1)
            if Sys.iswindows()
                # Without namespace collisions Windows uses the next name
                # directly. A second copy must leave the first untouched.
                @test RustCall._acquire_generation_lease(next) === nothing
                @test RustCall.loadable_library_copy(built) == next
                write(built, "new generation")
                newer = RustCall.loadable_library_copy(built)
                @test newer != next && newer != built
                @test read(next, String) == "not a library"
                @test read(newer, String) == "new generation"
                return
            end
            script = """
            using RustCall
            lease = RustCall._acquire_generation_lease($(repr(next)))
            lease isa IOStream || (print("nolock"); exit(0))
            println("ready"); flush(stdout)
            GC.@preserve lease readline(stdin)
            """
            held = with_lease_holder(script) do _
                copied = RustCall.loadable_library_copy(built)
                @test copied != next
                @test isfile(copied)
                @test !isfile(next)
            end
            if held === nothing
                @test_skip "this file system offers no advisory locking"
            end
        end
    end

    @testset "the source keeps the order: lease before copy, sweep before both" begin
        src = read_source_tree(joinpath(_GL_PROJECT, "src", "loading", "loadpolicy.jl"))
        body = src[findfirst("function loadable_library_copy", src)[1]:end]
        @test findfirst("_sweep_stale_generation_copies(built)", body)[1] <
              findfirst("_acquire_generation_lease(copy_path)", body)[1] <
              findfirst("_copy_artifact_file(built, copy_path)", body)[1]
    end
end
