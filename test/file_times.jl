# Backdate a file's mtime (Base has no `utime`); libuv does it on every platform.
function set_test_mtime(path::AbstractString, t::Float64)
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
