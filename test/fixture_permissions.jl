# Check the actual behavior since a privileged process can ignore mode bits.
function fixture_is_read_only(dir)
    try
        mktemp(dir) do _, _
            nothing
        end
        return false
    catch err
        err isa Union{SystemError, Base.IOError} || rethrow()
        return true
    end
end

# An elevated Windows runner may still list a directory with a deny rule.
# Hold a directory handle without sharing read access so a second listing
# fails even for that runner. Release it before the test removes the tree.
function with_exclusive_directory(f, path)
    file_list_directory = 0x00000001
    open_existing = 0x00000003
    file_flag_backup_semantics = 0x02000000
    handle = ccall((:CreateFileW, "kernel32"), stdcall, Ptr{Cvoid},
                   (Cwstring, UInt32, UInt32, Ptr{Cvoid}, UInt32, UInt32, Ptr{Cvoid}),
                   path, file_list_directory, 0, C_NULL, open_existing,
                   file_flag_backup_semantics, C_NULL)
    Base.windowserror("CreateFileW", handle == Ptr{Cvoid}(typemax(UInt)))
    try
        return f()
    finally
        ok = ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), handle)
        Base.windowserror("CloseHandle", ok == 0)
    end
end

# Only for disposable files and directories created by the test. Windows
# chmod cannot take away directory access. Set a non-inheriting rule on the
# fixture itself and remove it before the enclosing mktempdir cleans up.
function with_fixture_permissions(f, path, mode)
    if Sys.iswindows()
        if mode == 0o000 && isdir(path)
            return with_exclusive_directory(f, path)
        end
        everyone = "*S-1-1-0"  # independent of the runner's display language
        rights = if mode == 0o555
            "WD,AD"              # create files or subdirectories
        elseif mode == 0o000
            "RD,WD,AD"           # also read the file
        else
            throw(ArgumentError("unsupported Windows fixture mode"))
        end
        acl = joinpath(ENV["SystemRoot"], "System32", "icacls.exe")
        rule = "$(everyone):($(rights))"
        run(`$acl $path /deny $rule /q`)
        try
            return f()
        finally
            run(`$acl $path /remove:d $everyone /q`)
        end
    end
    before = filemode(path) & 0o777
    chmod(path, mode)
    try
        return f()
    finally
        chmod(path, before)
    end
end
