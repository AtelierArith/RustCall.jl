# Tests for hot reload functionality

using Test
using RustCall
using RustToolChain: cargo

# Path to the sample crate
const SAMPLE_CRATE_PATH = joinpath(@__DIR__, "fixtures", "sample_crate")

@testset "Hot Reload" begin

    @testset "File discovery" begin
        if !isdir(SAMPLE_CRATE_PATH)
            @test_skip "Sample crate not found, skipping file discovery tests"
            return
        end

        # Test finding Rust source files
        files = RustCall.find_rust_source_files(SAMPLE_CRATE_PATH)
        @test !isempty(files)
        @test all(f -> endswith(f, ".rs"), files)
        @test any(f -> endswith(f, "lib.rs"), files)
    end

    @testset "File modification time" begin
        # Test getting modification time
        mtime = RustCall.get_file_mtime(@__FILE__)
        @test mtime > 0.0

        # Non-existent file should return 0.0
        @test RustCall.get_file_mtime("/nonexistent/file.rs") == 0.0
    end

    @testset "Hot reload state" begin
        # Test creating a hot reload state
        state = RustCall.HotReloadState(
            "/tmp/test_crate",
            "/tmp/lib.so",
            "TestLib",
            ["/tmp/test_crate/src/lib.rs"],
            Dict{String, Float64}(),
            nothing,
            false,
            nothing
        )

        # The record keeps the crate as an absolute path (`crate_build_record`),
        # which on Windows is `\\tmp\\test_crate`.
        @test state.crate_path == abspath("/tmp/test_crate")
        @test state.lib_name == "TestLib"
        @test !state.enabled
    end

    @testset "a watcher outlives its caller's log capture" begin
        # Documenter captures each expression separately. Its temporary log
        # stream can be closed before the new task writes even its first line.
        mktempdir() do dir
            state = RustCall.HotReloadState(dir, "", "CapturedWatcher", String[],
                                            Dict{String, Float64}(), nothing, true, nothing)
            caller = Test.TestLogger()
            scans = RustCall.source_scan_count()
            task = Base.CoreLogging.with_logger(caller) do
                watcher = RustCall.start_watch_task(state; interval = 0.01, poll = true)
                @test Base.CoreLogging.current_logger() === caller
                watcher
            end
            try
                @test timedwait(() -> RustCall.source_scan_count() > scans || istaskdone(task),
                                10.0) == :ok
                @test RustCall.source_scan_count() > scans
                @test !istaskdone(task)
            finally
                RustCall.stop_watch_task(state)
            end
            @test istaskdone(task) && !istaskfailed(task)
            @test isempty(caller.logs)
        end
    end

    @testset "Hot reload registry" begin
        # Clear the registry first
        empty!(RustCall.HOT_RELOAD_REGISTRY)

        # Initially no crates should be registered
        @test isempty(RustCall.list_hot_reload_crates())

        # Test global enable/disable
        RustCall.set_hot_reload_global(true)
        @test RustCall.HOT_RELOAD_ENABLED[]

        RustCall.set_hot_reload_global(false)
        @test !RustCall.HOT_RELOAD_ENABLED[]

        # Re-enable for other tests
        RustCall.set_hot_reload_global(true)
    end

    @testset "Library filename (#649)" begin
        # The file a reload's build is found at: `get_project_lib_name`, which
        # spells it with the one cdylib name of `src/native_layout.jl` — no
        # `lib` prefix on Windows, where Cargo writes `name.dll`.
        mktempdir() do dir
            project = RustCall.CargoProject("my-rust-crate", "0.1.0", RustCall.DependencySpec[],
                                            "2021", dir)
            filename = RustCall.get_project_lib_name(project)
            @test filename == RustCall._cdylib_filename("my_rust_crate")
            if Sys.iswindows()
                @test filename == "my_rust_crate.dll"
            elseif Sys.isapple()
                @test filename == "libmy_rust_crate.dylib"
            else
                @test filename == "libmy_rust_crate.so"
            end
            # `[lib] name` decides when the manifest sets one.
            write(joinpath(dir, "Cargo.toml"),
                  "[package]\nname = \"my-rust-crate\"\nversion = \"0.1.0\"\n\n[lib]\nname = \"other\"\n")
            @test RustCall.get_project_lib_name(project) == RustCall._cdylib_filename("other")
            @test RustCall.get_built_library_path(project, true; target_directory = dir) ==
                  joinpath(dir, "release", RustCall._cdylib_filename("other"))
        end
    end

    @testset "is_hot_reload_enabled" begin
        # Clear registry
        empty!(RustCall.HOT_RELOAD_REGISTRY)

        # Non-registered crate should return false
        @test !RustCall.is_hot_reload_enabled("NonExistentLib")
    end

    @testset "Per-library reload lock" begin
        # Verify _get_reload_lock returns a ReentrantLock
        lock1 = RustCall._get_reload_lock("test_lib_a")
        @test lock1 isa ReentrantLock

        # Same library name returns the same lock instance
        lock2 = RustCall._get_reload_lock("test_lib_a")
        @test lock1 === lock2

        # Different library names return different locks
        lock3 = RustCall._get_reload_lock("test_lib_b")
        @test lock1 !== lock3

        # Clean up
        lock(RustCall.RELOAD_LOCKS_LOCK) do
            delete!(RustCall.RELOAD_LOCKS, "test_lib_a")
            delete!(RustCall.RELOAD_LOCKS, "test_lib_b")
        end
    end

    @testset "Per-library lock serializes reload across tasks" begin
        # Verify that acquiring the lock blocks other tasks.
        #
        # No fixed sleep is used to establish state (#259): the task announces
        # that it is about to take the lock through a channel, and the test
        # then asserts that it does *not* get through within a generous
        # window. A timeout asserting an absence is sound where a fixed sleep
        # asserting a presence is a race. The far side is deterministic —
        # `wait(t)` returns when the task really has run.
        lib_lock = RustCall._get_reload_lock("test_serialization")
        order = Int[]
        about_to_lock = Channel{Nothing}(1)
        # `try` opens a scope, so the task handle is bound outside it.
        t = nothing

        lock(lib_lock)
        try
            t = @async begin
                put!(about_to_lock, nothing)
                lock(lib_lock)
                try
                    push!(order, 2)
                finally
                    unlock(lib_lock)
                end
            end

            take!(about_to_lock)
            # The task is blocked on the lock we hold, so it must not push
            # within the window; `:timed_out` is the passing outcome.
            @test timedwait(() -> !isempty(order), 1.0) === :timed_out
            push!(order, 1)
        finally
            unlock(lib_lock)
        end

        wait(t)
        @test order == [1, 2]

        # Clean up
        lock(RustCall.RELOAD_LOCKS_LOCK) do
            delete!(RustCall.RELOAD_LOCKS, "test_serialization")
        end
    end

end

# Integration tests with actual crate (slower)
@testset "Hot Reload Integration" begin
    if !isdir(SAMPLE_CRATE_PATH)
        @test_skip "Sample crate not found, skipping hot reload integration tests"
        return
    end

    # Check if cargo is available
    try
        run(pipeline(`$(cargo()) --version`, devnull))
    catch
        @test_skip "Cargo not available, skipping hot reload integration tests"
        return
    end

    @testset "Enable and disable hot reload" begin
        # Clear registry
        empty!(RustCall.HOT_RELOAD_REGISTRY)

        try
            # Enable hot reload
            state = RustCall.enable_hot_reload("SampleCrateHotReload", SAMPLE_CRATE_PATH)

            @test state !== nothing
            @test state.enabled
            @test haskey(RustCall.HOT_RELOAD_REGISTRY, "SampleCrateHotReload")
            @test RustCall.is_hot_reload_enabled("SampleCrateHotReload")
            @test "SampleCrateHotReload" in RustCall.list_hot_reload_crates()

            @testset "duplicate enables share one watcher (#251)" begin
                original_task = state.watch_task
                again = @test_logs (:warn, "Hot reload already enabled for SampleCrateHotReload") begin
                    RustCall.enable_hot_reload("SampleCrateHotReload", SAMPLE_CRATE_PATH)
                end
                @test again === state
                @test again.watch_task === original_task
            end

            # Disable hot reload
            RustCall.disable_hot_reload("SampleCrateHotReload")

            @test !RustCall.HOT_RELOAD_REGISTRY["SampleCrateHotReload"].enabled

        finally
            # Clean up
            RustCall.disable_all_hot_reload()
            empty!(RustCall.HOT_RELOAD_REGISTRY)
        end
    end

    @testset "racing enables publish only one watcher (#251)" begin
        name = "ConcurrentWatcherState"
        ready = Channel{Nothing}(8)
        start = Channel{Nothing}(8)
        workers = map(1:8) do _
            Threads.@spawn begin
                put!(ready, nothing)
                take!(start)
                RustCall.enable_hot_reload(name, SAMPLE_CRATE_PATH; interval = 0.01, poll = true)
            end
        end
        try
            foreach(_ -> take!(ready), 1:8)
            foreach(_ -> put!(start, nothing), 1:8)
            states = fetch.(workers)
            state = first(states)
            @test all(s -> s === state, states)
            @test state === RustCall.HOT_RELOAD_REGISTRY[name]
            watcher = state.watch_task
            @test watcher isa Task
            RustCall.disable_hot_reload(name)
            @test istaskdone(watcher)
            @test state.watch_task === nothing && !state.enabled
            # A delayed start must not revive a state a concurrent stop disabled.
            @test RustCall.start_watch_task(state; interval = 0.01, poll = true) === nothing
            @test state.watch_task === nothing
        finally
            RustCall.disable_hot_reload(name)
            delete!(RustCall.HOT_RELOAD_REGISTRY, name)
        end
    end

    # #279 follow-up: unloading a library drops its name-to-symbol mappings, so
    # a reload has to rebuild them from a fresh scan of the crate. Without that,
    # the first reload leaves `get_function_pointer(lib, "f")` hunting for the
    # symbol `f` while the rebuilt library exports `rustcall_f`.
    @testset "reload restores the name -> symbol mappings (#279)" begin
        empty!(RustCall.HOT_RELOAD_REGISTRY)
        lib_name = "SampleCrateSymbols"

        # A `#[julia]` function the sample crate exports under a prefixed symbol.
        attributed = RustCall.scan_crate(SAMPLE_CRATE_PATH).julia_functions
        sig = first(f for f in attributed if !f.is_generic && f.exported)
        @test sig.symbol == "rustcall_" * sig.name

        try
            state = RustCall.enable_hot_reload(lib_name, SAMPLE_CRATE_PATH)
            @test state !== nothing

            # Metadata a previous build of this library left behind: a
            # function that no longer exists, and a return-type hint for it.
            # The reload rebuilds the tables from the rescanned manifest, so
            # both must be gone afterwards (#279).
            lock(RustCall.REGISTRY_LOCK) do
                RustCall.FUNCTION_SYMBOLS_BY_LIB[(lib_name, "ghost_fn")] = "rustcall_ghost_fn"
                RustCall.FUNCTION_RETURN_TYPES_BY_LIB[(lib_name, "ghost_fn")] = Int32
                # A stale hint for a function that *does* still exist, under a
                # type the crate never declared.
                RustCall.FUNCTION_RETURN_TYPES_BY_LIB[(lib_name, sig.name)] = Bool
            end

            # Whatever the enable path left behind, a reload must end with the
            # mappings in place next to the new handle. `trigger_reload`
            # returns only after the swap has committed, so its answer is what
            # says the assertions below are allowed to run: a `false` here
            # means the transaction rolled back and the *old* registration is
            # still installed, which is a different (also legal) state.
            @test RustCall.trigger_reload(lib_name) == true

            # The stale entries are gone.
            @test RustCall.exported_symbol(lib_name, "ghost_fn") == "ghost_fn"
            @test RustCall.get_function_return_type(lib_name, "ghost_fn") === nothing
            # ... and the surviving function's hint was rebuilt, not kept.
            @test RustCall.get_function_return_type(lib_name, sig.name) !== Bool

            # Handle, symbol mapping and function pointer are read under ONE
            # lookup: they are published by the same transaction, so a reader
            # must never be able to see the new handle without the mappings
            # that belong to it. Reading them separately is what turned a
            # missed publication into an intermittent failure under four
            # threads (#255, #277).
            symbol, ptr, present = lock(RustCall.REGISTRY_LOCK) do
                (RustCall.exported_symbol(lib_name, sig.name),
                 RustCall.get_function_pointer(lib_name, sig.name),
                 haskey(RustCall.RUST_LIBRARIES, lib_name))
            end
            @test present
            @test symbol == sig.symbol
            @test ptr != C_NULL
        finally
            RustCall.disable_all_hot_reload()
            empty!(RustCall.HOT_RELOAD_REGISTRY)
            lock(RustCall.REGISTRY_LOCK) do
                delete!(RustCall.RUST_LIBRARIES, lib_name)
                RustCall.clear_library_metadata!(lib_name)
            end
        end
    end

    @testset "Check for changes" begin
        # Clear registry
        empty!(RustCall.HOT_RELOAD_REGISTRY)

        try
            state = RustCall.enable_hot_reload("SampleCrateCheck", SAMPLE_CRATE_PATH)

            # Initially no changes (we just recorded the times)
            @test !RustCall.check_for_changes(state)

            # Simulate a change by modifying the mtime record
            if !isempty(state.source_files)
                first_file = first(state.source_files)
                state.last_modified[first_file] = 0.0  # Reset to old time
                @test RustCall.check_for_changes(state)
            end

        finally
            RustCall.disable_all_hot_reload()
            empty!(RustCall.HOT_RELOAD_REGISTRY)
        end
    end

    @testset "Callback support" begin
        empty!(RustCall.HOT_RELOAD_REGISTRY)

        callback_called = Ref(false)
        callback_lib_name = Ref("")

        function my_callback(lib_name, success, error)
            callback_called[] = true
            callback_lib_name[] = lib_name
        end

        try
            state = RustCall.enable_hot_reload(
                "SampleCrateCallback",
                SAMPLE_CRATE_PATH,
                callback = my_callback
            )

            @test state.rebuild_callback !== nothing
            @test state.rebuild_callback === my_callback

        finally
            RustCall.disable_all_hot_reload()
            empty!(RustCall.HOT_RELOAD_REGISTRY)
        end
    end

end
