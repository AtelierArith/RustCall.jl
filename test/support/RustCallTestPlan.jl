module RustCallTestPlan

# The cache tests count entries in shared directories. Keep Cargo builders
# out of those directories while a count is in progress.
const SERIAL = ("test_cache", "test_core_api", "test_cargo", "test_pyo3_wrapper",
                "test_pyo3_host")

# Importing PythonCall after PyO3 has initialized CPython in the same worker
# can crash during PythonCall.__init__. Each of these files gets a fresh worker.
const PYTHON_HOST = ("test_pyo3_host", "test_module_name_shadowing",
                     "test_readonly_crate_flavours")

# Each CI runner has an independent depot. New files stay in shard 1.
const SHARD_TWO = ("test_crate_build_paths", "test_rust_crate_precompile",
                   "test_hot_reload_record", "test_build_env_snapshot",
                   "test_module_name_shadowing", "test_direct_build_target",
                   "test_pyo3_link_plan")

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
