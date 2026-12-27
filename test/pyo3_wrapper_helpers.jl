# Xcode ships Python3.framework. Homebrew uses Python.framework and can
# omit both the top-level binary link and the Versions/Current link.
function _has_python_framework(dir)
    for name in ("Python", "Python3")
        bundle = joinpath(dir, name * ".framework")
        isfile(joinpath(bundle, name)) && return true
        versions = joinpath(bundle, "Versions")
        isdir(versions) || continue
        any(v -> isfile(joinpath(v, name)), readdir(versions; join = true)) && return true
    end
    return false
end

# Shared by the PyO3 wrapper test files. A link-plan mode is not enough to
# decide whether a wrapper can be built: the interpreter directory may exist
# while its development package (and therefore the linkable library) does not.
function _linkable_python_library(dir::AbstractString)
    isempty(dir) && return false
    isdir(dir) || return false
    function has_library(prefix, suffix)
        return any(readdir(dir)) do name
            startswith(name, prefix) && endswith(name, suffix) && isfile(joinpath(dir, name))
        end
    end
    if Sys.islinux()
        return has_library("libpython", ".so")
    elseif Sys.isapple()
        return has_library("libpython", ".dylib") || _has_python_framework(dir)
    elseif Sys.iswindows()
        return has_library("python3", ".lib")
    end
    return false
end

function _link_libpython_wrapper(crate; features::Vector{String} = String[],
                                 default_features::Bool = true,
                                 cache_enabled::Bool = true,
                                 build_wrapper = RustCall.build_pyo3_wrapper)
    RustCall.check_rustc_available() || return nothing
    plan = RustCall.pyo3_link_plan(crate; features = features,
                                   default_features = default_features)
    if plan.mode !== :link_libpython
        @info "skipping the :link_libpython wrapper testset" reason = plan.reason
        return nothing
    end
    if !_linkable_python_library(plan.rpath)
        reason = isempty(plan.rpath) ?
            "the link plan has no interpreter library directory" :
            "no linkable Python library in $(plan.rpath)"
        @info "skipping the :link_libpython wrapper testset" reason
        return nothing
    end
    info = RustCall.scan_crate(crate)
    # Deliberately outside a try/catch: once the prerequisite is present, a
    # wrapper-generation, Cargo, compiler, or loading regression is a failure.
    return build_wrapper(info; features = features,
                         default_features = default_features,
                         cache_enabled = cache_enabled)
end
