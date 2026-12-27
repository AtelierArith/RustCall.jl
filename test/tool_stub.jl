# Build a stand-in executable under a test's temporary directory. Rebuilds
# replace the file at the same path so a cached interpreter must be rechecked.
function build_tool_stub(dir, name; reply = "", python = nothing)
    exe = joinpath(dir, Sys.iswindows() ? name * ".exe" : name)
    source = joinpath(@__DIR__, "fixtures", "tool_stub.rs")
    cmd = RustCall.rustc_command(["--edition=2021", source, "-o", exe])
    run(addenv(cmd, "RUSTCALL_FIXTURE_PYTHON" => python, "RUSTCALL_FIXTURE_REPLY" => reply))
    return exe
end
