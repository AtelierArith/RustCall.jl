# What `write_bindings_to_file` writes, as text (#647).
#
# The source-text emitter prints the expression emitter's `Expr`s (free
# functions, field accessors) rather than keeping a second, hand-written copy
# of them. Printing an `Expr` has its own ways to go wrong, each checked here
# over every crate fixture the emitters run on: a line node (a path of the
# writing machine, and a byte difference between two machines), a spliced
# object with no source spelling, a name outside the format line's recorded
# surface, and output that differs between two emissions.

using Test
using RustCall

include(joinpath(@__DIR__, "bindings_surface.jl"))

const _WB_FIXTURES = joinpath(@__DIR__, "fixtures")

function _wb_pyo3_wrapper_info(path)
    info = RustCall.scan_crate(path)
    cargo_toml = RustCall.parse_cargo_toml(joinpath(path, "Cargo.toml"))
    sources = sort(RustCall.find_rust_sources(path))
    lib_root, tree_files = RustCall._crate_scan_inputs(path, cargo_toml, sources)
    source = RustCall.wrap_crate(tree_files; crate_name = info.name, cfg = :lenient,
                                 crate_root = lib_root, skip_unparsable = true)
    functions, structs, _, _ = RustCall._pyo3_wrapper_items(source.manifest)
    return RustCall.CrateInfo(info.name, info.path, info.version, info.dependencies,
                              functions, structs, info.source_files)
end

@testset "written bindings text (#647)" begin
    infos = Pair{String, Any}[
        "sample_crate" => RustCall.scan_crate(joinpath(_WB_FIXTURES, "sample_crate")),
    ]
    for fixture in ("sample_crate_pyo3", "sample_crate_pyo3_only")
        push!(infos, fixture => _wb_pyo3_wrapper_info(joinpath(_WB_FIXTURES, fixture)))
    end

    for (fixture, info) in infos
        @testset "$fixture" begin
            code = RustCall.emit_crate_module_code(info, "/tmp/libwritten_text.so")
            # Deterministic: no gensym, no address, no iteration order.
            @test code == RustCall.emit_crate_module_code(info, "/tmp/libwritten_text.so")
            @test !occursin("#=", code)
            @test !occursin("##", code)
            modex = only(filter(x -> x isa Expr && x.head === :module, Meta.parseall(code).args))
            @test isempty(_bindings_surface_findings(modex))
        end
    end
end
