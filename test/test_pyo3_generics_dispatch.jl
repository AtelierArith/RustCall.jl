using Test
using RustCall

@testset "PyO3 host/link-plan and generic monomorphized-call multiple dispatch (#694)" begin
    @testset "PyO3 shape kind, host return, and receiver dispatch" begin
        for (sym, T) in (
            (:unit, RustCall._PyUnitShape),
            (:scalar, RustCall._PyScalarShape),
            (:string, RustCall._PyStringShape),
            (:vec, RustCall._PyVecShape),
            (:option, RustCall._PyOptionShape),
            (:array, RustCall._PyArrayShape),
            (:injected, RustCall._PyInjectedShape),
            (:opaque, RustCall._PyOpaqueShape),
            (:unknown_shape, RustCall._PyOpaqueShape),
        )
            k = RustCall._pyo3_shape_kind(sym)
            @test k isa T
            @test k isa RustCall.AbstractPyO3ShapeKind
        end

        @test RustCall._pyo3_shape_is_injected(RustCall._PyInjectedShape())
        @test !RustCall._pyo3_shape_is_injected(RustCall._PyScalarShape())

        s_unit = RustCall.PyO3Shape(:unit)
        s_i32 = RustCall.PyO3Shape(:scalar, "i32", -1, nothing)
        s_str = RustCall.PyO3Shape(:string)
        s_vec = RustCall.PyO3Shape(:vec, "", -1, s_i32)
        s_opt = RustCall.PyO3Shape(:option, "", -1, s_i32)
        s_opt_opaque = RustCall.PyO3Shape(:option, "", -1, RustCall.PyO3Shape(:opaque))
        s_arr0 = RustCall.PyO3Shape(:array, "u8", 0, nothing)
        s_arr1 = RustCall.PyO3Shape(:array, "f64", 1, nothing)
        s_arr2 = RustCall.PyO3Shape(:array, "f32", 2, nothing)
        s_arrN = RustCall.PyO3Shape(:array, "i32", -1, nothing)

        @test RustCall._pyo3_host_read_type(s_unit) === :Nothing
        @test RustCall._pyo3_host_read_type(s_i32) === :Int32
        @test RustCall._pyo3_host_read_type(s_str) === :String
        @test RustCall._pyo3_host_read_type(s_vec) == :(Vector{Int32})
        @test RustCall._pyo3_host_read_type(s_opt) === :Int32
        @test RustCall._pyo3_host_read_type(s_arr0) === :UInt8
        @test RustCall._pyo3_host_read_type(s_arr1) == :(Vector{Float64})
        @test RustCall._pyo3_host_read_type(s_arr2) == :(Matrix{Float32})
        @test RustCall._pyo3_host_read_type(s_arrN) == :(Array{Int32})
        @test RustCall._pyo3_host_read_type(RustCall.PyO3Shape(:opaque)) === :Any

        @test RustCall._pyo3_host_result_type(s_opt) == :(Union{Nothing, Int32})
        @test RustCall._pyo3_host_result_type(s_opt_opaque) === :Any
        @test RustCall._pyo3_host_result_type(s_i32) === :Int32

        @test RustCall._classify_pyo3_host_return(:py_result, s_i32) isa RustCall._PyHostResultReturn
        @test RustCall._classify_pyo3_host_return(:unit, s_i32) isa RustCall._PyHostUnitReturn
        @test RustCall._classify_pyo3_host_return(:plain, s_unit) isa RustCall._PyHostUnitReturn
        @test RustCall._classify_pyo3_host_return(:plain, s_i32) isa RustCall._PyHostValueReturn

        res_def = string(RustCall._pyo3_host_single_def(:f, Any[], :(m.f()), :py_result, s_i32, nothing))
        unit_def = string(RustCall._pyo3_host_single_def(:g, Any[], :(m.g()), :unit, s_unit, nothing))
        val_def = string(RustCall._pyo3_host_single_def(:h, Any[], :(m.h()), :plain, s_i32, nothing))
        @test occursin("PyException", res_def)
        @test occursin("return Base.nothing", unit_def)
        @test occursin("_pyo3_from_python", val_def)

        ctor = RustCall.RustMethod("new", true, false, ["x"], ["i32"], "Self";
                                   is_constructor = true,
                                   py_arg_shapes = Union{Nothing, RustCall.PyO3Shape}[s_i32],
                                   py_return_shape = RustCall.PyO3Shape(:opaque))
        cls_m = RustCall.RustMethod("from_cls", false, false, ["cls", "x"], ["PyObject", "i32"], "i32";
                                    is_constructor = false, is_classmethod = true,
                                    py_arg_shapes = Union{Nothing, RustCall.PyO3Shape}[RustCall.PyO3Shape(:opaque), s_i32],
                                    py_return_shape = s_i32)
        inst_m = RustCall.RustMethod("get", false, false, String[], String[], "i32";
                                     is_constructor = false, py_return_shape = s_i32)
        @test RustCall._classify_pyo3_host_receiver(ctor) isa RustCall._ConstructorReceiver
        @test RustCall._classify_pyo3_host_receiver(cls_m) isa RustCall._StaticReceiver
        @test RustCall._classify_pyo3_host_receiver(inst_m) isa RustCall._InstanceReceiver

        cls_base = :(_pyo3_module().Demo)
        @test occursin("Demo(", string(only(RustCall._pyo3_host_method_expr(:Demo, cls_base, ctor))))
        @test occursin("from_cls(x)", string(only(RustCall._pyo3_host_method_expr(:Demo, cls_base, cls_m))))
        @test occursin("rustcall′obj::Demo", string(only(RustCall._pyo3_host_method_expr(:Demo, cls_base, inst_m))))
    end

    @testset "PyO3LinkPlan mode dispatch" begin
        @test RustCall._pyo3_link_mode(:python_free) isa RustCall._PythonFreeLinkMode
        @test RustCall._pyo3_link_mode(:link_libpython) isa RustCall._LinkLibPythonMode
        @test RustCall._pyo3_link_mode(:unlinkable) isa RustCall._UnlinkableMode
        @test RustCall._PythonFreeLinkMode <: RustCall.AbstractPyO3LinkMode
        @test RustCall._LinkLibPythonMode <: RustCall.AbstractPyO3LinkMode
        @test RustCall._UnlinkableMode <: RustCall.AbstractPyO3LinkMode
        @test_throws ArgumentError RustCall._pyo3_link_mode(:bad_mode)

        p_free = RustCall.PyO3LinkPlan(:python_free, String[], "", "no pyo3")
        p_unlk = RustCall.PyO3LinkPlan(:unlinkable, String[], "", "extension-module")
        p_miss = RustCall.PyO3LinkPlan(:link_libpython, String[], "", "missing libdir")
        p_link = RustCall.PyO3LinkPlan(:link_libpython, String[], "/opt/py/lib", "ok")
        p_bad = RustCall.PyO3LinkPlan(:invalid, String[], "", "bad")

        @test RustCall.pyo3_link_rustflags(p_free) == String[]
        @test_throws RustCall.RustError RustCall.pyo3_link_rustflags(p_unlk)
        @test_throws RustCall.RustError RustCall.pyo3_link_rustflags(p_miss)
        @test_throws ArgumentError RustCall.pyo3_link_rustflags(p_bad)
        flags = RustCall.pyo3_link_rustflags(p_link)
        @test "-L" in flags
        @test "native=/opt/py/lib" in flags
    end

    @testset "Generic monomorphized arg and return dispatch" begin
        @test RustCall._monomorphized_arg_kind("option_str") isa RustCall._MonoOptionStrArg
        @test RustCall._monomorphized_arg_kind("string") isa RustCall._MonoStringArg
        @test RustCall._monomorphized_arg_kind("str") isa RustCall._MonoStringArg
        @test RustCall._monomorphized_arg_kind("") isa RustCall._MonoPlainArg
        @test RustCall._monomorphized_arg_kind("handle") isa RustCall._MonoPlainArg

        @test RustCall._generic_return_spec(:none) isa RustCall._PlainReturnSpec
        @test RustCall._generic_return_spec(:owned) isa RustCall._OwnedStringReturnSpec
        @test RustCall._generic_return_spec(:borrowed) isa RustCall._BorrowedStringReturnSpec
        @test_throws ArgumentError RustCall._generic_return_spec(:invalid)

        info = RustCall.FunctionInfo(
            "demo_fn", "demo_lib", Int32, Type[String, String, Int32], C_NULL,
            ["option_str", "str", ""], :none, C_NULL, C_NULL, C_NULL, 0,
        )
        strings = String[]
        call_args = Any[]
        RustCall._push_monomorphized_arg!(RustCall._MonoOptionStrArg(), strings, call_args, info, 1, nothing)
        @test length(strings) == 1 && strings[1] == ""
        @test call_args[1] === Int32(0) && call_args[3] === Csize_t(0)

        RustCall._push_monomorphized_arg!(RustCall._MonoOptionStrArg(), strings, call_args, info, 1, "hi")
        @test strings[2] == "hi" && call_args[4] === Int32(1) && call_args[6] === Csize_t(2)

        RustCall._push_monomorphized_arg!(RustCall._MonoStringArg(), strings, call_args, info, 2, "ok")
        @test strings[3] == "ok" && call_args[8] === Csize_t(2)

        RustCall._push_monomorphized_arg!(RustCall._MonoPlainArg(), strings, call_args, info, 3, 42)
        @test call_args[9] === Int32(42)
    end
end
