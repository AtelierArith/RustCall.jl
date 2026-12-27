# Isolate Scratch caches before importing RustCall, including direct file runs.
# The support directory is an implicit test-only environment, not a dependency.
pushfirst!(LOAD_PATH, joinpath(@__DIR__, "support"))
using RustCallTestDepot
popfirst!(LOAD_PATH)
RustCallTestDepot.isolate!()

# Tests for compilation caching

using RustCall
using Test
using TOML

"""
    with_isolated_depot(f)

Run `f(depot)` with a fresh temporary directory in front of `DEPOT_PATH`.

The cache-location testsets look at, create in and sweep two trees that are
derived from `DEPOT_PATH[1]`: the scratch space `get_cache_dir()` resolves to,
and the pre-#252 root `_legacy_cache_root()`. In a depot a RustCall has really
been used in, both hold the user's own files — a leftover `v2/` tree, real
`cargo/` and `metadata/` directories — which would both break the assertions
and make the opt-in legacy sweep delete something that is not a fixture. A
temporary first depot gives those tests a tree nobody else wrote.

Both inputs to the memoized cache directory change here, so the memo is reset on
the way in and on the way out.
"""
function with_isolated_depot(f)
    depot = mktempdir()
    saved = copy(DEPOT_PATH)
    try
        pushfirst!(DEPOT_PATH, depot)
        RustCall._reset_cache_dir_memo!()
        return f(depot)
    finally
        empty!(DEPOT_PATH)
        append!(DEPOT_PATH, saved)
        RustCall._reset_cache_dir_memo!()
        rm(depot; recursive = true, force = true)
    end
end

@testset "Cache entry inherits a private depot (#580)" begin
    root = first(DEPOT_PATH)
    @test root == RustCallTestDepot.isolate!()
    @test !haskey(ENV, "RUSTCALL_CACHE_DIR")
    @test ENV["JULIA_DEPOT_PATH"] == join(DEPOT_PATH, Sys.iswindows() ? ';' : ':')
    child_code = "using RustCall, TOML; TOML.print(Dict(\"first_depot\" => first(DEPOT_PATH), \"package_dir\" => pkgdir(RustCall)))"
    project = dirname(Base.active_project())
    child = TOML.parse(
        read(
            `$(Base.julia_cmd()) --startup-file=no --project=$project -e $child_code`,
            String,
        ),
    )
    child_root = child["first_depot"]
    @test normpath(child_root) == normpath(root)
    @test realpath(child["package_dir"]) == realpath(pkgdir(RustCall))
    cache = RustCall.get_cache_dir()
    @test startswith(relpath(cache, root), "scratchspaces")
    # Used by the safe simulated-user-depot integration test. No real caller
    # depot is ever selected for cache writes, including this report's child.
    report = get(ENV, "RUSTCALL_TEST_DEPOT_REPORT", "")
    if !isempty(report)
        open(report, "w") do io
            TOML.print(
                io,
                Dict(
                    "first_depot" => root,
                    "cache_dir" => cache,
                    "depots" => copy(DEPOT_PATH),
                    "depot_env" => ENV["JULIA_DEPOT_PATH"],
                    "child_first_depot" => child_root,
                    "package_dir" => pkgdir(RustCall),
                    "child_package_dir" => child["package_dir"],
                    "override_present" => haskey(ENV, "RUSTCALL_CACHE_DIR"),
                ),
            )
        end
    end
end



@testset "Compilation Caching" begin
    # Clear cache before testing
    RustCall.clear_cache()

    @testset "Cache Directory Management" begin
        cache_dir = RustCall.get_cache_dir()
        @test isdir(cache_dir)
        # The scratch space is namespaced by RustCall's package UUID.
        @test occursin("scratchspaces", cache_dir)
        @test occursin("7ac5b1a4-9e37-4f0e-9aa3-3305a66bfb1c", cache_dir)

        metadata_dir = RustCall.get_metadata_dir()
        @test isdir(metadata_dir)
    end

    @testset "Cache format namespace (#252, #278)" begin
        with_isolated_depot() do _depot
            # Every cached artifact lives in a scratch space named for the on-disk
            # cache format, so a key-formula change (#278 Phase B) cannot serve a
            # hit written by the previous format, and two RustCalls that disagree
            # about the layout keep separate trees.
            cache_dir = RustCall.get_cache_dir()
            @test basename(cache_dir) == "cache-v$(RustCall.CACHE_FORMAT_VERSION)"
            @test RustCall.CACHE_SCRATCH_NAME == "cache-v$(RustCall.CACHE_FORMAT_VERSION)"

            # The Cargo and metadata trees nest under it.
            @test startswith(RustCall.get_metadata_dir(), cache_dir)
            @test startswith(RustCall.get_cargo_cache_dir(), cache_dir)

            # Older scratch siblings are swept best-effort; newer ones are left alone.
            root = dirname(cache_dir)
            old_dir = joinpath(root, "cache-v1")
            new_dir = joinpath(root, "cache-v$(RustCall.CACHE_FORMAT_VERSION + 1)")
            unrelated = joinpath(root, "not-a-cache")
            mkpath(old_dir)
            mkpath(new_dir)
            mkpath(unrelated)
            write(joinpath(old_dir, "x.txt"), "old")
            try
                stale = RustCall._stale_cache_format_dirs()
                @test old_dir in stale
                @test !(new_dir in stale)
                @test !(unrelated in stale)
                @test !(cache_dir in stale)

                RustCall.sweep_stale_cache_formats()
                @test !isdir(old_dir)
                @test isdir(new_dir)      # a future format's cache is not ours to delete
                @test isdir(unrelated)    # nor is anything that is not `cache-v<n>`
                @test isdir(cache_dir)
            finally
                rm(new_dir; recursive = true, force = true)
                rm(old_dir; recursive = true, force = true)
                rm(unrelated; recursive = true, force = true)
            end
        end
    end

    @testset "RustCall writes nothing under ~/.julia/compiled (#252)" begin
        with_isolated_depot() do _depot
            # Acceptance criterion 1 of #252: the cache is a Scratch.jl space, and
            # `.../compiled/vX.Y/RustCall` — Julia's own precompile directory — is
            # read-only for RustCall and is never created by it.
            cache_dir = RustCall.get_cache_dir()
            @test !occursin(joinpath("compiled", "v$(VERSION.major).$(VERSION.minor)"), cache_dir)

            # The depot is brand new, so if anything appears under
            # `.../compiled/vX.Y/RustCall` in this testset, RustCall put it
            # there. The pre-#252 code created that directory in `get_cache_dir`
            # itself, on the first cache lookup.
            legacy_root = RustCall._legacy_cache_root()
            @test startswith(legacy_root, _depot)
            @test !isdir(legacy_root)

            # Every writer on the cache path goes through `get_cache_dir`; exercise
            # them and assert the legacy root stays absent.
            key = RustCall.stable_content_hash("#252 storage location probe")
            payload = joinpath(mktempdir(), "probe" * RustCall.get_library_extension())
            write(payload, "not really a library")
            RustCall.save_cached_library(key, payload, RustCall.CacheMetadata(
                key, key, "probe", "probe-triple", RustCall.Dates.now(), String["probe"]))
            try
                @test RustCall.get_cached_library(key) !== nothing
                @test startswith(RustCall.get_cached_library(key), cache_dir)
                @test startswith(RustCall.get_cargo_cache_dir(), cache_dir)
                # Nothing appeared in Julia's precompile directory — not one
                # file, and not the directory itself.
                @test !isdir(legacy_root)
                @test isempty(RustCall._legacy_cache_files())
                @test isempty(RustCall._legacy_cache_dirs())
                # A sweep, an age-based cleanup and a plain `clear_cache()` do
                # not create it either.
                RustCall.sweep_stale_cache_formats()
                RustCall.cleanup_old_cache(365)
                @test !isdir(legacy_root)
            finally
                rm(RustCall.get_cached_library(key); force = true)
                rm(joinpath(cache_dir, key * RustCall.get_library_extension() * ".sha256"); force = true)
                rm(joinpath(RustCall.get_metadata_dir(), key * ".json"); force = true)
            end
        end
    end

    @testset "Unwritable scratch space with a writable depot behind it (#252)" begin
        # Acceptance criterion 3 of #252. `Scratch.get_scratch!` defaults to
        # `first(DEPOT_PATH)`; RustCall scans for the first *writable* depot, so
        # a read-only depot in front (shared/HPC depots, baked container images)
        # is not fatal.
        mktempdir() do root
            ro = mkdir(joinpath(root, "first"))
            rw = mkdir(joinpath(root, "second"))
            saved_depots = copy(DEPOT_PATH)
            try
                chmod(ro, 0o500)
                writable = try
                    probe = joinpath(ro, "probe")
                    touch(probe)
                    rm(probe)
                    true
                catch err
                    err isa Union{Base.IOError, SystemError} || rethrow()
                    false
                end
                # Windows and privileged users may still be able to write
                # here. A regular file also prevents creating scratchspaces/.
                if Sys.iswindows() || writable
                    chmod(ro, 0o700)
                    write(joinpath(ro, "scratchspaces"), "occupied")
                end
                empty!(DEPOT_PATH)
                append!(DEPOT_PATH, [ro, rw])
                RustCall._reset_cache_dir_memo!()

                @test RustCall._depot_is_writable(ro) == false
                @test RustCall._depot_is_writable(rw) == true
                @test RustCall._writable_depot() == rw

                dir = RustCall.get_cache_dir()
                @test isdir(dir)
                @test startswith(dir, rw)
                @test basename(dir) == RustCall.CACHE_SCRATCH_NAME
                if Sys.iswindows() || writable
                    @test readdir(ro) == ["scratchspaces"]
                    @test read(joinpath(ro, "scratchspaces"), String) == "occupied"
                else
                    @test isempty(readdir(ro))
                end

                # The cache is actually usable from there.
                write(joinpath(dir, "probe.txt"), "ok")
                @test read(joinpath(dir, "probe.txt"), String) == "ok"
                @test startswith(RustCall.get_metadata_dir(), dir)
                @test startswith(RustCall.get_cargo_cache_dir(), dir)

                # With no writable depot at all, the failure is a named error,
                # not an IOError from deep inside a copy.
                empty!(DEPOT_PATH)
                push!(DEPOT_PATH, ro)
                RustCall._reset_cache_dir_memo!()
                @test RustCall._writable_depot() === nothing
                err = try
                    RustCall.get_cache_dir()
                    nothing
                catch e
                    e
                end
                @test err isa RustCall.RustError
                @test occursin("DEPOT_PATH", sprint(showerror, err))
                @test occursin("RUSTCALL_CACHE_DIR", sprint(showerror, err))
            finally
                empty!(DEPOT_PATH)
                append!(DEPOT_PATH, saved_depots)
                RustCall._reset_cache_dir_memo!()
                chmod(ro, 0o700)
            end
        end
    end

    @testset "RUSTCALL_CACHE_DIR override (#252)" begin
        override = mktempdir()
        saved = get(ENV, "RUSTCALL_CACHE_DIR", nothing)
        try
            ENV["RUSTCALL_CACHE_DIR"] = override
            RustCall._reset_cache_dir_memo!()
            @test RustCall.get_cache_dir() == abspath(override)
            @test startswith(RustCall.get_metadata_dir(), abspath(override))
            # An explicitly chosen directory has no sibling namespace to sweep.
            @test isempty(RustCall._stale_cache_format_dirs())
        finally
            if saved === nothing
                delete!(ENV, "RUSTCALL_CACHE_DIR")
            else
                ENV["RUSTCALL_CACHE_DIR"] = saved
            end
            RustCall._reset_cache_dir_memo!()
            rm(override; recursive = true, force = true)
        end
    end

    @testset "The legacy sweep never deletes what RustCall did not write (#252, #287)" begin
        with_isolated_depot() do _depot
            # `_legacy_cache_root()` is `.../compiled/vX.Y/RustCall` — *Julia's own*
            # package precompile directory for RustCall, where it keeps `<slug>.ji`
            # and `<slug>.dylib` native images. Deleting every regular file there
            # would throw away fresh precompilation output and could race another
            # Julia process writing it. Since #252 RustCall never writes here at
            # all; the tree is read for the opt-in legacy sweep and nothing else.
            root = RustCall._legacy_cache_root()
            root_existed = isdir(root)
            mkpath(root)

            # Named exactly as Julia names them (a package slug: mixed case and an
            # underscore, so `_LEGACY_CACHE_FILE` cannot match).
            julia_ji = joinpath(root, "qLtCw_2ChqG.ji")
            julia_img = joinpath(root, "qLtCw_2ChqG." * (Sys.iswindows() ? "dll" :
                                                         Sys.isapple() ? "dylib" : "so"))
            unrelated = joinpath(root, "notes.txt")
            # ... and a genuine v1 artifact: a `stable_content_hash` key plus the
            # library extension, which is all v1 ever wrote loose in this directory.
            v1_key = RustCall.stable_content_hash("a v1 cache entry")
            legacy_lib = joinpath(root, v1_key * RustCall.get_library_extension())
            legacy_sum = legacy_lib * ".sha256"
            legacy_ir = joinpath(root, v1_key * ".ll")
            # Directory shapes both layouts left behind, including the *current*
            # format version: since #252 nothing under this root is written any
            # more, so every `v<n>` there is abandoned, not just the older ones.
            legacy_v1 = joinpath(root, "v1")
            legacy_vcur = joinpath(root, "v$(RustCall.CACHE_FORMAT_VERSION)")
            legacy_meta = joinpath(root, "metadata")
            julia_dir = joinpath(root, "qLtCw_2ChqG.dSYM")

            for f in (julia_ji, julia_img, unrelated, legacy_lib, legacy_sum, legacy_ir)
                write(f, "x")
            end
            for d in (legacy_v1, legacy_vcur, legacy_meta, julia_dir)
                mkpath(d)
                write(joinpath(d, "content"), "x")
            end
            try
                # The classifiers are the safety property: only ours match.
                listed = RustCall._legacy_cache_files()
                @test legacy_lib in listed
                @test legacy_sum in listed
                @test legacy_ir in listed
                @test !(julia_ji in listed)
                @test !(julia_img in listed)
                @test !(unrelated in listed)

                dirs = RustCall._legacy_cache_dirs()
                @test legacy_v1 in dirs
                @test legacy_vcur in dirs
                @test legacy_meta in dirs
                @test !(julia_dir in dirs)

                # Off by default: a plain sweep touches nothing under this root at
                # all, and neither does an age-based cleanup.
                RustCall.sweep_stale_cache_formats()
                @test all(isfile, (julia_ji, julia_img, unrelated, legacy_lib, legacy_sum, legacy_ir))
                @test all(isdir, (legacy_v1, legacy_vcur, legacy_meta, julia_dir))
                RustCall.cleanup_old_cache(0)
                @test all(isfile, (julia_ji, julia_img, unrelated, legacy_lib, legacy_sum, legacy_ir))
                @test all(isdir, (legacy_v1, legacy_vcur, legacy_meta, julia_dir))

                # Explicitly requested: only the RustCall artifacts go.
                RustCall.sweep_stale_cache_formats(; legacy = true)
                @test !isfile(legacy_lib)
                @test !isfile(legacy_sum)
                @test !isfile(legacy_ir)
                @test !isdir(legacy_v1)
                @test !isdir(legacy_vcur)
                @test !isdir(legacy_meta)
                @test isfile(julia_ji)      # Julia's precompile output survives
                @test isfile(julia_img)
                @test isfile(unrelated)
                @test isdir(julia_dir)
                @test isdir(root)           # the root itself is never removed
            finally
                for f in (julia_ji, julia_img, unrelated, legacy_lib, legacy_sum, legacy_ir)
                    rm(f; force = true)
                end
                for d in (legacy_v1, legacy_vcur, legacy_meta, julia_dir)
                    rm(d; recursive = true, force = true)
                end
                # Do not leave Julia's precompile directory behind if this test
                # created it: #252 is precisely about not writing here.
                if !root_existed && isdir(root) && isempty(readdir(root))
                    rm(root; force = true)
                end
            end

            # The pattern itself, stated directly.
            @test occursin(RustCall._LEGACY_CACHE_FILE, "$(RustCall.stable_content_hash("k")).ll")
            for name in ("qLtCw_2ChqG.ji", "qLtCw_2ChqG.dylib", "qLtCw_2ChqG.so",
                         "notes.txt", "Manifest.toml", "ABCDEF0123456789.dylib",
                         "deadbeef.stale", "libfoo.dylib")
                @test !occursin(RustCall._LEGACY_CACHE_FILE, name)
            end
        end
    end

    @testset "Cache Key Generation" begin
        code1 = """
        #[no_mangle]
        pub extern "C" fn test1() -> i32 { 42 }
        """

        code2 = """
        #[no_mangle]
        pub extern "C" fn test2() -> i32 { 42 }
        """

        compiler = RustCall.get_default_compiler()

        key1 = RustCall.generate_cache_key(code1, compiler)
        key2 = RustCall.generate_cache_key(code2, compiler)

        @test key1 != key2  # Different code should produce different keys
        @test length(key1) == 64  # SHA256 produces 64 hex characters
        @test length(key2) == 64

        # Same code should produce same key (deterministic)
        key1_again = RustCall.generate_cache_key(code1, compiler)
        @test key1 == key1_again

        # The key is `artifact_key` of an ArtifactId and nothing else (#278):
        # there is no second formula to keep in sync here.
        expected_id = RustCall.ArtifactId(
            kind = "rustc",
            source = code1,
            target_triple = compiler.target_triple,
            codegen = RustCall.artifact_codegen_options(compiler),
            cfg = String[RustCall.stable_content_hash(RustCall._cfg_snapshot(:strict))],
            build_env = RustCall.artifact_build_env(RustCall.RUSTC_BUILD_ENV_NAMES),
        )
        @test key1 == RustCall.artifact_key(expected_id)

        # Compiler settings are part of the key.
        @test key1 != RustCall.generate_cache_key(
            code1, RustCall.RustCompiler(optimization_level = 0))

        # The cfg snapshot is part of the key, and an explicit snapshot wins.
        @test RustCall.generate_cache_key(code1, compiler; cfg_text = "target_os=\"nowhere\"") != key1
    end

    @testset "The compiler in the key is the compiler that runs (#252)" begin
        # `artifact_compiler_identity` reads RustToolChain.rustc()/cargo() —
        # the very commands src/build/compiler.jl and src/build/cargobuild.jl invoke — and
        # raises rather than degrading to the string "unknown".
        @test !isdefined(RustCall, :_get_rustc_version)
        @test !isdefined(RustCall, :_cached_rustc_version)
        @test !isdefined(RustCall, :_get_cargo_version)

        identity_ok = try
            RustCall.artifact_compiler_identity()
            true
        catch err
            err isa RustCall.RustError || rethrow()
            false
        end
        if !identity_ok
            @test_skip "the compiler identity in the cache key needs rustc and cargo"
        else
            identity_str = RustCall.artifact_compiler_identity()
            @test !occursin("unknown", identity_str)

            # Acceptance test from the issue: a changed toolchain fingerprint
            # must produce a cache miss, not a stale hit.
            code = "#[no_mangle]\npub extern \"C\" fn fingerprint_probe() -> i32 { 1 }\n"
            compiler = RustCall.get_default_compiler()
            key_before = RustCall.generate_cache_key(code, compiler)
            saved = RustCall._TOOLCHAIN_FINGERPRINT[]
            try
                RustCall._TOOLCHAIN_FINGERPRINT[] = RustCall.stable_content_hash("a different toolchain")
                key_after = RustCall.generate_cache_key(code, compiler)
                @test key_after != key_before
                @test !RustCall.is_cache_valid(key_before, code, compiler)
            finally
                RustCall._TOOLCHAIN_FINGERPRINT[] = saved
                RustCall._reset_extractor_state!()
            end
            @test RustCall.generate_cache_key(code, compiler) == key_before
        end
    end

    @testset "stable_content_hash utility" begin
        # stable_content_hash must be deterministic and session-stable
        h1 = RustCall.stable_content_hash("hello")
        h2 = RustCall.stable_content_hash("hello")
        @test h1 == h2
        @test length(h1) == 64  # SHA-256 → 64 hex chars

        # Different inputs produce different hashes
        h3 = RustCall.stable_content_hash("world")
        @test h1 != h3
    end

    @testset "Cross-process cache key stability" begin
        # Verify that generate_cache_key and stable_content_hash produce
        # identical results in a separate Julia process (guards against
        # accidental use of session-randomized hash()).
        code = "fn test() -> i32 { 42 }"
        compiler = RustCall.get_default_compiler()
        key_here = RustCall.generate_cache_key(code, compiler)

        project_dir = pkgdir(RustCall)
        key_subprocess = readchomp(`$(Base.julia_cmd()) --project=$project_dir -e "
            using RustCall
            code = \"fn test() -> i32 { 42 }\"
            compiler = RustCall.get_default_compiler()
            print(RustCall.generate_cache_key(code, compiler))
        "`)

        @test key_here == key_subprocess

        # Also verify stable_content_hash directly
        hash_here = RustCall.stable_content_hash("cross-process test data")
        hash_subprocess = readchomp(`$(Base.julia_cmd()) --project=$project_dir -e "
            using RustCall
            print(RustCall.stable_content_hash(\"cross-process test data\"))
        "`)

        @test hash_here == hash_subprocess
    end

    @testset "Cache Operations" begin
        # Test cache size
        initial_size = RustCall.get_cache_size()
        @test initial_size >= 0

        # Test listing cached libraries (should be empty initially)
        cached_libs = RustCall.list_cached_libraries()
        @test isa(cached_libs, Vector{String})
    end

    @testset "Cache Metadata Round-trip (issue #90)" begin
        using Dates

        test_key = "test_metadata_roundtrip_key_0123456789abcdef"
        test_metadata = RustCall.CacheMetadata(
            test_key,
            "abcdef1234567890abcdef1234567890",
            "2_false_x86_64-unknown-linux-gnu",
            "x86_64-unknown-linux-gnu",
            DateTime(2025, 6, 15, 12, 30, 0),
            ["add", "multiply", "divide"]
        )

        # Save metadata
        RustCall.save_cache_metadata(test_key, test_metadata)

        # Load it back
        loaded = RustCall.load_cache_metadata(test_key)
        @test loaded !== nothing
        @test loaded.cache_key == test_key
        @test loaded.code_hash == "abcdef1234567890abcdef1234567890"
        @test loaded.compiler_config == "2_false_x86_64-unknown-linux-gnu"
        @test loaded.target_triple == "x86_64-unknown-linux-gnu"
        @test loaded.created_at == DateTime(2025, 6, 15, 12, 30, 0)
        @test loaded.functions == ["add", "multiply", "divide"]

        # Non-existent key returns nothing
        @test RustCall.load_cache_metadata("nonexistent_key_xyz") === nothing

        # Empty functions list round-trips
        test_key2 = "test_metadata_empty_funcs"
        test_metadata2 = RustCall.CacheMetadata(
            test_key2, "hash2", "config2", "triple2",
            DateTime(2025, 1, 1), String[]
        )
        RustCall.save_cache_metadata(test_key2, test_metadata2)
        loaded2 = RustCall.load_cache_metadata(test_key2)
        @test loaded2 !== nothing
        @test loaded2.functions == String[]

        # Every value is escaped on the way out and read back with `parse_json`
        # (#646): a `"`, a `\`, a control character or a `]` / `,` in a field
        # round-trips instead of ending its string or array early.
        test_key3 = "test_metadata_escaping_646"
        awkward = "q\"uote \\back\\slash\\\" tab\tnl\nbell\x07 ü"
        test_metadata3 = RustCall.CacheMetadata(
            test_key3, awkward, "cfg \"x\" \\ y", "triple\\",
            DateTime(2026, 12, 10, 1, 2, 3), ["f\"]", "a, b", "\\", ""]
        )
        RustCall.save_cache_metadata(test_key3, test_metadata3)
        path3 = joinpath(RustCall.get_metadata_dir(), "$(test_key3).json")
        @test RustCall.parse_json(read(path3, String)) isa Dict{String, Any}
        loaded3 = RustCall.load_cache_metadata(test_key3)
        @test loaded3 !== nothing
        @test loaded3.cache_key == test_key3
        @test loaded3.code_hash == awkward
        @test loaded3.compiler_config == "cfg \"x\" \\ y"
        @test loaded3.target_triple == "triple\\"
        @test loaded3.created_at == DateTime(2026, 12, 10, 1, 2, 3)
        @test loaded3.functions == ["f\"]", "a, b", "\\", ""]

        # A file in the exact text the hand-printed writer produced before #646
        # still loads.
        test_key4 = "test_metadata_legacy_text_646"
        write(joinpath(RustCall.get_metadata_dir(), "$(test_key4).json"), """
        {
          "cache_key": "$(test_key4)",
          "code_hash": "abc",
          "compiler_config": "2_false",
          "target_triple": "x86_64-unknown-linux-gnu",
          "created_at": "2025-06-15T12:30:00",
          "functions": ["add", "multiply"]
        }
        """)
        loaded4 = RustCall.load_cache_metadata(test_key4)
        @test loaded4 !== nothing
        @test loaded4.cache_key == test_key4
        @test loaded4.code_hash == "abc"
        @test loaded4.target_triple == "x86_64-unknown-linux-gnu"
        @test loaded4.created_at == DateTime(2025, 6, 15, 12, 30, 0)
        @test loaded4.functions == ["add", "multiply"]

        # Text that is not JSON is reported and treated as absent, as before.
        test_key5 = "test_metadata_garbage_646"
        # An unknown escape used to silently drop the backslash, changing
        # the stored function name. Reject the entire entry instead.
        path5 = joinpath(RustCall.get_metadata_dir(), "$(test_key5).json")
        for invalid in ("{ not json", """{"functions":["name\\q"]}""")
            write(path5, invalid)
            @test (@test_logs (:warn,) RustCall.load_cache_metadata(test_key5)) === nothing
        end

        # Clean up test metadata files
        metadata_dir = RustCall.get_metadata_dir()
        for k in [test_key, test_key2, test_key3, test_key4, test_key5]
            p = joinpath(metadata_dir, "$(k).json")
            isfile(p) && rm(p)
        end
    end

    @testset "Failed record publication preserves the previous entry" begin
        using Dates
        with_isolated_depot() do depot
            key = "6"^64
            path = joinpath(RustCall.get_metadata_dir(), key * ".json")
            info = RustCall.CacheMetadata(key, "hash", "cfg", "target", DateTime(2026), ["sum"])
            @test RustCall.save_cache_metadata(key, info) == path
            original = read(path)

            # The failure comes partway through the array. A reader still
            # gets the original record and the failed attempt leaves no file.
            push!(info.functions, String(UInt8[0xff]))
            @test_throws ArgumentError RustCall.save_cache_metadata(key, info)
            @test read(path) == original
            @test RustCall.load_cache_metadata(key).functions == ["sum"]
            @test !any(endswith(".tmp"), readdir(dirname(path)))
            pop!(info.functions)

            # A directory occupying a record path must survive a failed rename.
            function check_collision(save, destination)
                mkpath(destination)
                marker = joinpath(destination, "keep")
                write(marker, "fixture")
                @test_throws Base.IOError save()
                @test isfile(marker) && read(marker, String) == "fixture"
                @test !any(endswith(".tmp"), readdir(dirname(destination)))
            end
            rm(path)
            check_collision(() -> RustCall.save_cache_metadata(key, info), path)
            lib = joinpath(depot, "lib")
            write(lib, "fixture")
            check_collision(() -> RustCall._save_checksum(key, lib), lib * ".sha256")
        end
    end

    @testset "Concurrent cache access (issue #91)" begin
        using Dates

        # Verify CACHE_LOCK exists
        @test isdefined(RustCall, :CACHE_LOCK)
        @test RustCall.CACHE_LOCK isa ReentrantLock

        # Run concurrent save/load operations to verify no corruption
        n_tasks = 4
        n_ops = 5
        results = Vector{Bool}(undef, n_tasks)
        test_keys = ["concurrent_test_$(t)_$(i)" for t in 1:n_tasks for i in 1:n_ops]

        tasks = []
        for t in 1:n_tasks
            task = Threads.@spawn begin
                for i in 1:n_ops
                    key = "concurrent_test_$(t)_$(i)"
                    meta = RustCall.CacheMetadata(
                        key, "hash_$(t)_$(i)", "config", "triple",
                        Dates.now(), ["func_$(t)_$(i)"]
                    )
                    RustCall.save_cache_metadata(key, meta)
                    loaded = RustCall.load_cache_metadata(key)
                    if loaded === nothing || loaded.cache_key != key
                        return false
                    end
                end
                return true
            end
            push!(tasks, task)
        end

        for (i, task) in enumerate(tasks)
            results[i] = fetch(task)
        end
        @test all(results)

        # Clean up test metadata files
        metadata_dir = RustCall.get_metadata_dir()
        for key in test_keys
            p = joinpath(metadata_dir, "$(key).json")
            isfile(p) && rm(p)
        end
    end

    # Only run rustc tests if rustc is available
    if RustCall.check_rustc_available()
        @testset "Cache Hit/Miss" begin
            # Clear cache
            RustCall.clear_cache()

            # First compilation (cache miss)
            rust"""
            #[no_mangle]
            pub extern "C" fn cached_add(a: i32, b: i32) -> i32 {
                a + b
            }
            """

            # Call the function to ensure it works
            result1 = @rust cached_add(Int32(10), Int32(20))::Int32
            @test result1 == 30

            # Check that cache was created
            cached_libs = RustCall.list_cached_libraries()
            @test length(cached_libs) > 0

            # Clear in-memory cache
            RustCall.unload_all_libraries()
            empty!(RustCall.RUST_LIBRARIES)
            RustCall.CURRENT_LIB[] = ""

            # Second compilation (should use cache)
            rust"""
            #[no_mangle]
            pub extern "C" fn cached_add(a: i32, b: i32) -> i32 {
                a + b
            }
            """

            # Should still work
            result2 = @rust cached_add(Int32(15), Int32(25))::Int32
            @test result2 == 40
        end

        @testset "Cache Validation" begin
            code = """
            #[no_mangle]
            pub extern "C" fn validation_test() -> i32 { 100 }
            """

            compiler = RustCall.get_default_compiler()
            cache_key = RustCall.generate_cache_key(code, compiler)

            # Test validation with non-existent cache
            @test !RustCall.is_cache_valid(cache_key, code, compiler)

            # After compilation, cache should be valid
            rust"""
            #[no_mangle]
            pub extern "C" fn validation_test() -> i32 { 100 }
            """

            # The library is compiled from the extractor-expanded source
            wrapped_code = RustCall.wrap_rust_code(RustCall.expand_inline(code).source)
            cache_key = RustCall.generate_cache_key(wrapped_code, compiler)
            @test RustCall.is_cache_valid(cache_key, wrapped_code, compiler)
        end

        @testset "Cache Cleanup" begin
            # Test cleanup function exists and runs without error
            removed_count = RustCall.cleanup_old_cache(0)  # Remove all files older than 0 days
            @test removed_count >= 0

            # Test cache size
            cache_size = RustCall.get_cache_size()
            @test cache_size >= 0
        end

        @testset "Cache Clear" begin
            # Ensure we have some cache
            rust"""
            #[no_mangle]
            pub extern "C" fn clear_test() -> i32 { 999 }
            """

            cached_before = RustCall.list_cached_libraries()
            @test length(cached_before) > 0
            cache_size_before = RustCall.get_cache_size()

            # Clear cache
            RustCall.clear_cache()

            cached_after = RustCall.list_cached_libraries()
            cache_size_after = RustCall.get_cache_size()

            # On Windows, DLL files may be locked and cannot be deleted immediately
            # if they are currently loaded by Julia. Allow some files to remain.
            if Sys.iswindows()
                # On Windows, some files may remain locked
                # Check that at least some files were deleted
                @test length(cached_after) < length(cached_before) || length(cached_after) == 0
                @test cache_size_after < cache_size_before || cache_size_after == 0
            else
                # On Unix-like systems, all files should be deleted
                @test length(cached_after) == 0
                @test cache_size_after == 0
            end
        end
    else
        @test_skip "rustc not found, skipping cache integration tests"
    end
end

# ---------------------------------------------------------------------------
# Publishing into the cache is atomic (#394)
# ---------------------------------------------------------------------------
#
# Every cache key is the complete artifact identity, so two processes routinely
# want the same destination — and the test suite runs sixteen of them against
# one cache directory, where `CACHE_LOCK` means nothing because it is
# process-local. `cp(src, dst; force = true)` unlinks `dst` and then writes it,
# so a worker that had just looked the key up and found it could lose it
# mid-read: `SystemError: opening file .../cache-v2/cargo/<key>.dylib` out of
# `include_dependency`, or `could not load library` out of `dlopen`. Two
# full-suite runs minutes apart on one tree died that way in two different
# files, neither of which touches the cache.

@testset "publishing into the cache never exposes a partial file (#394)" begin
    @testset "a fresh destination is published whole" begin
        mktempdir() do dir
            src = joinpath(dir, "build.bin")
            dst = joinpath(dir, "cache", "key.bin")
            payload = rand(UInt8, 64 * 1024)
            write(src, payload)

            result = RustCall._publish_cache_file(src, dst)
            @test result.published
            @test result.path == dst
            @test read(dst) == payload
            # Nothing is left behind for `list_cached_libraries` or a
            # "exactly one entry" assertion to trip over.
            @test filter(f -> endswith(f, ".tmp"), readdir(joinpath(dir, "cache"))) == String[]
        end
    end

    @testset "an existing destination is never rewritten" begin
        mktempdir() do dir
            src = joinpath(dir, "build.bin")
            dst = joinpath(dir, "key.bin")
            write(src, rand(UInt8, 64 * 1024))
            first_bytes = rand(UInt8, 64 * 1024)
            write(dst, first_bytes)
            before = stat(dst)

            result = RustCall._publish_cache_file(src, dst)
            @test !result.published
            @test result.path == dst
            # The same key is the same artifact, and the file may be `dlopen`ed
            # or mapped right now, so it is left exactly as it was — not
            # replaced with equivalent bytes.
            @test read(dst) == first_bytes
            after = stat(dst)
            # `inode` is 0 on some Windows filesystems; where it is real it is
            # the strongest statement that nothing was unlinked and recreated.
            before.inode == 0 || @test after.inode == before.inode
            @test after.mtime == before.mtime
            @test filter(f -> endswith(f, ".tmp"), readdir(dir)) == String[]
        end
    end

    @testset "a destination that exists never disappears under a reader" begin
        # The property that actually broke: a reader that has *already seen* the
        # entry must never afterwards find it missing or short. Before the fix,
        # a reader polling one destination through twelve republications saw it
        # absent 1182 times and short 32971 times out of 34615 observations.
        if Threads.nthreads() < 2
            @info "Skipping the concurrent publication test: needs at least 2 threads"
            @test_skip "needs Threads.nthreads() >= 2"
        else
            mktempdir() do dir
                src = joinpath(dir, "build.bin")
                dst = joinpath(dir, "key.bin")
                # Large enough that the copy the old code did was observable;
                # the fix makes every publication after the first a no-op.
                payload = rand(UInt8, 8 * 1024 * 1024)
                write(src, payload)
                expected = length(payload)

                RustCall._publish_cache_file(src, dst)
                @test isfile(dst)

                stop = Threads.Atomic{Bool}(false)
                vanished = Threads.Atomic{Int}(0)
                truncated = Threads.Atomic{Int}(0)
                observations = Threads.Atomic{Int}(0)
                reader = Threads.@spawn begin
                    while !stop[]
                        Threads.atomic_add!(observations, 1)
                        if !isfile(dst)
                            Threads.atomic_add!(vanished, 1)
                        elseif filesize(dst) != expected
                            Threads.atomic_add!(truncated, 1)
                        end
                        yield()
                    end
                end
                try
                    # The reader has to be polling before the publications
                    # start, or there is nothing to observe: with the fix every
                    # publication after the first returns without touching the
                    # file, so the loop below is instant. With the bug it is
                    # twelve 8 MB copies and the reader sees the inside of them.
                    @test timedwait(() -> observations[] > 0, 10.0) === :ok
                    started = observations[]
                    for _ in 1:12
                        RustCall._publish_cache_file(src, dst)
                    end
                    @test timedwait(() -> observations[] > started, 10.0) === :ok
                finally
                    stop[] = true
                    wait(reader)
                end

                @test observations[] > 0
                @test vanished[] == 0
                @test truncated[] == 0
                @test read(dst) == payload
            end
        end
    end

    @testset "the claim refuses an existing destination; a rename would not" begin
        # Why the claim is a hard link. Both operations publish atomically as far
        # as a reader is concerned, but `rename` *replaces* an existing
        # destination, so a publisher that lost the race could overwrite the
        # winner — and then the winner's checksum describes bytes that are gone,
        # which `_verify_cached_checksum` treats as corruption and deletes.
        # `link` fails instead. Asserted on the primitives, because after the
        # fact the two are indistinguishable.
        mktempdir() do dir
            winner = joinpath(dir, "winner")
            claimed = joinpath(dir, "claimed")
            loser = joinpath(dir, "loser")
            write(winner, "winner")
            write(loser, "loser")

            Base.Filesystem.hardlink(winner, claimed)
            @test_throws Base.IOError Base.Filesystem.hardlink(loser, claimed)
            @test read(claimed, String) == "winner"

            Base.Filesystem.rename(loser, claimed)
            @test read(claimed, String) == "loser"
        end
    end

    @testset "a filesystem that cannot claim fails the write" begin
        # `RUSTCALL_CACHE_DIR` points wherever the user says, so a filesystem
        # that rejects hard links (exFAT, some network mounts) is reachable.
        # There the write fails and the caller carries on uncached. A rename
        # fallback was tried and removed: it cannot refuse an existing
        # destination, so it reinstates the replacement — and the checksum
        # corruption behind it — that the claim exists to prevent (#394 review).
        mktempdir() do dir
            src = joinpath(dir, "build.bin")
            write(src, rand(UInt8, 1024))
            # A destination whose parent is a *file*: `mkpath` and the claim
            # both fail, standing in for a filesystem that cannot link.
            blocked = joinpath(dir, "build.bin", "key.bin")
            @test_throws Exception RustCall._publish_cache_file(src, blocked)
            # Every caller treats a failed cache write as "not cached" rather
            # than as a failed build.
            @test occursin("Failed to save library to cache",
                           read(joinpath(pkgdir(RustCall), "src", "macros", "ruststr.jl"), String))
        end
    end

    @testset "two publishers of one absent key produce one winner" begin
        # The `isfile` fast path cannot be the guarantee: two processes can both
        # pass it before either publishes. A rename would not close that — Julia
        # checks for an existing destination and then calls `rename`, which
        # *replaces* whatever appeared in between, so the loser could overwrite
        # the winner and leave the winner's checksum describing bytes that are
        # gone (a verifier deletes such an entry as corrupt). The claim is a
        # hard link, which refuses an existing destination outright.
        if Threads.nthreads() < 2
            @info "Skipping the publication-race test: needs at least 2 threads"
            @test_skip "needs Threads.nthreads() >= 2"
        else
            mktempdir() do dir
                dst = joinpath(dir, "key.bin")
                # Deliberately different bytes: two direct-`rustc` builds of one
                # key come from different temporary directories and need not be
                # byte-identical, which is exactly what makes a replacement
                # dangerous rather than merely wasteful.
                sources = map(1:2) do i
                    path = joinpath(dir, "build$(i).bin")
                    write(path, rand(UInt8, 2 * 1024 * 1024))
                    path
                end
                start = Base.Event()
                tasks = map(sources) do source
                    Threads.@spawn begin
                        wait(start)
                        RustCall._publish_cache_file(source, dst)
                    end
                end
                notify(start)
                results = fetch.(tasks)

                @test count(r -> r.published, results) == 1
                winner = sources[findfirst(r -> r.published, results)]
                @test read(dst) == read(winner)
                @test all(r -> r.path == dst, results)
                @test filter(f -> endswith(f, ".tmp"), readdir(dir)) == String[]
            end
        end
    end

    @testset "only the publisher's checksum is written" begin
        # A checksum written by a process whose bytes are not the ones in the
        # cache condemns a good entry: `_verify_cached_checksum` removes the
        # file and raises. So a non-publisher writes one only when none exists,
        # and computes it from the published file either way.
        mktempdir() do dir
            withenv("RUSTCALL_CACHE_DIR" => dir) do
                RustCall._reset_cache_dir_memo!()
                try
                    key = "4"^64
                    metadata = RustCall.CacheMetadata(key, "hash", "cfg", "triple",
                                                      RustCall.now(), String["f"])
                    winner = joinpath(dir, "winner" * RustCall.get_library_extension())
                    loser = joinpath(dir, "loser" * RustCall.get_library_extension())
                    write(winner, rand(UInt8, 16 * 1024))
                    write(loser, rand(UInt8, 16 * 1024))

                    dest = RustCall.save_cached_library(key, winner, metadata)
                    @test read(dest) == read(winner)
                    checksum = read(dest * ".sha256", String)

                    # The second publisher must not restate the checksum against
                    # its own build, and must not disturb the entry.
                    @test RustCall.save_cached_library(key, loser, metadata) == dest
                    @test read(dest) == read(winner)
                    @test read(dest * ".sha256", String) == checksum
                    # ...and the entry still verifies, which is the property the
                    # whole arrangement exists to protect.
                    @test RustCall.load_cached_library(key) == dest

                    # A missing checksum is filled in, from the cached file.
                    rm(dest * ".sha256")
                    @test RustCall.save_cached_library(key, loser, metadata) == dest
                    @test read(dest * ".sha256", String) == checksum
                    @test RustCall.load_cached_library(key) == dest
                finally
                    RustCall._reset_cache_dir_memo!()
                end
            end
        end
    end

    @testset "the Cargo cache publishes through the same path" begin
        # Pinned at the call site as well as in the helper: this is the entry
        # point the two observed failures went through.
        mktempdir() do dir
            withenv("RUSTCALL_CACHE_DIR" => dir) do
                RustCall._reset_cache_dir_memo!()
                try
                    key = "3"^64
                    src = joinpath(dir, "build" * RustCall.get_library_extension())
                    payload = rand(UInt8, 32 * 1024)
                    write(src, payload)

                    published = RustCall.save_cargo_cached_library(key, src)
                    @test RustCall.get_cargo_cached_library(key) == published
                    @test read(published) == payload

                    # A second publisher of the same key leaves the first
                    # entry alone rather than unlinking it.
                    before = stat(published)
                    other = joinpath(dir, "other" * RustCall.get_library_extension())
                    write(other, rand(UInt8, 32 * 1024))
                    @test RustCall.save_cargo_cached_library(key, other) == published
                    @test read(published) == payload
                    before.inode == 0 || @test stat(published).inode == before.inode
                    @test filter(f -> endswith(f, ".tmp"),
                                 readdir(RustCall.get_cargo_cache_dir())) == String[]
                finally
                    RustCall._reset_cache_dir_memo!()
                end
            end
        end
    end
end

# Backdate a file's mtime (Base has no `utime`); libuv does it on every platform.
function _set_mtime_643(path::AbstractString, t::Float64)
    req = Libc.malloc(Base._sizeof_uv_fs)
    try
        ret = ccall(:uv_fs_utime, Cint,
                    (Ptr{Cvoid}, Ptr{Cvoid}, Cstring, Cdouble, Cdouble, Ptr{Cvoid}),
                    C_NULL, req, path, t, t, C_NULL)
        ccall(:uv_fs_req_cleanup, Cvoid, (Ptr{Cvoid},), req)
        ret < 0 && error("uv_fs_utime failed on $(path): $(ret)")
    finally
        Libc.free(req)
    end
    return path
end

# The aging scenario of #643, as a script so that it can also run in a child
# process under another time zone. With `max_age_days = 1`, a file 30 hours old
# is removed and one 18 hours old is kept, whatever the local UTC offset (the
# old local-vs-UTC comparison got one of them wrong under a ±12h offset).
const _CLEANUP_643_SCRIPT = raw"""
using RustCall
function set_mtime(path, t)
    req = Libc.malloc(Base._sizeof_uv_fs)
    try
        ret = ccall(:uv_fs_utime, Cint,
                    (Ptr{Cvoid}, Ptr{Cvoid}, Cstring, Cdouble, Cdouble, Ptr{Cvoid}),
                    C_NULL, req, path, t, t, C_NULL)
        ccall(:uv_fs_req_cleanup, Cvoid, (Ptr{Cvoid},), req)
        ret < 0 && error("uv_fs_utime failed")
    finally
        Libc.free(req)
    end
end
dir = mktempdir()
withenv("RUSTCALL_CACHE_DIR" => dir) do
    RustCall._reset_cache_dir_memo!()
    ext = RustCall.get_library_extension()
    cargo = RustCall.get_cargo_cache_dir()
    old_rustc = joinpath(dir, "a"^64 * ext)
    young_rustc = joinpath(dir, "b"^64 * ext)
    old_cargo = joinpath(cargo, "c"^64 * ext)
    old_cfg = joinpath(cargo, "c"^64 * ".cfg")
    young_cargo = joinpath(cargo, "d"^64 * ext)
    lockdir = joinpath(dir, "lockfiles")
    mkpath(lockdir)
    old_lock = joinpath(lockdir, "e"^64 * ".lock")
    for f in (old_rustc, young_rustc, old_cargo, old_cfg, young_cargo, old_lock)
        write(f, "x")
    end
    now_t = time()
    for f in (old_rustc, old_cargo, old_cfg, old_lock)
        set_mtime(f, now_t - 30 * 3600.0)
    end
    for f in (young_rustc, young_cargo)
        set_mtime(f, now_t - 18 * 3600.0)
    end
    removed = RustCall.cleanup_old_cache(1)
    print(join([string(removed), string(isfile(old_rustc)), string(isfile(young_rustc)),
                string(isfile(old_cargo)), string(isfile(old_cfg)),
                string(isfile(young_cargo)), string(isfile(old_lock))], ","))
end
"""

@testset "cleanup_old_cache: UTC ages, a count, Cargo outputs (#643)" begin
    # removed count, old rustc lib, young rustc lib, old cargo lib, old cfg,
    # young cargo lib, old lockfile
    expected = "3,false,true,false,false,true,true"

    mktempdir() do dir
        withenv("RUSTCALL_CACHE_DIR" => dir) do
            RustCall._reset_cache_dir_memo!()
            try
                ext = RustCall.get_library_extension()
                cargo = RustCall.get_cargo_cache_dir()
                lib = joinpath(cargo, "f"^64 * ext)
                cfg = joinpath(cargo, "f"^64 * ".cfg")
                other = joinpath(cargo, "notes.txt")
                lockdir = joinpath(dir, "lockfiles")
                mkpath(lockdir)
                lockf = joinpath(lockdir, "f"^64 * ".lock")
                for f in (lib, cfg, other, lockf)
                    write(f, "x")
                    _set_mtime_643(f, time() - 10 * 86400.0)
                end
                removed = RustCall.cleanup_old_cache(0)
                @test removed isa Int
                @test removed == 2
                @test !isfile(lib)
                @test !isfile(cfg)
                # Only the Cargo libraries and their sidecars are aged in
                # `cargo/`, and the lockfile store is an input, never aged.
                @test isfile(other)
                @test isfile(lockf)
                # An empty cache removes nothing and still answers a count.
                @test RustCall.cleanup_old_cache(0) === 0
            finally
                RustCall._reset_cache_dir_memo!()
            end
        end
    end

    # The same scenario in this process's own time zone ...
    project = dirname(@__DIR__)
    run_scenario(tz) = withenv("TZ" => tz) do
        read(`$(Base.julia_cmd()) --startup-file=no --project=$(project) -e $(_CLEANUP_643_SCRIPT)`,
             String)
    end
    @test run_scenario(get(ENV, "TZ", nothing)) == expected
    # ... and under offsets large enough that comparing local time with UTC
    # misplaces the 18h / 30h files (UTC+12 and UTC-12).
    if Sys.iswindows()
        @test_skip "POSIX TZ names are not understood by the Windows C runtime"
    else
        @test run_scenario("Etc/GMT-12") == expected
        @test run_scenario("Etc/GMT+12") == expected
    end
end
