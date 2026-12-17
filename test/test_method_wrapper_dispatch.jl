using Test
using RustCall

include(joinpath(@__DIR__, "bindings_surface.jl"))

@testset "Method wrapper and inline field accessor multiple dispatch (#688)" begin
    @testset "AbstractMethodReceiver and return-spec classification" begin
        ctor = RustCall.RustMethod("new", true, false, ["x"], ["i32"], "Self";
                                   is_constructor = true, returns_boxed_struct = true)
        static_fn = RustCall.RustMethod("version", true, false, String[], String[], "i32";
                                        is_constructor = false, returns_boxed_struct = false)
        inst_plain = RustCall.RustMethod("get", false, false, String[], String[], "i32";
                                         is_constructor = false, returns_boxed_struct = false)
        inst_self = RustCall.RustMethod("clone_self", false, false, String[], String[], "Self";
                                        is_constructor = false, returns_boxed_struct = true)
        inst_owned_str = RustCall.RustMethod("label", false, false, String[], String[], "String";
                                             is_constructor = false, returns_boxed_struct = false,
                                             return_abi = "string")
        inst_borrowed_str = RustCall.RustMethod("as_str", false, false, String[], String[], "&str";
                                                is_constructor = false, returns_boxed_struct = false,
                                                return_abi = "str")
        inst_res = RustCall.RustMethod("checked", false, false, String[], String[], "Result<i32, String>";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_kind = :result, ok_type = "i32", err_type = "String")
        ctor_res = RustCall.RustMethod("try_new", true, false, ["x"], ["i32"], "Result<Self, String>";
                                       is_constructor = true, returns_boxed_struct = true,
                                       return_kind = :result, ok_type = "Self", err_type = "String",
                                       ok_abi = "boxed")
        inst_opt = RustCall.RustMethod("maybe", false, false, String[], String[], "Option<i32>";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_kind = :option, inner_type = "i32")
        inst_pyres = RustCall.RustMethod("py_op", false, false, String[], String[], "PyResult<i32>";
                                         is_constructor = false, returns_boxed_struct = false,
                                         return_kind = :py_result, ok_type = "i32")

        @test RustCall._classify_method_receiver(ctor) isa RustCall._ConstructorReceiver
        @test RustCall._classify_method_receiver(static_fn) isa RustCall._StaticReceiver
        @test RustCall._classify_method_receiver(inst_plain) isa RustCall._InstanceReceiver
        @test RustCall._ConstructorReceiver <: RustCall.AbstractMethodReceiver
        @test RustCall._StaticReceiver <: RustCall.AbstractMethodReceiver
        @test RustCall._InstanceReceiver <: RustCall.AbstractMethodReceiver

        @test RustCall._BoxedStructReturnSpec <: RustCall.AbstractReturnSpec
        @test RustCall._BoxedResultReturnSpec <: RustCall.AbstractReturnSpec

        @test RustCall._classify_payload_return(:result) isa RustCall._ResultReturnSpec
        @test RustCall._classify_payload_return(:option) isa RustCall._OptionReturnSpec
        @test_throws ArgumentError RustCall._classify_payload_return(:plain)
        @test_throws ArgumentError RustCall._classify_payload_return(:py_result)

        @test RustCall._classify_method_return(ctor, "Demo") isa RustCall._BoxedStructReturnSpec
        @test RustCall._classify_method_return(ctor_res, "Demo") isa RustCall._BoxedResultReturnSpec
        @test RustCall._classify_method_return(static_fn, "Demo") isa RustCall._PlainReturnSpec
        @test RustCall._classify_method_return(inst_self, "Demo") isa RustCall._BoxedStructReturnSpec
        @test RustCall._classify_method_return(inst_owned_str, "Demo") isa RustCall._OwnedStringReturnSpec
        @test RustCall._classify_method_return(inst_borrowed_str, "Demo") isa RustCall._BorrowedStringReturnSpec
        @test RustCall._classify_method_return(inst_res, "Demo") isa RustCall._ResultReturnSpec
        @test RustCall._classify_method_return(inst_opt, "Demo") isa RustCall._OptionReturnSpec
        @test RustCall._classify_method_return(inst_pyres, "Demo") isa RustCall._PyResultReturnSpec

        # Inline constructor classification always resolves to boxed result or boxed struct.
        plain_ctor = RustCall.RustMethod("new", true, false, String[], String[], "Self";
                                         is_constructor = true, returns_boxed_struct = false)
        @test RustCall._classify_inline_method_return(RustCall._ConstructorReceiver(), plain_ctor, "Demo") isa RustCall._BoxedStructReturnSpec
        @test RustCall._classify_inline_method_return(RustCall._ConstructorReceiver(), ctor_res, "Demo") isa RustCall._BoxedResultReturnSpec
    end

    @testset "Payload plan and decode dispatch" begin
        info = RustCall.RustStructInfo(
            "Widget", String[], RustCall.RustMethod[], "", [("x", "i32")],
            true, Dict{String, Bool}(),
        )
        res_m = RustCall.RustMethod("checked", false, false, String[], String[], "Result<i32, String>";
                                    is_constructor = false, returns_boxed_struct = false,
                                    return_kind = :result, ok_type = "i32", err_type = "String")
        opt_m = RustCall.RustMethod("maybe", false, false, String[], String[], "Option<i32>";
                                    is_constructor = false, returns_boxed_struct = false,
                                    return_kind = :option, inner_type = "i32")
        bad_m = RustCall.RustMethod("plain", false, false, String[], String[], "i32";
                                    is_constructor = false, returns_boxed_struct = false,
                                    return_kind = :plain)

        res_plan = RustCall._method_payload_plan(info, res_m, "Widget_checked")
        opt_plan = RustCall._method_payload_plan(info, opt_m, "Widget_maybe")
        @test res_plan.kind === :result
        @test res_plan.struct_name === :CResult_Widget_checked
        @test opt_plan.kind === :option
        @test opt_plan.struct_name === :COption_Widget_maybe
        @test_throws ArgumentError RustCall._method_payload_plan(info, bad_m, "Widget_plain")

        res_decode = string(RustCall._payload_decode_expr(res_plan, :c_val, :free_fn))
        opt_decode = string(RustCall._payload_decode_expr(opt_plan, :c_val, :free_fn))
        @test occursin("is_ok == 1", res_decode)
        @test occursin("RustResult", res_decode)
        @test occursin("is_some == 1", opt_decode)
        @test occursin("RustOption", opt_decode)

        bad_plan = RustCall.MethodPayloadPlan(:unknown, :Bad, :(struct Bad end), "", (Int32, nothing), "")
        @test_throws ArgumentError RustCall._payload_decode_expr(bad_plan, :c_val, :C_NULL)
    end

    @testset "Crate method wrapper and PyResult wrapper dispatch" begin
        ctor = RustCall.RustMethod("new", true, false, ["x"], ["i32"], "Self";
                                   is_constructor = true, returns_boxed_struct = true)
        static_fn = RustCall.RustMethod("build", true, false, ["n"], ["i32"], "Self";
                                        is_constructor = false, returns_boxed_struct = true)
        inst_plain = RustCall.RustMethod("value", false, false, String[], String[], "i32";
                                         is_constructor = false, returns_boxed_struct = false)
        inst_str = RustCall.RustMethod("label", false, false, String[], String[], "String";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_abi = "string")
        inst_bstr = RustCall.RustMethod("tag", false, false, String[], String[], "&str";
                                        is_constructor = false, returns_boxed_struct = false,
                                        return_abi = "str")
        inst_opt = RustCall.RustMethod("maybe", false, false, String[], String[], "Option<i32>";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_kind = :option, inner_type = "i32")
        ctor_res = RustCall.RustMethod("try_new", true, false, ["x"], ["i32"], "Result<Self, String>";
                                       is_constructor = true, returns_boxed_struct = true,
                                       return_kind = :result, ok_type = "Self", err_type = "String",
                                       ok_abi = "boxed")
        py_ctor = RustCall.RustMethod("py_new", true, false, ["x"], ["i32"], "PyResult<Self>";
                                      is_constructor = true, returns_boxed_struct = true,
                                      return_kind = :py_result, ok_type = "Self")
        py_static = RustCall.RustMethod("py_ping", true, false, String[], String[], "PyResult<i32>";
                                        is_constructor = false, returns_boxed_struct = false,
                                        return_kind = :py_result, ok_type = "i32")
        py_inst = RustCall.RustMethod("py_get", false, false, String[], String[], "PyResult<i32>";
                                      is_constructor = false, returns_boxed_struct = false,
                                      return_kind = :py_result, ok_type = "i32")

        info = RustCall.RustStructInfo(
            "Widget", String[],
            [ctor, static_fn, inst_plain, inst_str, inst_bstr, inst_opt, ctor_res, py_ctor, py_static, py_inst],
            "", [("x", "i32")], true, Dict{String, Bool}(),
        )

        for m in info.methods
            ex = RustCall._generate_crate_method_wrapper(info, m)
            @test isempty(_bindings_surface_findings(ex))
        end

        static_with_bare = string(RustCall._generate_crate_method_wrapper(info, static_fn; bare = true))
        static_no_bare = string(RustCall._generate_crate_method_wrapper(info, static_fn; bare = false))
        @test occursin("function build(::Base.Type{Widget}, n)", static_with_bare)
        @test occursin("build(Widget, rustcall′arg1)", static_with_bare)
        @test !occursin("build(Widget, rustcall′arg1)", static_no_bare)

        py_static_src = string(RustCall._generate_crate_method_wrapper(info, py_static; bare = false))
        @test occursin("function py_ping(::Base.Type{Widget})", py_static_src)
        @test !occursin("py_ping(Widget)", py_static_src)

        py_inst_src = string(RustCall._generate_crate_method_wrapper(info, py_inst))
        @test occursin("_check_not_freed(rustcall′self, \"Widget\")", py_inst_src)
        @test occursin("PYO3_OPAQUE_ERROR", py_inst_src)
    end

    @testset "Inline method emission and AbstractInlineFieldSpec accessors" begin
        ctor = RustCall.RustMethod("new", true, false, ["x"], ["i32"], "Self";
                                   is_constructor = true, returns_boxed_struct = true)
        static_self = RustCall.RustMethod("default_val", true, false, String[], String[], "Self";
                                          is_constructor = false, returns_boxed_struct = true)
        inst_plain = RustCall.RustMethod("get_x", false, false, String[], String[], "i32";
                                         is_constructor = false, returns_boxed_struct = false)
        inst_self = RustCall.RustMethod("duplicate", false, false, String[], String[], "Self";
                                        is_constructor = false, returns_boxed_struct = true)
        inst_str = RustCall.RustMethod("label", false, false, String[], String[], "String";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_abi = "string")
        inst_bstr = RustCall.RustMethod("as_str", false, false, String[], String[], "&str";
                                        is_constructor = false, returns_boxed_struct = false,
                                        return_abi = "str")
        inst_res = RustCall.RustMethod("checked", false, false, String[], String[], "Result<i32, String>";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_kind = :result, ok_type = "i32", err_type = "String")
        inst_opt = RustCall.RustMethod("maybe", false, false, String[], String[], "Option<i32>";
                                       is_constructor = false, returns_boxed_struct = false,
                                       return_kind = :option, inner_type = "i32")

        info = RustCall.RustStructInfo(
            "InlineWidget", String[],
            [ctor, static_self, inst_plain, inst_self, inst_str, inst_bstr, inst_res, inst_opt],
            "",
            [("x", "i32"), ("name", "String"), ("tag", "&str")],
            true, Dict{String, Bool}();
            field_abis = Dict("x" => "", "name" => "string", "tag" => "str"),
            field_getters = Dict(
                "x" => "InlineWidget_get_x",
                "name" => "InlineWidget_get_name",
                "tag" => "InlineWidget_get_tag",
            ),
            field_setters = Dict(
                "x" => "InlineWidget_set_x",
                "name" => "InlineWidget_set_name",
            ),
        )

        # Field spec classification
        x_spec = RustCall._inline_field_spec(
            RustCall._classify_contract_return(RustCall._ffi_field_return(info, "x", "i32")),
            info, "x", "i32",
        )
        name_spec = RustCall._inline_field_spec(
            RustCall._classify_contract_return(RustCall._ffi_field_return(info, "name", "String")),
            info, "name", "String",
        )
        tag_spec = RustCall._inline_field_spec(
            RustCall._classify_contract_return(RustCall._ffi_field_return(info, "tag", "&str")),
            info, "tag", "&str",
        )
        @test x_spec isa RustCall._InlinePlainField
        @test x_spec.julia_type === Int32
        @test name_spec isa RustCall._InlineOwnedStringField
        @test !isempty(name_spec.free_symbol)
        @test tag_spec isa RustCall._InlineBorrowedStringField

        defs = RustCall.emit_julia_definitions(info)
        defs_str = string(defs)
        # No dead runtime `if true` / `if false` branch in instance methods.
        @test !occursin("if true", defs_str)
        @test !occursin("if false", defs_str)
        # Static non-constructor Self-returning method calls `_call_rust_constructor`.
        @test occursin("function (\$(Expr(:escape, :default_val)))(::Type{\$(Expr(:escape, :InlineWidget))})", defs_str)
        @test occursin("_call_rust_constructor(lib, \"rustcall_InlineWidget_default_val\"", defs_str)
        # Field accessors dispatch through `_read_inline_field` / `_write_inline_field!`.
        @test occursin("RustCall._read_inline_field", defs_str)
        @test occursin("RustCall._write_inline_field!", defs_str)
        @test !occursin("read_kind === :owned_string", defs_str)

        # Direct `_inline_method_payload_wrapper` check (static requires `static_type`)
        @test_throws ArgumentError RustCall._inline_method_payload_wrapper(
            info, inst_res, :checked, "rustcall_InlineWidget_checked",
            Any[], Any[], Any[], Any[]; self = nothing, static_type = nothing,
        )
        static_payload_ex = RustCall._inline_method_payload_wrapper(
            info, inst_opt, :maybe, "rustcall_InlineWidget_maybe",
            Any[], Any[], Any[], Any[]; self = nothing, static_type = :InlineWidget,
        )
        @test occursin("COptionType", string(static_payload_ex))
    end
end
