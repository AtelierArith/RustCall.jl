# Unit tests for AbstractEmitTarget and AbstractReturnSpec multiple dispatch (#686).

using RustCall
using Test

struct _TestInlineAdoptedOwner
    ptr::Ptr{Cvoid}
    lib::String
    free::Ptr{Cvoid}
    alive::Base.RefValue{Bool}
    channel::Ptr{Cvoid}
end

struct _TestCrateAdoptedOwner
    ptr::Ptr{Cvoid}
    free::Ptr{Cvoid}
    alive::Base.RefValue{Bool}
    channel::Ptr{Cvoid}
end

@testset "AbstractEmitTarget and AbstractReturnSpec dispatch (#686)" begin
    @testset "AbstractEmitTarget hierarchy and target hooks" begin
        inline_t = RustCall._emit_target(true)
        crate_t = RustCall._emit_target(false)
        @test inline_t isa RustCall.InlineEmitTarget
        @test crate_t isa RustCall.CrateEmitTarget
        @test inline_t isa RustCall.AbstractEmitTarget
        @test crate_t isa RustCall.AbstractEmitTarget
        @test RustCall._emit_target_is_inline(inline_t)
        @test !RustCall._emit_target_is_inline(crate_t)

        scope = ["nested", "mod"]
        @test RustCall._emit_handle_scope(inline_t, scope) === nothing
        @test RustCall._emit_handle_scope(crate_t, scope) === scope
        @test RustCall._emit_receiver_sym(inline_t) === :self
        @test RustCall._emit_receiver_sym(crate_t) === RustCall._emitter_local("self")
        @test RustCall._emit_owned_lib_value(inline_t, :tgt) == :(tgt.lib_name)
        @test RustCall._emit_owned_lib_value(crate_t, :tgt) == ""

        # `_adopt_owned_return` dispatches constructor shape through `AbstractEmitTarget`.
        ptr = Ptr{Cvoid}(UInt(0x1234))
        alive = Ref(true)
        adopted_inline = RustCall._adopt_owned_return(
            _TestInlineAdoptedOwner, ptr, "my_lib", C_NULL, alive, C_NULL, true)
        @test adopted_inline isa _TestInlineAdoptedOwner
        @test adopted_inline.ptr == ptr && adopted_inline.lib == "my_lib"

        adopted_crate = RustCall._adopt_owned_return(
            _TestCrateAdoptedOwner, ptr, "ignored", C_NULL, alive, C_NULL, false)
        @test adopted_crate isa _TestCrateAdoptedOwner
        @test adopted_crate.ptr == ptr
    end

    @testset "_classify_contract_return covers all contract return forms" begin
        c_owned = RustCall.ffi_return_contract("String"; abi = "string", owner = "greet")
        s_owned = RustCall._classify_contract_return(c_owned)
        @test s_owned isa RustCall._OwnedStringReturnSpec
        @test s_owned.free_symbol == "greet_free_rust_string"

        c_borrowed = RustCall.ffi_return_contract("&str"; abi = "str")
        @test RustCall._classify_contract_return(c_borrowed) isa RustCall._BorrowedStringReturnSpec

        c_vec = RustCall.ffi_owned_vec_contract("Vec<i32>", "i32", "Boxed_free_vec_items")
        s_vec = RustCall._classify_contract_return(c_vec)
        @test s_vec isa RustCall._OwnedVecReturnSpec
        @test s_vec.element_type === Int32
        @test s_vec.free_symbol == "Boxed_free_vec_items"

        c_plain = RustCall.ffi_return_contract("i64")
        @test RustCall._classify_contract_return(c_plain) isa RustCall._PlainReturnSpec
    end

    @testset "_classify_function_return covers all function return forms" begin
        plain = RustCall.RustFunctionSignature("add", ["a"], ["i32"], "i32", false, String[])
        @test RustCall._classify_function_return(plain) isa RustCall._PlainReturnSpec

        preserving = RustCall.RustFunctionSignature("len", ["s"], ["&str"], "usize", false, String[];
                                                    arg_abis = ["str"])
        @test RustCall._classify_function_return(preserving) isa RustCall._PreservingReturnSpec

        res = RustCall.RustFunctionSignature("div", ["a"], ["i32"], "Result<i32, i32>", false, String[];
                                             return_kind = :result, ok_type = "i32", err_type = "i32")
        @test RustCall._classify_function_return(res) isa RustCall._ResultReturnSpec

        py_res = RustCall.RustFunctionSignature("py", ["a"], ["i32"], "PyResult<i32>", false, String[];
                                                return_kind = :py_result, ok_type = "i32")
        @test RustCall._classify_function_return(py_res) isa RustCall._PyResultReturnSpec

        opt = RustCall.RustFunctionSignature("find", ["a"], ["i32"], "Option<i32>", false, String[];
                                             return_kind = :option, inner_type = "i32")
        @test RustCall._classify_function_return(opt) isa RustCall._OptionReturnSpec
    end

    @testset "2-argument (AbstractEmitTarget, AbstractReturnSpec) dispatch resolves distinctly" begin
        inline_plain = which(RustCall._emit_function_wrapper,
                             (RustCall.InlineEmitTarget, RustCall._PlainReturnSpec,
                              RustCall.RustFunctionSignature, Any, String, Any, Any, Any, Any, Any))
        crate_plain = which(RustCall._emit_function_wrapper,
                            (RustCall.CrateEmitTarget, RustCall._PlainReturnSpec,
                             RustCall.RustFunctionSignature, Symbol, String, Vector{Symbol}, Any, Any, Any, Any))
        crate_result = which(RustCall._emit_function_wrapper,
                             (RustCall.CrateEmitTarget, RustCall._ResultReturnSpec,
                              RustCall.RustFunctionSignature, Symbol, String, Vector{Symbol}, Any, Any, Any, Any))
        crate_py_result = which(RustCall._emit_function_wrapper,
                                (RustCall.CrateEmitTarget, RustCall._PyResultReturnSpec,
                                 RustCall.RustFunctionSignature, Symbol, String, Vector{Symbol}, Any, Any, Any, Any))
        @test inline_plain !== crate_plain
        @test crate_plain !== crate_result
        @test crate_result !== crate_py_result

        m_inline_owned = which(RustCall._emit_preserving_call,
                               (RustCall.InlineEmitTarget, RustCall._OwnedStringReturnSpec,
                                RustCall.RustFunctionSignature, String, Symbol, Symbol, Any, Any))
        m_inline_borrowed = which(RustCall._emit_preserving_call,
                                  (RustCall.InlineEmitTarget, RustCall._BorrowedStringReturnSpec,
                                   RustCall.RustFunctionSignature, String, Symbol, Symbol, Any, Any))
        m_crate_owned = which(RustCall._emit_preserving_call,
                              (RustCall.CrateEmitTarget, RustCall._OwnedStringReturnSpec,
                               RustCall.RustFunctionSignature, String, Symbol, Symbol, Symbol, Symbol, Any, Any))
        m_crate_plain = which(RustCall._emit_preserving_call,
                              (RustCall.CrateEmitTarget, RustCall._PlainReturnSpec,
                               RustCall.RustFunctionSignature, String, Symbol, Symbol, Symbol, Symbol, Any, Any))
        @test m_inline_owned !== m_inline_borrowed
        @test m_crate_owned !== m_crate_plain
        @test m_inline_owned !== m_crate_owned

        r_owned = which(RustCall._emit_crate_field_read,
                        (RustCall._OwnedStringReturnSpec, RustCall.RustStructInfo, String, String, String, Any, Symbol))
        r_vec = which(RustCall._emit_crate_field_read,
                      (RustCall._OwnedVecReturnSpec, RustCall.RustStructInfo, String, String, String, Any, Symbol))
        r_plain = which(RustCall._emit_crate_field_read,
                        (RustCall._PlainReturnSpec, RustCall.RustStructInfo, String, String, String, Any, Symbol))
        @test r_owned !== r_vec && r_vec !== r_plain

        w_vec = which(RustCall._emit_crate_field_write,
                      (RustCall._VecWriteFieldSpec, RustCall.RustStructInfo, String, String, String, Any, Any, Symbol))
        w_owned = which(RustCall._emit_crate_field_write,
                        (RustCall._OwnedStringReturnSpec, RustCall.RustStructInfo, String, String, String, Any, Any, Symbol))
        w_plain = which(RustCall._emit_crate_field_write,
                        (RustCall._PlainReturnSpec, RustCall.RustStructInfo, String, String, String, Any, Any, Symbol))
        @test w_vec !== w_owned && w_owned !== w_plain
    end
end
