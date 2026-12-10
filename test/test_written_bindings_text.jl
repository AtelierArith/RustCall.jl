# What `write_bindings_to_file` writes, as text (#647).
#
# The source-text emitter prints the expression emitter's `Expr`s (free
# functions, methods and constructors, field accessors) rather than keeping a
# second, hand-written copy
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
            # A `$(cond ? nothing : ...)` hole in a `struct` body prints as a
            # field named `nothing`; none may reach the file.
            members = Any[]
            walk(x) = x isa Expr && (x.head === :struct ? append!(members, x.args[3].args) : foreach(walk, x.args))
            walk(modex)
            @test !isempty(members)
            @test !any(m -> m === :nothing || m === nothing, members)
        end
    end
end

@testset "a PyResult<()> success is Base.nothing, whatever the crate names (PR #661 review)" begin
    # The unit `Ok` value was spliced as the bare symbol `:nothing`, which an
    # argument or a crate item named `nothing` would capture: the call then
    # returned the argument, or failed to build `RustResult{Nothing, ...}`.
    sig = RustCall.RustFunctionSignature("touch", ["nothing"], ["i32"], "PyResult<()>", false, String[];
                                         symbol = "rustcall_touch", return_kind = :py_result, ok_type = "()")
    written = RustCall._emit_function_code(sig)
    @test occursin("(true, rustcall′Base.nothing)", written)
    @test !occursin("(true, nothing)", written)
    in_memory = string(RustCall._generate_crate_function_wrapper(sig))
    @test occursin("(true, Base.nothing)", in_memory)

    method = RustCall.RustMethod("touch", false, false, ["nothing"], ["i32"], "PyResult<()>";
                                 return_kind = :py_result, ok_type = "()")
    info = RustCall.RustStructInfo("Holder", String[], [method], "", Tuple{String, String}[], true,
                                   Dict{String, Bool}())
    in_memory = string(RustCall._generate_crate_method_wrapper(info, method))
    @test occursin("(true, Base.nothing)", in_memory)
    @test occursin("(true, rustcall′Base.nothing)", RustCall._emit_method_code(info, method))
end

@testset "a struct body's `nothing` hole is dropped before printing" begin
    # `_generate_crate_struct_wrapper` splices `nothing` in place of the
    # pointer-only constructor when an owned or optional-owner constructor
    # takes that call surface. Printed as is, the written file would declare a
    # field named `nothing` (#647).
    ex = quote
        mutable struct S
            ptr::Ptr{Cvoid}
            $(nothing)
        end
    end
    @test occursin(r"\n\s+nothing\n", string(Base.remove_linenums!(copy(ex))))
    RustCall._drop_nothing_members!(ex)
    printed = RustCall._emitted_source(ex)
    @test !occursin("nothing", printed)
    @test Meta.parse(printed) isa Expr
end

@testset "the prelude is the block @rust_crate splices, printed (#647)" begin
    info = RustCall.scan_crate(joinpath(_WB_FIXTURES, "sample_crate"))
    code = RustCall.emit_crate_module_code(info, "/tmp/libwritten_prelude.so")
    helpers = RustCall._emitted_source_statements(RustCall._crate_target_helpers_expr(info))
    @test occursin(helpers, code)
    # The header differs from the in-memory one only by its origin: the
    # written `__init__` checks the build environment without naming one.
    written_header = RustCall._crate_module_header_expr(:bindings_file;
        lib_path = "/tmp/libwritten_prelude.so", build_record = :R, preload = String[], pin_library = false)
    in_memory_header = RustCall._crate_module_header_expr(:rust_crate;
        lib_path = "/tmp/libwritten_prelude.so", build_record = :R, preload = String[], pin_library = false)
    w, m = string(written_header), string(in_memory_header)
    @test !occursin("origin = :rust_crate", w)
    @test occursin("origin = :rust_crate", m)
    # Only `@rust_crate` always declares `_PRELOAD_LIBRARIES`; a written file
    # does when it has something to preload.
    @test !occursin("_PRELOAD_LIBRARIES", w)
    @test occursin("_PRELOAD_LIBRARIES", m)
end
