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

# Only for disposable files and directories created by the test. Windows
# chmod cannot take away directory access. Set a non-inheriting rule on the
# fixture itself and remove it before the enclosing mktempdir cleans up.
function with_fixture_permissions(f, path, mode)
    if Sys.iswindows()
        everyone = "*S-1-1-0"  # independent of the runner's display language
        rights = if mode == 0o555
            "WD,AD"              # create files or subdirectories
        elseif mode == 0o000
            "RD,WD,AD"           # also read the file or list the directory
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
