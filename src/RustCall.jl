"""
    RustCall.jl

A Foreign Function Interface (FFI) package for calling Rust code from Julia
through a C-compatible ABI.

# Exported Macros
- `@rust`: Call a registered Rust function
- `@rust_str`: Compile and register Rust code (`rust\"\"\"...\"\"\"` string literal)
- `@rust_crate`: Bind an external Rust crate
- `@register_ffi_struct`: Register a Julia `isbitstype` struct for by-value FFI passing

# Example
```julia
using RustCall

# Define Rust code
rust\"\"\"
#[no_mangle]
pub extern "C" fn add(a: i32, b: i32) -> i32 {
    a + b
}
\"\"\"

# Call the function
result = @rust add(Int32(10), Int32(20))
```
"""
module RustCall

using Libdl

include("loading/state.jl")
include("loading/state_filter.jl")

# Include submodules in order of dependency
include("ffi/types.jl")
include("ffi/typetranslation.jl")
include("ffi/ffi_contract.jl")
# How emitted code names Base, Core and RustCall without a name a crate item
# could take (#528): `@_emitted`, `_emitted_type`, `_emitted_source`.
include("ffi/emitted_names.jl")
# A reader for Cargo's JSON output (`cargo metadata`, `--message-format=json`),
# used by pyo3/pyo3.jl. Depends on nothing. Until #538 it also read rustc's
# `--error-format=json` diagnostics, which is why it sits this early.
include("build/json.jl")
include("build/compiler.jl")
include("ffi/codegen.jl")
include("ffi/exceptions.jl")

# Where `Pkg.build` puts the two native build products, and where they are
# looked up again (#258). Included before cache.jl, which shares its depot
# selection, and written so `deps/build.jl` can include the same file.
include("native_layout.jl")
include("artifacts/publication.jl")
include("artifacts/extractor_identity.jl")

include("artifacts/cache.jl")

# The one load/unload path and the policy every front door names (#277):
# `load_artifact!` / `adopt_artifact!` / `unload_artifact!` and the per-door
# `LoadPolicy` constructors. Functions here reference RUST_LIBRARIES /
# CURRENT_LIB from ruststr.jl, which is resolved at call time, so it can sit
# right after cache.jl.
include("loading/loadpolicy.jl")

# Artifact identity (#278, Phase A). Also right after cache.jl: it is the
# identity layer the cache sits on and it needs nothing beyond
# exceptions.jl/compiler.jl (both already included) at load time;
# toolchain_fingerprint() from manifest.jl is only called at run time.
include("artifacts/artifact_id.jl")

# One environment snapshot per crate build (#481): the type every build path
# reads the environment through. Needs nothing at load time.
include("artifacts/build_env_snapshot.jl")

include("ffi/memory.jl")
include("ffi/numeric_buffer.jl")

# Phase 3: External library integration
include("build/dependencies.jl")
include("build/dependency_resolution.jl")
# Short on-disk names for full artifact keys, owned by the full key (#504).
# Before the Cargo files, whose constants name its owner record.
include("artifacts/short_name.jl")
include("build/cargoproject.jl")
include("build/cargobuild.jl")

include("macros/ruststr.jl")
include("loading/module_state.jl")
include("macros/rust_call_expansion.jl")
include("macros/rustmacro.jl")

# Phase 2: Generics support
include("macros/generic_types.jl")
include("macros/generics.jl")

# Phase 4: Object mapping support
include("ffi/structs.jl")

# Phase 5: #[julia] attribute support
include("macros/julia_functions.jl")
# The Julia name of every Rust item — function, method, field, struct, module (#514)
include("ffi/julia_names.jl")

# FFI manifest consumption (rustcall-extract CLI); depends on the types above
include("extractor/manifest.jl")

# The toolchain preflight of #490: the resolved rustc/cargo, the supported
# floor, and the extractor's status. Uses the compiler identity of
# artifact_id.jl and the extractor lookup of manifest.jl.
include("artifacts/toolchain_check.jl")

# Phase 6: External crate bindings (Maturin-like feature)
include("crate_bindings/crate_bindings.jl")

# The FFI surface report of #441: runs the wrapper generators of ruststr.jl
# and crate_bindings.jl in collecting mode (#454) and builds nothing, so it
# comes after both.
include("ffi/boundary_report.jl")

# PyO3 crates without a RustCall attribute: scan reporting and the link plan
# a wrapper crate needs (#275). Depends on scan_crate from crate_bindings.jl.
include("pyo3/pyo3.jl")

# The PyO3 Python-host path: build a PyO3 crate as the Python extension it
# already is, and hand the artifact to a Python implementation (#424 Phase 1).
# Interpreter-free itself; `RustCallPyO3HostExt` defines the import hook.
include("pyo3/pyo3_host.jl")

# Hot reload support
include("loading/hot_reload.jl")

# Cache the `__init__` helper-load path's native code in the package image.
# Must follow every include whose state containers the workload touches.
include("precompile.jl")

# Export public API — only macros/string literals are exported.
# All other identifiers are accessible via RustCall.XXX or import RustCall: XXX.
export @rust, @rust_str
export @rust_crate
# The by-value opt-in of #245. A macro, because it must define its method in
# the *calling* module for that method to survive the caller's precompilation.
export @register_ffi_struct

# Module initialization
function __init__()
    # A new identity for this process, before anything can consult a cache: a
    # `CallTargetCache` deserialised from a precompiled module carries the token
    # of the process that populated it, and must never be mistaken for a live
    # one (#253, #390 review).
    global SESSION_TOKEN = SessionToken()

    # Check for rustc availability
    if !check_rustc_available()
        @warn """
        No working rustc found. RustCall.jl resolves the compiler through RustToolChain.jl,
        which uses a `rustc` on PATH when there is one and otherwise the toolchain it
        provides through Julia's Artifacts system; neither could be run.

        To see the underlying error, run the same resolution yourself:
            using RustToolChain; run(`\$(RustToolChain.rustc()) --version`)

        Remedies: install Rust with rustup (https://rustup.rs) so a `rustc` is on PATH,
        or make the artifact download possible (network access, a writable depot) and
        retry. On Windows the artifact toolchain also needs the MSVC build tools; see the
        RustToolChain.jl README.
        """
    end

    # Try to load Rust helpers library
    if !try_load_rust_helpers()
        # Only show warning once, not on every test
        if !haskey(ENV, "RUSTCALL_SUPPRESS_HELPERS_WARNING")
            @warn """
            Rust helpers library not found. Ownership types (Box, Rc, Arc) will not work until the library is built.

            To build the library, run:
                using Pkg; Pkg.build("RustCall")
            Or from command line:
                julia --project -e 'using Pkg; Pkg.build("RustCall")'

            To suppress this warning, set:
                ENV["RUSTCALL_SUPPRESS_HELPERS_WARNING"] = "1"
            """
        end
    else
        @debug "Rust helpers library loaded successfully."
    end
end

end # module RustCall
