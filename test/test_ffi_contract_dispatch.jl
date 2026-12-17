using Test
using RustCall

@testset "FFI contract ABI, direction, and strictness multiple dispatch (#690)" begin
    @testset "Direction, ABI kind, and strict mode hierarchies" begin
        @test RustCall._ArgumentDirection <: RustCall.AbstractFFIDirection
        @test RustCall._ReturnDirection <: RustCall.AbstractFFIDirection
        @test RustCall._ffi_direction(:argument) isa RustCall._ArgumentDirection
        @test RustCall._ffi_direction(:return) isa RustCall._ReturnDirection
        @test RustCall._ffi_direction_symbol(RustCall._ArgumentDirection()) === :argument
        @test RustCall._ffi_direction_symbol(RustCall._ReturnDirection()) === :return
        @test_throws ArgumentError RustCall._ffi_direction(:invalid)

        for (sym, T) in (
            (:void, RustCall._VoidABI),
            (:by_value, RustCall._ByValueABI),
            (:pointer, RustCall._PointerABI),
            (:ptr_len, RustCall._PtrLenABI),
            (:ptr_len_cap, RustCall._PtrLenCapABI),
            (:callback, RustCall._CallbackABI),
            (:option_scalar, RustCall._OptionScalarABI),
            (:option_str, RustCall._OptionStrABI),
            (:unknown, RustCall._UnknownABI),
        )
            k = RustCall._ffi_abi_kind(sym)
            @test k isa T
            @test k isa RustCall.AbstractFFIABIKind
            @test RustCall._ffi_abi_symbol(k) === sym
        end
        @test RustCall._ffi_abi_kind(:not_an_abi) isa RustCall._UnknownABI

        @test RustCall._ffi_is_single_slot_return(RustCall._VoidABI())
        @test RustCall._ffi_is_single_slot_return(RustCall._ByValueABI())
        @test RustCall._ffi_is_single_slot_return(RustCall._PointerABI())
        @test !RustCall._ffi_is_single_slot_return(RustCall._PtrLenABI())
        @test !RustCall._ffi_is_single_slot_return(RustCall._PtrLenCapABI())
        @test !RustCall._ffi_is_single_slot_return(RustCall._CallbackABI())
        @test !RustCall._ffi_is_single_slot_return(RustCall._UnknownABI())

        @test RustCall._ffi_strict_mode(:error) isa RustCall._StrictErrorMode
        @test RustCall._ffi_strict_mode(:warn) isa RustCall._StrictWarnMode
        @test RustCall._ffi_strict_mode(:none) isa RustCall._StrictNoneMode
        @test_throws ArgumentError RustCall._ffi_strict_mode(:strict)
    end

    @testset "2D (ABI kind, direction) dispatch rules" begin
        arg_dir = RustCall._ArgumentDirection()
        ret_dir = RustCall._ReturnDirection()

        # Slots and aggregate dispatch
        @test RustCall.ffi_slots(RustCall._VoidABI()) == Type[]
        @test RustCall.ffi_slots(RustCall._PtrLenABI()) == Type[Ptr{UInt8}, Csize_t]
        @test RustCall.ffi_slots(RustCall._PtrLenCapABI()) == Type[Ptr{UInt8}, Csize_t, Csize_t]
        @test RustCall.ffi_slots(RustCall._CallbackABI()) == Type[Ptr{Cvoid}]
        @test_throws ArgumentError RustCall.ffi_slots(RustCall._ByValueABI())
        @test_throws ArgumentError RustCall.ffi_slots(:bogus)

        @test RustCall.ffi_aggregate_type(RustCall._PtrLenABI()) === RustCall.CRustStr
        @test RustCall.ffi_aggregate_type(RustCall._PtrLenCapABI()) === RustCall.CRustString
        @test RustCall.ffi_aggregate_type(RustCall._ByValueABI()) === nothing
        @test RustCall.ffi_aggregate_type(:unknown) === nothing

        @test RustCall._ffi_positional_aggregate(RustCall._PtrLenABI(), ret_dir) === RustCall.CRustStr
        @test RustCall._ffi_positional_aggregate(RustCall._PtrLenABI(), arg_dir) === nothing
        @test RustCall._ffi_positional_aggregate(RustCall._PtrLenCapABI(), ret_dir) === RustCall.CRustString
        @test RustCall._ffi_positional_aggregate(RustCall._PtrLenCapABI(), arg_dir) === nothing

        # Ownership 2D dispatch
        @test RustCall._ffi_ownership_for(RustCall._VoidABI(), arg_dir) === :none
        @test RustCall._ffi_ownership_for(RustCall._VoidABI(), ret_dir) === :none
        @test RustCall._ffi_ownership_for(RustCall._ByValueABI(), arg_dir) === :none
        @test RustCall._ffi_ownership_for(RustCall._ByValueABI(), ret_dir) === :none
        @test RustCall._ffi_ownership_for(RustCall._PtrLenABI(), arg_dir) === :owned_by_julia
        @test RustCall._ffi_ownership_for(RustCall._PtrLenCapABI(), arg_dir) === :owned_by_julia
        @test RustCall._ffi_ownership_for(RustCall._CallbackABI(), arg_dir) === :owned_by_julia
        @test RustCall._ffi_ownership_for(RustCall._PtrLenCapABI(), ret_dir) === :owned_by_rust
        @test RustCall._ffi_ownership_for(RustCall._PtrLenABI(), ret_dir) === :borrowed
        @test RustCall._ffi_ownership_for(RustCall._PointerABI(), ret_dir) === :unknown
        # Legacy Symbol signature compatibility
        @test RustCall._ffi_ownership_for(:ptr_len_cap, :return) === :owned_by_rust
        @test RustCall._ffi_ownership_for(:ptr_len, :argument) === :owned_by_julia

        # Directional ABI & derived free symbol
        owned_row = RustCall.FFIType("OwnedBuf", Ptr{UInt8}, RustCall.RustString, :RustString,
                                     :ptr_len_cap, :owned_by_rust, "")
        @test RustCall._ffi_directional_abi(owned_row, arg_dir) isa RustCall._PtrLenABI
        @test RustCall._ffi_directional_abi(owned_row, ret_dir) isa RustCall._PtrLenCapABI
        @test RustCall._ffi_directional_abi(owned_row, :argument) === :ptr_len
        @test RustCall._ffi_directional_abi(owned_row, :return) === :ptr_len_cap

        @test RustCall._ffi_derived_free_symbol(RustCall._PtrLenCapABI(), ret_dir, "demo") == "demo_free_rust_string"
        @test RustCall._ffi_derived_free_symbol(RustCall._PtrLenCapABI(), arg_dir, "demo") === nothing
        @test RustCall._ffi_derived_free_symbol(RustCall._PtrLenABI(), ret_dir, "demo") === nothing
        @test RustCall._ffi_derived_free_symbol(RustCall._PtrLenCapABI(), ret_dir, nothing) === nothing

        # Manifest ABI column direction dispatch
        @test RustCall._ffi_manifest_abi_kind("string", arg_dir) isa RustCall._PtrLenABI
        @test RustCall._ffi_manifest_abi_kind("string", ret_dir) isa RustCall._PtrLenCapABI
        @test RustCall._ffi_manifest_abi_kind("str", ret_dir) isa RustCall._PtrLenABI
        @test RustCall._ffi_manifest_abi_kind("option_str", arg_dir) isa RustCall._OptionStrABI
        @test_throws ArgumentError RustCall._ffi_manifest_abi_kind("option_str", ret_dir)
        @test RustCall._ffi_manifest_abi_kind("callback", arg_dir) isa RustCall._CallbackABI
        @test_throws ArgumentError RustCall._ffi_manifest_abi_kind("callback", ret_dir)

        # Symbol-based `_ffi_positional` compatibility
        c = RustCall._ffi_positional("String", :return, :ptr_len_cap, RustCall.RustString,
                                     :owned_by_rust, "shout")
        @test c.direction === :return
        @test c.abi === :ptr_len_cap
        @test c.aggregate_type === RustCall.CRustString
        @test c.free_symbol == "shout_free_rust_string"
    end

    @testset "Strictness mode dispatch" begin
        @test RustCall._handle_unsupported_return(
            RustCall._StrictNoneMode(), "Vec<i32>", "", "demo() -> Vec<i32>", :Any,
        ) === :Any
        @test_throws RustCall.RustError RustCall._handle_unsupported_return(
            RustCall._StrictErrorMode(), "Vec<i32>", "", "demo() -> Vec<i32>", :Any,
        )
        # Warn mode returns fallback cleanly during probing without warning.
        probed = Base.ScopedValues.with(RustCall._EMISSION_PROBING => true) do
            RustCall._handle_unsupported_return(
                RustCall._StrictWarnMode(), "Vec<i32>", "", "demo_probe_690() -> Vec<i32>", :Any,
            )
        end
        @test probed === :Any
    end
end
