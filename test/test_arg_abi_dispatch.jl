# Unit tests for typed AbstractArgABI classification and dispatch (#684).

using RustCall
using Test

struct _SyntheticCustomArgABI <: RustCall.AbstractArgABI end

@testset "Typed AbstractArgABI classification and dispatch (#684)" begin
    handle = RustCall.RustHandleArg("Counter", String[], "Counter")

    @testset "classification maps every manifest ABI to a concrete AbstractArgABI" begin
        @test RustCall._classify_arg_abi("i32", "") isa RustCall._ByValueArgABI
        @test RustCall._classify_arg_abi("*const u8", "") isa RustCall._PassthroughArgABI
        @test RustCall._classify_arg_abi("OpaqueType", "") isa RustCall._PassthroughArgABI

        s_str = RustCall._classify_arg_abi("&str", "str")
        @test s_str isa RustCall._StringArgABI
        @test s_str.raw_abi == "str"

        s_string = RustCall._classify_arg_abi("String", "string")
        @test s_string isa RustCall._StringArgABI
        @test s_string.raw_abi == "string"

        @test RustCall._classify_arg_abi("Option<&str>", "option_str") isa RustCall._OptionStrArgABI

        s_cb = RustCall._classify_arg_abi("extern \"C\" fn(i32) -> i32", "callback";
                                          callback = (["i32"], "i32"))
        @test s_cb isa RustCall._CallbackArgABI
        @test s_cb.callback_args == ["i32"]
        @test s_cb.callback_return == "i32"

        s_opt_scalar = RustCall._classify_arg_abi("Option<i32>", "option_scalar";
                                                  slice_element = "i32")
        @test s_opt_scalar isa RustCall._OptionScalarArgABI
        @test s_opt_scalar.element == "i32"

        s_slice = RustCall._classify_arg_abi("&[f64]", "slice";
                                             slice_element = "f64", slice_length = "usize")
        @test s_slice isa RustCall._SliceArgABI
        @test !s_slice.mutable && !s_slice.optional

        s_slice_mut = RustCall._classify_arg_abi("&mut [f64]", "slice_mut";
                                                 slice_element = "f64", slice_length = "usize")
        @test s_slice_mut isa RustCall._SliceArgABI
        @test s_slice_mut.mutable && !s_slice_mut.optional

        s_opt_slice = RustCall._classify_arg_abi("Option<&mut [i32]>", "option_slice_mut";
                                                 slice_element = "i32", slice_length = "usize")
        @test s_opt_slice isa RustCall._SliceArgABI
        @test s_opt_slice.mutable && s_opt_slice.optional

        s_handle = RustCall._classify_arg_abi("&Counter", "handle"; handle)
        @test s_handle isa RustCall._HandleArgABI
        @test !s_handle.mutable && !s_handle.optional

        s_handle_opt_mut = RustCall._classify_arg_abi("Option<&mut Counter>", "handle_optional_mut"; handle)
        @test s_handle_opt_mut isa RustCall._HandleArgABI
        @test s_handle_opt_mut.mutable && s_handle_opt_mut.optional

        @test RustCall._classify_arg_abi("&Counter", "handle") isa RustCall._MissingHandleArgABI
        @test RustCall._classify_arg_abi("Option<&Counter>", "optional_borrow";
                                         borrow_reason = "ambiguous") isa RustCall._UnresolvedOptionalHandleArgABI
        @test RustCall._classify_arg_abi("Option<&Counter>", "handle_optional") isa RustCall._UnresolvedOptionalHandleArgABI
        @test RustCall._classify_arg_abi("&Counter", "borrow_unresolved";
                                         borrow_reason = "unresolved") isa RustCall._UnresolvedBorrowArgABI
    end

    @testset "_arg_needs_preserving_wrapper defaults fail-safe to true" begin
        @test !RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("i32", ""))
        @test !RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("*const u8", ""))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("&str", "str"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("Option<&str>", "option_str"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("Option<i32>", "option_scalar"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("&[f64]", "slice"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("Option<&mut [f64]>", "option_slice_mut"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("&Counter", "handle"; handle))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("&Counter", "handle"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("Option<&Counter>", "optional_borrow"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("&Counter", "borrow_unresolved"))
        @test RustCall._arg_needs_preserving_wrapper(RustCall._classify_arg_abi("extern \"C\" fn() -> ()", "callback"))
        # Any future AbstractArgABI subtype defaults to preserving rather than silently skipping GC.@preserve.
        @test RustCall._arg_needs_preserving_wrapper(_SyntheticCustomArgABI())
    end

    @testset "_uses_string_ffi agrees with AbstractArgABI dispatch" begin
        plain = RustCall.RustFunctionSignature("add", ["a", "b"], ["i32", "i32"], "i32", false, String[])
        @test !RustCall._uses_string_ffi(plain)

        # Slice signature with hand-built empty slice metadata still selects preserving wrapper without throwing.
        slice_sig = RustCall.RustFunctionSignature("sum", ["xs"], ["&[f64]"], "f64", false, String[];
                                                   arg_abis = ["slice"])
        @test RustCall._uses_string_ffi(slice_sig)

        opt_scalar_sig = RustCall.RustFunctionSignature("opt", ["x"], ["Option<i32>"], "i32", false, String[];
                                                        arg_abis = ["option_scalar"])
        @test RustCall._uses_string_ffi(opt_scalar_sig)

        cb_sig = RustCall.RustFunctionSignature("apply", ["f"], ["extern \"C\" fn(i32) -> i32"], "i32", false, String[];
                                                arg_abis = ["callback"],
                                                callback_args = [["i32"]],
                                                callback_returns = ["i32"])
        @test RustCall._uses_string_ffi(cb_sig)
    end

    @testset "left-to-right argument planning error order is preserved" begin
        # An earlier unresolved optional borrow fails before a later unknown ABI is parsed.
        @test_throws RustCall.RustError RustCall._string_arg_plan(
            ["first", "second"],
            ["Option<&Counter>", "i32"],
            ["optional_borrow", "not_a_real_abi"],
            identity;
            context = "order_check",
        )
    end
end
