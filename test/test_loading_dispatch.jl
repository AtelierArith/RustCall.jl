using Test
using RustCall

@testset "LoadPolicy strategy/registration and StateFilterWatch multiple dispatch (#692)" begin
    @testset "LoadPolicy panic strategy, registry, and registration mode hierarchies" begin
        for (sym, T) in (
            (:abort, RustCall._AbortPanic),
            (:unwind, RustCall._UnwindPanic),
            (:cargo_default, RustCall._CargoDefaultPanic),
            (:crate_profile, RustCall._CrateProfilePanic),
        )
            s = RustCall._panic_strategy(sym)
            @test s isa T
            @test s isa RustCall.AbstractPanicStrategy
            @test RustCall._panic_strategy_symbol(s) === sym
        end
        @test_throws ArgumentError RustCall._panic_strategy(:unknown)

        for (sym, T) in (
            (:rust_libraries, RustCall._RustLibrariesRegistry),
            (:module_local, RustCall._ModuleLocalRegistry),
            (:helper_slot, RustCall._HelperSlotRegistry),
            (:none, RustCall._NoRegistry),
        )
            r = RustCall._artifact_registry(sym)
            @test r isa T
            @test r isa RustCall.AbstractArtifactRegistry
        end
        @test_throws ArgumentError RustCall._artifact_registry(:unknown)

        @test RustCall._registers_in_rust_libraries(RustCall._RustLibrariesRegistry())
        @test !RustCall._registers_in_rust_libraries(RustCall._ModuleLocalRegistry())
        @test !RustCall._registers_in_rust_libraries(RustCall._HelperSlotRegistry())
        @test !RustCall._registers_in_rust_libraries(RustCall._NoRegistry())

        @test RustCall._validate_registry_key_kind(RustCall._RustLibrariesRegistry(), :content_hash) === nothing
        @test RustCall._validate_registry_key_kind(RustCall._NoRegistry(), :none) === nothing
        @test_throws ArgumentError RustCall._validate_registry_key_kind(RustCall._NoRegistry(), :content_hash)

        @test RustCall._registration_mode(:replace) isa RustCall._ReplaceMode
        @test RustCall._registration_mode(:insert_only) isa RustCall._InsertOnlyMode
        @test RustCall._ReplaceMode <: RustCall.AbstractRegistrationMode
        @test RustCall._InsertOnlyMode <: RustCall.AbstractRegistrationMode
        @test_throws ArgumentError RustCall._registration_mode(:append)
    end

    @testset "Panic strategy accessor dispatch" begin
        @test RustCall._rustc_panic_flags(RustCall._AbortPanic()) == ["-C", "panic=abort"]
        @test RustCall._rustc_panic_flags(RustCall._UnwindPanic()) == ["-C", "panic=unwind"]
        @test ismissing(RustCall._rustc_panic_flags(RustCall._CargoDefaultPanic()))
        @test ismissing(RustCall._rustc_panic_flags(RustCall._CrateProfilePanic()))

        @test RustCall._cargo_profile_panic_line(RustCall._AbortPanic()) == "panic = \"abort\""
        @test RustCall._cargo_profile_panic_line(RustCall._UnwindPanic()) == "panic = \"unwind\""
        @test RustCall._cargo_profile_panic_line(RustCall._CargoDefaultPanic()) === nothing
        @test ismissing(RustCall._cargo_profile_panic_line(RustCall._CrateProfilePanic()))

        @test RustCall._requires_catch_unwind(RustCall._UnwindPanic()) === true
        @test RustCall._requires_catch_unwind(RustCall._AbortPanic()) === false
        @test ismissing(RustCall._requires_catch_unwind(RustCall._CrateProfilePanic()))

        @test RustCall._must_assume_unwind(RustCall._AbortPanic()) === false
        @test RustCall._must_assume_unwind(RustCall._UnwindPanic()) === true
        @test RustCall._must_assume_unwind(RustCall._CrateProfilePanic()) === true

        p_default = RustCall.LoadPolicy("test-cargo-default";
                                        panic_strategy = :cargo_default,
                                        boundary_catches_panics = false)
        @test RustCall.effective_panic_strategy(p_default; env = Dict("CARGO_PROFILE_RELEASE_PANIC" => "abort")) === :abort
        @test RustCall.effective_panic_strategy(p_default; env = Dict{String, String}()) === :unwind
        @test RustCall.requires_catch_unwind_boundary(p_default; env = Dict("CARGO_PROFILE_RELEASE_PANIC" => "abort")) === false
        @test RustCall.requires_catch_unwind_boundary(p_default; env = Dict{String, String}()) === true
        @test RustCall.must_assume_unwind(p_default; env = Dict("CARGO_PROFILE_RELEASE_PANIC" => "abort")) === false
        @test RustCall.must_assume_unwind(p_default; env = Dict{String, String}()) === true

        p_crate = RustCall.LoadPolicy("test-crate-profile";
                                      panic_strategy = :crate_profile,
                                      boundary_catches_panics = false)
        @test ismissing(RustCall.requires_catch_unwind_boundary(p_crate))
        @test RustCall.must_assume_unwind(p_crate) === true
    end

    @testset "AbstractStateFilterWatch dispatch" begin
        v = [10, 20, 30]
        d = Dict(:a => 1, :b => 2)
        s = Set([:x, :y])

        vw = RustCall._make_state_filter_watch(v)
        dw = RustCall._make_state_filter_watch(d)
        sw = RustCall._make_state_filter_watch(s)

        @test vw isa RustCall._VectorFilterWatch
        @test dw isa RustCall._DictFilterWatch
        @test sw isa RustCall._SetFilterWatch
        @test vw isa RustCall.AbstractStateFilterWatch
        @test dw isa RustCall.AbstractStateFilterWatch
        @test sw isa RustCall.AbstractStateFilterWatch
        @test vw.positions == [1, 2, 3]
        @test_throws ArgumentError RustCall._make_state_filter_watch(Ref(1))

        # Vector observation and reset
        RustCall._observe_state_mutation!(vw, v, :push!, (40,))
        @test vw.positions == [1, 2, 3, 0]
        RustCall._observe_state_mutation!(vw, v, :prepend!, ([0],))
        @test vw.positions == [0, 1, 2, 3, 0]
        RustCall._observe_state_mutation!(vw, v, :deleteat!, (1,))
        @test vw.positions == [1, 2, 3, 0]
        RustCall._observe_state_mutation!(vw, v, :setindex!, (99, 2))
        @test vw.positions == [1, 0, 3, 0]
        RustCall._reset_state_watch!(vw, v)
        @test vw.positions == [0, 0, 0]
        RustCall._observe_state_mutation!(vw, v, :empty!, ())
        @test isempty(vw.positions)

        # Dict observation and reset
        RustCall._observe_state_mutation!(dw, d, :setindex!, (9, :a))
        @test :a in dw.changed
        RustCall._observe_state_mutation!(dw, d, :get!, (:c, 3))
        @test :c in dw.changed
        RustCall._observe_state_mutation!(dw, d, :delete!, (:b,))
        @test :b in dw.changed
        dw2 = RustCall._make_state_filter_watch(d)
        RustCall._reset_state_watch!(dw2, d)
        @test :a in dw2.changed && :b in dw2.changed

        # Set observation and reset
        RustCall._observe_state_mutation!(sw, s, :push!, (:z,))
        @test :z in sw.changed
        RustCall._observe_state_mutation!(sw, s, :push!, (:x,))
        @test !(:x in sw.changed)
        RustCall._observe_state_mutation!(sw, s, :delete!, (:y,))
        @test :y in sw.changed
        sw2 = RustCall._make_state_filter_watch(s)
        RustCall._reset_state_watch!(sw2, s)
        @test :x in sw2.changed && :y in sw2.changed
    end
end
