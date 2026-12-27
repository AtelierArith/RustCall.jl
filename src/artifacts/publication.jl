# Shared by deps/build.jl and RustCall. Keep this file independent of
# package state so the extractor can publish its identity during the build.

"""
    _publish_temp_path(path) -> String

Give each publisher a different staging name beside its destination. A fixed
`path * ".tmp"` lets concurrent writers truncate one another's files (#394,
#460). Keeping both paths in one directory permits a single rename.
"""
_publish_temp_path(path::AbstractString) =
    string(path, ".", getpid(), ".", string(rand(UInt64), base = 16), ".tmp")

"""
    _write_cache_record(write_record, path) -> String

Replace a metadata file only after its writer has finished and closed it.
A failed write or rename leaves the previous entry in place. Libraries have
separate first-publisher semantics in `_publish_cache_file`.
"""
function _write_cache_record(write_record, path::AbstractString)
    tmp = _publish_temp_path(path)
    try
        open(write_record, tmp, "w")
        # mv(...; force = true) can recursively remove the destination and
        # retry after a failed rename, including when it is a directory.
        return Base.rename(tmp, path)
    catch
        rm(tmp; force = true)
        rethrow()
    end
end
