# The aging scenario of #643, as a script so that it can also run in a child
# process under another time zone. With `max_age_days = 1`, a file 30 hours old
# is removed and one 18 hours old is kept, whatever the local UTC offset (the
# old local-vs-UTC comparison got one of them wrong under a ±12h offset).
using RustCall

include(joinpath(@__DIR__, "..", "file_times.jl"))

# An explicit offset must be in effect in this process. Midnight UTC
# on January 1, 2021 is noon on January 1 or December 31 at these offsets.
if !isempty(ARGS)
    t = Libc.TmStruct(1609459200.0)
    @assert t.hour == 12 && t.mday == parse(Int, only(ARGS))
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
        set_test_mtime(f, now_t - 30 * 3600.0)
    end
    for f in (young_rustc, young_cargo)
        set_test_mtime(f, now_t - 18 * 3600.0)
    end
    removed = RustCall.cleanup_old_cache(1)
    print(join([string(removed), string(isfile(old_rustc)), string(isfile(young_rustc)),
                string(isfile(old_cargo)), string(isfile(old_cfg)),
                string(isfile(young_cargo)), string(isfile(old_lock))], ","))
end
