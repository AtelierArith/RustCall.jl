module RustCallTestPlan

# The cache tests count entries in shared directories. Keep Cargo builders
# out of those directories while a count is in progress.
const SERIAL = ("test_cache", "test_core_api", "test_cargo", "test_pyo3_wrapper",
                "test_pyo3_host")

# Importing PythonCall after PyO3 has initialized CPython in the same worker
# can crash during PythonCall.__init__. Each of these files gets a fresh worker.
const PYTHON_HOST = ("test_pyo3_host", "test_module_name_shadowing",
                     "test_readonly_crate_flavours")

# Shard 1 also pays for SERIAL, including the PyO3 wrapper builds. Each
# runner has an independent depot. Send long parallel Cargo builds to the
# second runner and leave new files on the first by default. When adjusting
# this list, compare file times from --verbose and both CI job durations.
const SHARD_TWO = (
    "test_build_env_snapshot",
    "test_crate_build_paths",
    "test_destructor_panics",
    "test_direct_build_target",
    "test_glob_owner_borrows",
    "test_hot_reload_record",
    "test_julia_keyword_names",
    "test_module_name_shadowing",
    "test_module_symbols",
    "test_pyo3_link_plan",
    "test_pyo3_public_routes",
    "test_pyo3_resolver_context",
    "test_readonly_crate_flavours",
    "test_rust_crate_precompile",
)

# ParallelTestRunner matches prefixes and silently ignores unknown names.
# Check each positive prefix before filtering, even if another prefix matches.
function check_prefixes(names, selectors)
    for prefix in selectors
        startswith(prefix, "!") && continue
        any(startswith(prefix), names) && continue
        throw(ArgumentError("No test starts with $(repr(prefix)). Use --list to see available tests."))
    end
    return nothing
end

function partition(testsuite, shard; require_tests = false)
    shard in ("", "1", "2") || throw(ArgumentError("Invalid RUSTCALL_CI_SHARD: $shard"))
    parallel, serial = empty(testsuite), empty(testsuite)
    for (name, body) in testsuite
        if !isempty(shard) && (name in SHARD_TWO) != (shard == "2")
            continue
        end
        suite = name in SERIAL ? serial : parallel
        suite[name] = body
    end
    if require_tests && isempty(parallel) && isempty(serial)
        throw(ArgumentError("No tests selected for --full. Check filters and RUSTCALL_CI_SHARD."))
    end
    return parallel, serial
end

end
