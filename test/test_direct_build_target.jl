using Test
using RustCall

include("file_times.jl")
include("fixture_permissions.jl")

# A crate that already declares `cdylib` is built in place by `@rust_crate`
# (`build_crate_directly`), and its build configuration is probed with
# `cargo rustc -- --print cfg` in the same directory. Neither may write into
# the crate: a package installed under a depot is read-only, and a crate's
# `target/` is not somewhere RustCall's cache can carry (#445). Both use
# `RustCall.crate_target_directory(crate)`, a directory under RustCall's cache.

const DBT_FIXTURE = joinpath(@__DIR__, "fixtures", "sample_crate")

_dbt_cargo_ok() = try
    success(`$(RustCall.cargo()) --version`)
catch
    false
end

# A copy of the fixture whose `rustcall_julia_macros` path dependency is
# absolute, so it builds from anywhere. The fixture's committed `Cargo.lock`
# comes along: a lockfile does not record path dependencies' locations.
function _dbt_copy_crate(root)
    crate = joinpath(root, "crate445")
    mkpath(joinpath(crate, "src"))
    cp(joinpath(DBT_FIXTURE, "src", "lib.rs"), joinpath(crate, "src", "lib.rs"))
    cp(joinpath(DBT_FIXTURE, "Cargo.lock"), joinpath(crate, "Cargo.lock"))
    manifest = replace(read(joinpath(DBT_FIXTURE, "Cargo.toml"), String),
                       "\"../../../deps/rustcall_julia_macros\"" =>
                       repr(RustCall.rustcall_runtime_crate_path()))
    write(joinpath(crate, "Cargo.toml"), manifest)
    return crate
end

_dbt_listing(dir) = sort!([relpath(joinpath(r, f), dir) for (r, _, fs) in walkdir(dir) for f in fs])

function _dbt_set_writable!(dir, writable::Bool)
    for (r, ds, fs) in walkdir(dir; topdown = false)
        for f in fs
            chmod(joinpath(r, f), writable ? 0o644 : 0o444)
        end
        for d in ds
            chmod(joinpath(r, d), writable ? 0o755 : 0o555)
        end
    end
    chmod(dir, writable ? 0o755 : 0o555)
    return nothing
end

@testset "crate_target_directory (#445)" begin
    mktempdir() do root
        withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache")) do
            a = mkpath(joinpath(root, "a"))
            b = mkpath(joinpath(root, "b"))
            ta = RustCall.crate_target_directory(a)
            # Under RustCall's cache, never under the crate.
            @test startswith(ta, RustCall.get_cache_dir())
            @test !startswith(ta, a)
            # Stable for one crate, however its path is spelled...
            @test RustCall.crate_target_directory(a) == ta
            @test RustCall.crate_target_directory(joinpath(a, ".")) == ta
            if !Sys.iswindows()
                link = joinpath(root, "link")
                symlink(a, link)
                @test RustCall.crate_target_directory(link) == ta
            end
            # ...and distinct between crates: two crates with the same package
            # name would otherwise overwrite each other's `target/release/lib*`.
            @test RustCall.crate_target_directory(b) != ta
            # The name is the short id, for Windows' path limit (#486); the
            # full key is recorded inside and decides isolation (#447 review).
            key = RustCall.artifact_key(RustCall.crate_target_id(a))
            @test basename(ta) == RustCall.artifact_short_id(key)
            RustCall._crate_target!(a)
            @test read(joinpath(ta, RustCall.CRATE_TARGET_KEY_FILE), String) == key
            # A second claim by the same crate is accepted...
            @test RustCall._crate_target!(a) == ta
            # ...one by a crate whose short id collides is refused, never
            # shared: a forged record stands in for the other crate.
            write(joinpath(ta, RustCall.CRATE_TARGET_KEY_FILE), "f"^64)
            @test_throws RustCall.RustError RustCall._crate_target!(a)
            rm(joinpath(ta, RustCall.CRATE_TARGET_KEY_FILE))
        end
    end
end

@testset "a direct @rust_crate build writes nothing into the crate (#445)" begin
    if !RustCall.check_rustc_available() || !_dbt_cargo_ok()
        @test_skip "rustc and cargo are required"
    else
        mktempdir() do root
            crate = _dbt_copy_crate(root)
            before = _dbt_listing(crate)
            _dbt_set_writable!(crate, false)
            read_only = fixture_is_read_only(crate)
            read_only || @info "The crate copy is still writable here (root, or Windows); checking only that nothing is written"
            try
                # A fresh process with a cold cache: nothing may short-circuit
                # the probe or the build.
                script = """
                    using RustCall
                    bindings = @rust_crate $(repr(crate)) name="DirectBuild445"
                    print(Base.invokelatest(bindings.add, Int32(2), Int32(3)), " ",
                          isdir(RustCall.crate_target_directory($(repr(crate)))))
                    """
                out = withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache"),
                              "RUSTCALL_SUPPRESS_HELPERS_WARNING" => "1") do
                    readchomp(`$(Base.julia_cmd()) --startup-file=no --project=$(pkgdir(RustCall)) -e $script`)
                end
                @test out == "5 true"
                @test _dbt_listing(crate) == before
                @test !isdir(joinpath(crate, "target"))
            finally
                _dbt_set_writable!(crate, true)
            end
        end
    end
end

@testset "the cfg probe of a cdylib crate writes nothing into the crate (#445)" begin
    if !_dbt_cargo_ok()
        @test_skip "cargo is required"
    else
        mktempdir() do root
            crate = _dbt_copy_crate(root)
            before = _dbt_listing(crate)
            withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache")) do
                cfg = RustCall._crate_build_cfg_text(crate)
                @test occursin("target_os=", cfg)
            end
            @test _dbt_listing(crate) == before
        end
    end
end

# The cache now holds live Cargo target directories, where Cargo creates and
# deletes temporary directories while it builds. Walking the cache for its
# size must tolerate an entry that vanishes (or cannot be read) mid-walk,
# rather than failing a caller that only asked how large the cache is (#445).
@testset "get_cache_size tolerates entries it cannot read (#445)" begin
    mktempdir() do root
        withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache")) do
            cache = RustCall.get_cache_dir()
            write(joinpath(cache, "lib.bin"), zeros(UInt8, 100))
            hidden = mkpath(joinpath(cache, "targets", "0000000000000000", "release", "deps", "rmetaXXXX"))
            write(joinpath(hidden, "partial"), zeros(UInt8, 7))
            # Listed but not searchable: the directory itself cannot be read
            # (mode 000), or its files cannot be stat-ed (mode 444, #447 review).
            # Windows supports denying a directory listing. Mode 444 also
            # exercises the distinct POSIX notion of directory search access.
            modes = Sys.iswindows() ? (0o000,) : (0o000, 0o444)
            for mode in modes
                with_fixture_permissions(hidden, mode) do
                    if !fixture_is_read_only(hidden)
                        @test_skip "a mode-$(string(mode; base = 8)) directory is still accessible here (root?)"
                    else
                        if mode == 0o000
                            @test_throws Base.IOError readdir(hidden)
                        end
                        @test RustCall.get_cache_size() == 100
                    end
                end
            end
        end
    end
end

# A caller that builds somewhere else passes that directory to the probe, so
# the probe shares its build (and a build script sees the same OUT_DIR). Hot
# reload rebuilds where `@rust_crate` builds — RustCall's target directory for
# the crate, never its own `target/` — and probes there (#447 review, #461).
@testset "the cfg probe follows an explicit target directory (#447 review)" begin
    if !_dbt_cargo_ok()
        @test_skip "cargo is required"
    else
        mktempdir() do root
            crate = _dbt_copy_crate(root)
            withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache")) do
                elsewhere = joinpath(root, "elsewhere")
                cfg = RustCall._crate_build_cfg_text(crate; target_directory = elsewhere)
                @test occursin("target_os=", cfg)
                @test isdir(elsewhere)
                @test !isdir(RustCall.crate_target_directory(crate))

                @test RustCall._scan_crate_signatures(crate) !== nothing
                @test !isdir(joinpath(crate, "target"))
                @test isdir(RustCall.crate_target_directory(crate))
            end
        end
    end
end

# Two crates whose short ids collide race for one directory. The owner record
# is created exclusively, so exactly one claimant wins and every other one is
# refused — never two owners of one directory (#495 review: a check-then-rename
# let two claimants both pass the check, the later rename replacing the first
# record). Many claimants, on threads where there are several, each with a
# distinct full key; and several processes started together.
@testset "one owner per crate target directory, however claims race (#495 review)" begin
    mktempdir() do root
        base = joinpath(root, "0123456789abcdef")
        keys = [string(i; base = 16, pad = 64) for i in 1:32]
        outcome = Vector{Any}(undef, length(keys))
        tasks = [Threads.@spawn begin
                     try
                         RustCall._claim_crate_target!(base, keys[i], "crate$(i)"; wait = 5)
                         outcome[i] = :won
                     catch e
                         outcome[i] = e
                     end
                 end for i in eachindex(keys)]
        foreach(wait, tasks)
        winners = findall(==(:won), outcome)
        @test length(winners) == 1
        @test all(o -> o === :won || o isa RustCall.RustError, outcome)
        @test read(joinpath(base, RustCall.CRATE_TARGET_KEY_FILE), String) == keys[only(winners)]
        # The winner claims again; a loser is still refused.
        @test RustCall._claim_crate_target!(base, keys[only(winners)], "again") === nothing
        loser = first(setdiff(eachindex(keys), winners))
        @test_throws RustCall.RustError RustCall._claim_crate_target!(base, keys[loser], "x"; wait = 0)
    end
    mktempdir() do root
        base = joinpath(root, "fedcba9876543210")
        go = joinpath(root, "go")
        script(i) = """
            using RustCall
            while !isfile($(repr(go))); sleep(0.01); end
            try
                RustCall._claim_crate_target!($(repr(base)), $(repr(string(i; base = 16, pad = 64))), "p"; wait = 10)
                print("won")
            catch e
                e isa RustCall.RustError || rethrow()
                print("lost")
            end
            """
        procs = [open(`$(Base.julia_cmd()) --startup-file=no --project=$(pkgdir(RustCall)) -e $(script(i))`, "r")
                 for i in 1:4]
        sleep(15)                      # let every child load RustCall and wait
        touch(go)
        results = [read(p, String) for p in procs]
        foreach(wait, procs)
        @test count(==("won"), results) == 1
        @test count(==("lost"), results) == 3
    end
    # A record left empty by a claimant that died before writing its key is
    # reported as such after the wait, not taken for a collision or ignored.
    mktempdir() do root
        base = mkpath(joinpath(root, "0000000000000000"))
        touch(joinpath(base, RustCall.CRATE_TARGET_KEY_FILE))
        err = try
            RustCall._claim_crate_target!(base, "a"^64, "c"; wait = 0.2)
            nothing
        catch e
            e
        end
        @test err isa RustCall.RustError
        @test occursin("incomplete", sprint(showerror, err))
    end
end

# The target directories are part of the Cargo cache: the documented
# maintenance calls measure, clear and age them like the cached libraries
# beside them (#447 review).
@testset "Cargo cache maintenance covers the target directories (#447 review)" begin
    mktempdir() do root
        withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache")) do
            crate = mkpath(joinpath(root, "crate"))
            target = RustCall.crate_target_directory(crate)
            @test startswith(target, RustCall.get_cargo_cache_dir())

            RustCall._mark_target_used!(target)
            @test isfile(joinpath(target, RustCall.TARGET_LAST_USED_STAMP))
            write(joinpath(mkpath(joinpath(target, "release", "deps")), "libdep.rlib"), zeros(UInt8, 1000))
            @test RustCall.get_cargo_cache_size() >= 1000

            # Aged by the last use RustCall recorded, not by Cargo's own files.
            stale = RustCall.crate_target_directory(mkpath(joinpath(root, "stale")))
            RustCall._mark_target_used!(stale)
            stamp = joinpath(stale, RustCall.TARGET_LAST_USED_STAMP)
            set_test_mtime(stamp, time() - 31 * 86400.0)
            RustCall.cleanup_old_cache(30)
            @test !isdir(stale)
            @test isdir(target)

            RustCall.clear_cargo_cache()
            @test !isdir(target)
            @test RustCall.get_cargo_cache_size() == 0
        end
    end
end

@testset "a probe records that it used its target directory (#447 review)" begin
    if !_dbt_cargo_ok()
        @test_skip "cargo is required"
    else
        mktempdir() do root
            crate = _dbt_copy_crate(root)
            withenv("RUSTCALL_CACHE_DIR" => joinpath(root, "cache")) do
                RustCall._crate_build_cfg_text(crate)
                @test isfile(joinpath(RustCall.crate_target_directory(crate),
                                      RustCall.TARGET_LAST_USED_STAMP))
            end
        end
    end
end
