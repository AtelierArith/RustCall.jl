# Tests for generic function support through the rustcall-extract manifest.

using RustCall
using Test

function manifest_signatures(code)
    manifest = RustCall.extract_manifest(code; mode = "inline")
    RustCall.manifest_function_signatures(manifest; only_attributed = false)
end

function signature_named(code, name)
    only(filter(sig -> sig.name == name, manifest_signatures(code)))
end

@testset "Generic manifest metadata" begin
    @testset "Inline and where-clause constraints" begin
        code = """
        pub fn identity<T: Copy + Clone>(x: T) -> T { x }

        pub fn transform<T, U>(x: T) -> U
        where
            T: Into<U>,
            U: From<T> + core::fmt::Debug,
        {
            U::from(x)
        }

        pub fn add_values<T: Copy + core::ops::Add<Output = T>>(a: T, b: T) -> T {
            a + b
        }
        """

        identity = signature_named(code, "identity")
        @test identity.is_generic
        @test identity.type_params == ["T"]
        @test identity.arg_names == ["x"]
        @test identity.arg_types == ["T"]
        @test identity.return_type == "T"
        @test [b.trait_name for b in identity.constraints[:T].bounds] == ["Copy", "Clone"]

        transform = signature_named(code, "transform")
        @test transform.type_params == ["T", "U"]
        @test transform.constraints[:T].bounds[1].trait_name == "Into"
        @test transform.constraints[:T].bounds[1].type_params == ["U"]
        @test [b.trait_name for b in transform.constraints[:U].bounds] == ["From", "Debug"]
        @test transform.constraints[:U].bounds[1].type_params == ["T"]

        add_values = signature_named(code, "add_values")
        @test [b.trait_name for b in add_values.constraints[:T].bounds] == ["Copy", "Add"]
        @test add_values.constraints[:T].bounds[2].type_params == ["Output = T"]
    end

    @testset "Nested generic syntax is preserved (#184)" begin
        code = """
        pub fn nested<T: Into<Vec<Option<T>>>>(
            x: HashMap<String, Vec<Option<Result<T, String>>>>,
        ) -> Result<Vec<Option<T>>, Box<dyn Error>> {
            unimplemented!()
        }
        """
        sig = signature_named(code, "nested")
        @test sig.type_params == ["T"]
        @test sig.arg_types == ["HashMap<String, Vec<Option<Result<T, String>>>>"]
        @test sig.return_type == "Result<Vec<Option<T>>, Box<dyn Error>>"
        @test sig.constraints[:T].bounds[1].type_params == ["Vec<Option<T>>"]
    end

    @testset "Const-expression angle brackets do not affect signatures (#233)" begin
        sig = signature_named(
            "pub fn foo<const N: usize = { 1 + 2 }, T: Trait<{ 1 < 2 }>>(x: T) -> T { x }",
            "foo",
        )
        @test sig.type_params == ["T"]
        @test sig.arg_types == ["T"]
        @test sig.return_type == "T"
        @test sig.constraints[:T].bounds[1].trait_name == "Trait"
        const_arg = only(sig.constraints[:T].bounds[1].type_params)
        @test replace(const_arg, " " => "") == "{1<2}"
    end

    @testset "Lifetimes are not monomorphization parameters" begin
        with_type = signature_named(
            "pub fn process<'a, T: Clone>(data: &'a T, fallback: T) -> &'a T { data }",
            "process",
        )
        @test with_type.type_params == ["T"]
        @test with_type.arg_types == ["&'a T", "T"]
        @test haskey(with_type.constraints, :T)
        @test !haskey(with_type.constraints, Symbol("'a"))

        lifetime_only = signature_named(
            "pub fn borrow<'a>(data: &'a i32) -> &'a i32 { data }",
            "borrow",
        )
        @test !lifetime_only.is_generic
        @test isempty(lifetime_only.type_params)
    end

    @testset "Const generic parameter lists are parsed (#231/#232)" begin
        sig = signature_named(
            "pub fn const_generic<const N: usize = { 1 + 2 }, T>(x: T) -> T { x }",
            "const_generic",
        )
        @test sig.type_params == ["T"]
        @test sig.arg_types == ["T"]
        @test sig.return_type == "T"
    end
end

@testset "Constraint value types" begin
    copy_bound = RustCall.TraitBound("Copy", String[])
    add_bound = RustCall.TraitBound("Add", ["Output = T"])
    @test string(copy_bound) == "Copy"
    @test string(add_bound) == "Add<Output = T>"
    @test string(RustCall.TypeConstraints([copy_bound, add_bound])) == "Copy + Add<Output = T>"
    @test copy_bound == RustCall.TraitBound("Copy", String[])

    # Separate manifest reads allocate distinct vectors for identical bounds.
    entry = Dict("type_params" => [Dict("name" => "T", "bounds" => [
        Dict("trait_name" => "Copy"),
        Dict("trait_name" => "Add", "type_params" => ["Output = T"]),
    ])])
    parsed = RustCall.manifest_constraints(entry)[:T]
    expected = RustCall.TypeConstraints([copy_bound, add_bound])
    for (a, b) in ((parsed, expected), (RustCall.TypeConstraints(), RustCall.TypeConstraints()),
                   (parsed.bounds[1], copy_bound), (parsed.bounds[2], add_bound))
        @test isequal(a, b)
        @test hash(a, UInt(42)) == hash(b, UInt(42))
        @test length(Set([a, b])) == 1
        @test get(Dict(a => :found), b, :absent) === :found
    end
    @test parsed != RustCall.TypeConstraints([add_bound, copy_bound])
    @test add_bound != RustCall.TraitBound("Add", ["Output = U"])
    @test string(RustCall.TypeConstraints()) == ""
end

@testset "Generic function registration and inference (#170)" begin
    lock(RustCall.REGISTRY_LOCK) do
        empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
        empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
        empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
    end

    code = "pub fn transform<T, U>(x: T, y: T, z: U) -> U { z }"
    sig = signature_named(code, "transform")
    info = RustCall.register_generic_function(
        sig.name,
        sig.source,
        Symbol.(sig.type_params),
        sig.constraints,
        "";
        arg_types = sig.arg_types,
        return_type = sig.return_type,
    )

    @test info.name == "transform"
    @test info.code == sig.source
    @test info.arg_types == ["T", "T", "U"]
    @test info.return_type == "U"
    @test RustCall.is_generic_function("transform")
    @test !RustCall.is_generic_function("not_registered")

    inferred = RustCall.infer_type_parameters("transform", Type[Int32, Int32, Float64])
    @test inferred == Dict(:T => Int32, :U => Float64)
    @test_throws ErrorException RustCall.infer_type_parameters(
        "transform", Type[Int32, Float64, Float64]
    )
    @test_throws ErrorException RustCall.infer_type_parameters("transform", Type[Int32])

    container_code = "pub fn first<T>(xs: Vec<T>) -> T { todo!() }"
    container_sig = signature_named(container_code, "first")
    RustCall.register_generic_function(
        container_sig.name,
        container_sig.source,
        Symbol.(container_sig.type_params),
        container_sig.constraints,
        "";
        arg_types = container_sig.arg_types,
        return_type = container_sig.return_type,
    )
    @test_throws ErrorException RustCall.infer_type_parameters("first", Type[Vector{Int32}])

    lock(RustCall.REGISTRY_LOCK) do
        empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
        empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
        empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
    end
end

@testset "AST specialization" begin
    @testset "Primitive and multiple bindings" begin
        specialized = RustCall.specialize_generic(
            "pub fn pair<T, U>(a: T, b: U) -> T { let _ = b; a }",
            "pair",
            ["T" => "i32", "U" => "f64"],
            "pair_i32_f64",
        )
        @test specialized.name == "pair_i32_f64"
        @test specialized.arg_types == ["i32", "f64"]
        @test specialized.return_type == "i32"
        @test specialized.symbol == "rustcall_pair_i32_f64"
        @test occursin("pub extern \"C\" fn rustcall_pair_i32_f64", specialized.source)
        # the generic original is kept so that other callers in the block still compile
        @test occursin("fn pair<T", specialized.source)
    end

    @testset "Deeply nested types (#108/#184)" begin
        specialized = RustCall.specialize_generic(
            "pub fn deep<T>(x: Vec<Option<Result<T, String>>>) -> T { todo!() }",
            "deep",
            ["T" => "i32"],
            "deep_i32",
        )
        @test specialized.arg_types == ["Vec<Option<Result<i32, String>>>"]
        @test specialized.return_type == "i32"
        @test occursin("Vec<Option<Result<i32, String>>>", specialized.source)

        specialized_map = RustCall.specialize_generic(
            "pub fn lookup<K, V>(m: HashMap<K, Vec<V>>, key: K) -> V { todo!() }",
            "lookup",
            ["K" => "i32", "V" => "f64"],
            "lookup_i32_f64",
        )
        @test specialized_map.arg_types == ["HashMap<i32, Vec<f64>>", "i32"]
        @test specialized_map.return_type == "f64"
    end
end

@testset "Julia to Rust generic type spelling" begin
    @test RustCall.julia_type_to_rust_string(Int32) == "i32"
    @test RustCall.julia_type_to_rust_string(Float64) == "f64"
    @test RustCall.julia_type_to_rust_string(Ptr{Int32}) == "Ptr<i32>"
    @test_throws ErrorException RustCall.julia_type_to_rust_string(Union{Int32, Float64})
end

@testset "One Julia -> Rust spelling table (#646)" begin
    @test !isdefined(RustCall, :_JULIA_TO_RUST_TYPE)
    # What both functions returned before the two tables were merged, pinned
    # row by row (`nothing` = an error). The only change is that a generic can
    # now be spelled at `Int128` / `UInt128`, which the FFI contract maps.
    rows = Any[
        # type                  juliatype_to_rust   julia_type_to_rust_string
        (Int8,                  "i8",               "i8"),
        (Int16,                 "i16",              "i16"),
        (Int32,                 "i32",              "i32"),
        (Int64,                 "i64",              "i64"),
        (Int128,                "i128",             "i128"),
        (UInt8,                 "u8",               "u8"),
        (UInt16,                "u16",              "u16"),
        (UInt32,                "u32",              "u32"),
        (UInt64,                "u64",              "u64"),
        (UInt128,               "u128",             "u128"),
        (Float32,               "f32",              "f32"),
        (Float64,               "f64",              "f64"),
        (Bool,                  "bool",             "bool"),
        (Cvoid,                 "()",               nothing),
        (Char,                  nothing,            nothing),
        (String,                "*const u8",        "*const u8"),
        (Cstring,               "*const u8",        "*const u8"),
        (RustCall.RustString,   "String",           nothing),
        (RustCall.RustStr,      "&str",             nothing),
        (Int,                   Sys.WORD_SIZE == 64 ? "i64" : "i32", Sys.WORD_SIZE == 64 ? "i64" : "i32"),
        (UInt,                  Sys.WORD_SIZE == 64 ? "u64" : "u32", Sys.WORD_SIZE == 64 ? "u64" : "u32"),
        (Ptr{Cvoid},            "*mut c_void",      nothing),
        (Ptr{UInt8},            "*mut u8",          "Ptr<u8>"),
        (Ptr{Int32},            "*mut i32",         "Ptr<i32>"),
        (Ptr{Ptr{Int32}},       "*mut *mut i32",    "Ptr<Ptr<i32>>"),
        (Ptr{Int128},           "*mut i128",        "Ptr<i128>"),
        (Ptr{String},           "*mut *const u8",   "Ptr<*const u8>"),
        (Ptr{Cstring},          "*mut *const u8",   "Ptr<*const u8>"),
        (Complex{Float64},      nothing,            "Complex<f64>"),
        (Complex{Int128},       nothing,            "Complex<i128>"),
        (Ref{Int32},            nothing,            "Ref<i32>"),
        (Vector{Int32},         nothing,            nothing),
        (Float16,               nothing,            nothing),
        (Symbol,                nothing,            nothing),
        (Any,                   nothing,            nothing),
    ]
    for (T, ffi, generic) in rows
        for (f, want) in ((RustCall.juliatype_to_rust, ffi),
                          (RustCall.julia_type_to_rust_string, generic))
            if want === nothing
                @test_throws ErrorException f(T)
            else
                @test f(T) == want
            end
        end
    end
    # `Cstring` is a primitive type of its own, not a `Ptr`: its row is in the
    # table, and the `Type{<:Ptr}` method never sees it.
    @test !(Cstring <: Ptr)
    @test RustCall.JULIA_TO_RUST_TYPE_MAP[Cstring] == "*const u8"
    # The error lists what a generic can be spelled at, from the same table.
    msg = try
        RustCall.julia_type_to_rust_string(Float16); ""
    catch err
        sprint(showerror, err)
    end
    @test occursin("Int128", msg) && occursin("UInt128", msg) && !occursin("Nothing", msg)
end

@testset "A generic instantiates at Int128 (#646)" begin
    if !RustCall.check_rustc_available()
        @test_skip "rustc is required for monomorphization"
    else
        rust"""
        #[julia]
        pub fn ident_646<T: Copy>(x: T) -> T { x }
        #[julia]
        pub fn copy_646<T: Copy>(source: *const T, destination: *mut T) {
            // The caller provides separate, live buffers of one T each.
            unsafe { destination.write_unaligned(source.read_unaligned()); }
        }
        """
        @test RustCall.is_generic_function("ident_646")
        big = (Int128(1) << 100) + 3
        ubig = (UInt128(1) << 120) + 7
        @test RustCall.julia_type_to_rust_string(Int128) == "i128"
        @test RustCall.julia_type_to_rust_string(UInt128) == "u128"
        # Monomorphize with T itself as the wide integer. Only pointers
        # cross the ABI, as required by the MSVC target.
        for value in (big, ubig)
            T = typeof(value)
            mono = RustCall.monomorphize_function("copy_646", Dict(:T => T))
            @test mono.arg_types == [Ptr{T}, Ptr{T}]
            source, destination = [value], zeros(T, 1)
            GC.@preserve source destination begin
                RustCall._call_monomorphized(mono, pointer(source), pointer(destination))
            end
            @test only(destination) === value
        end
        if !Sys.iswindows()
            @test RustCall.call_generic_function("ident_646", big) === big
            @test RustCall.call_generic_function("ident_646", ubig) === ubig
            @test (@rust ident_646(big)::Int128) === big
        end
    end
end

@testset "Generic monomorphization" begin
    if !RustCall.check_rustc_available()
        @test_skip "rustc is required for monomorphization"
    else
        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
            empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
            empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
        end

        code = "pub fn test_identity<T>(x: T) -> T { x }"
        sig = signature_named(code, "test_identity")
        RustCall.register_generic_function(
            sig.name,
            sig.source,
            Symbol.(sig.type_params),
            sig.constraints,
            "";
            arg_types = sig.arg_types,
            return_type = sig.return_type,
        )

        mono = RustCall.monomorphize_function("test_identity", Dict(:T => Int32))
        # The symbol reads as the instantiation plus a short artifact id, so a
        # permuted instantiation with the same type set cannot claim it (#247).
        @test startswith(mono.name, "rustcall_test_identity_i32_")
        @test length(mono.name) == length("rustcall_test_identity_i32_") + 8
        @test mono.return_type == Int32
        @test mono.arg_types == [Int32]
        @test mono.func_ptr != C_NULL

        cached = RustCall.monomorphize_function("test_identity", Dict(:T => Int32))
        @test cached.name == mono.name
        @test cached.func_ptr == mono.func_ptr
        @test RustCall.call_generic_function("test_identity", Int32(42)) == Int32(42)

        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
            empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
            empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
        end
    end
end

@testset "#247: permuted type parameters are different instantiations" begin
    # `pair<T, U>` returns a value that depends on *which* parameter got which
    # type, so `pair(Int32, Int64)` and `pair(Int64, Int32)` must be two
    # different compiled functions. The old key sorted the type *values*, so
    # both hashed to `("pair", (Int32, Int64))` and the second call silently ran
    # the first one's machine code.
    code = "pub fn rc247_pair<T: Copy, U: Copy>(a: T, b: U) -> i64 { let _ = (a, b); (std::mem::size_of::<T>() * 10 + std::mem::size_of::<U>()) as i64 }"

    # The pure-key half runs without a toolchain.
    info = RustCall.GenericFunctionInfo(
        "rc247_pair", code, [:T, :U], Dict{Symbol, RustCall.TypeConstraints}(),
        "", ["T", "U"], "i64", "rc247_pair", nothing, "")
    compiler = RustCall.get_default_compiler()
    a = Dict{Symbol, Type}(:T => Int32, :U => Int64)
    b = Dict{Symbol, Type}(:T => Int64, :U => Int32)
    @test RustCall.artifact_key(RustCall._monomorphization_id(info, "rc247_pair", a, compiler)) !=
          RustCall.artifact_key(RustCall._monomorphization_id(info, "rc247_pair", b, compiler))

    if RustCall.check_rustc_available()
        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
            empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
            empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
        end
        sig = signature_named(code, "rc247_pair")
        RustCall.register_generic_function(
            sig.name, sig.source, Symbol.(sig.type_params), sig.constraints, "";
            arg_types = sig.arg_types, return_type = sig.return_type)

        mono_a = RustCall.monomorphize_function("rc247_pair", a)
        mono_b = RustCall.monomorphize_function("rc247_pair", b)

        @test mono_a.func_ptr != mono_b.func_ptr
        @test mono_a.lib_name != mono_b.lib_name
        @test mono_a.name != mono_b.name
        @test startswith(mono_a.lib_name, "rust_generic_")
        @test startswith(mono_b.lib_name, "rust_generic_")
        @test mono_a.arg_types == [Int32, Int64]
        @test mono_b.arg_types == [Int64, Int32]

        # Both entries coexist, and a lookup returns the right one.
        @test length(RustCall.MONOMORPHIZED_FUNCTIONS) == 2
        @test RustCall.get_monomorphized_function("rc247_pair", a).func_ptr == mono_a.func_ptr
        @test RustCall.get_monomorphized_function("rc247_pair", b).func_ptr == mono_b.func_ptr

        # And they compute different things.
        # size_of::<T>() * 10 + size_of::<U>(): 4*10+8 = 48 vs 8*10+4 = 84.
        @test RustCall.call_generic_function("rc247_pair", Int32(1), Int64(2)) == 48
        @test RustCall.call_generic_function("rc247_pair", Int64(1), Int32(2)) == 84

        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
            empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
            empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
        end
    end
end

@testset "Manual registration compatibility (PR #266 review)" begin
    if RustCall.check_rustc_available()
        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
        end
        # Three-argument registration: signature is recovered from the source
        code = "pub fn compat_identity<T: Copy>(x: T) -> T { x }"
        info = RustCall.register_generic_function("compat_identity", code, [:T])
        @test info.arg_types == ["T"]
        @test info.return_type == "T"
        @test info.constraints[:T].bounds[1].trait_name == "Copy"
        @test RustCall.infer_type_parameters("compat_identity", Type[Int32]) == Dict(:T => Int32)
        @test RustCall.call_generic_function("compat_identity", Int32(42)) == 42

        # Legacy string constraints are parsed on the Rust side
        info2 = RustCall.register_generic_function("compat_legacy", code, [:T],
                                                   Dict(:T => "Copy + std::ops::Add<Output = T>"))
        names = [b.trait_name for b in info2.constraints[:T].bounds]
        @test names == ["Copy", "Add"]
        @test info2.constraints[:T].bounds[2].type_params == ["Output = T"]
        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
        end
    end
end

@testset "Generic functions with fixed String / &str parameters (#242 review)" begin
    tag_code = "pub fn tag<T: std::fmt::Display>(x: T, label: String) -> String { format!(\"{label}{x}\") }"
    # The specialization gets the (ptr, len) wrapper of a non-generic
    # #[julia] function and the manifest reports the string ABI.
    specialized = RustCall.specialize_generic(tag_code, "tag", ["T" => "i32"], "tag_i32")
    @test specialized.arg_types == ["i32", "String"]
    @test specialized.arg_abis == ["", "string"]
    @test specialized.has_owned_string_helper
    @test !specialized.has_borrowed_string_helper
    @test occursin("tag_i32_free_rust_string", specialized.source)
    # The instantiation keeps its own plain signature next to the wrapper (#279).
    @test occursin("pub fn tag_i32(x: i32, label: String) -> String", specialized.source)
    @test occursin("pub extern \"C\" fn rustcall_tag_i32", specialized.source)
    borrowed = RustCall.specialize_generic("pub fn kind_of<T>(_x: T) -> &'static str { \"generic\" }",
                                           "kind_of", ["T" => "i64"], "kind_of_i64")
    @test borrowed.has_borrowed_string_helper && !borrowed.has_owned_string_helper
    plain = RustCall.specialize_generic("pub fn id<T>(x: T) -> T { x }", "id", ["T" => "i32"], "id_i32")
    @test plain.arg_abis == [""] && !plain.has_owned_string_helper

    if !RustCall.check_rustc_available()
        @test_skip "rustc is required for monomorphization"
    else
        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
            empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
            empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
        end

        RustCall.register_generic_function("tag", tag_code, [:T])
        mono = RustCall.monomorphize_function("tag", Dict(:T => Int32))
        @test mono.return_type == String
        @test mono.arg_abis == ["", "string"]
        @test mono.string_return === :owned
        @test mono.free_ptr != C_NULL
        @test RustCall.call_generic_function("tag", Int32(4), "n=") == "n=4"
        @test RustCall.call_generic_function("tag", 2.5, SubString("v=x", 1, 2)) == "v=2.5"
        @test RustCall.call_generic_function("tag", Int32(1), "日本") == "日本1"
        for _ in 1:200
            @test RustCall.call_generic_function("tag", Int32(0), "k") == "k0"
        end

        RustCall.register_generic_function(
            "count_with", "pub fn count_with<T: Copy>(_x: T, s: &str) -> usize { s.chars().count() }", [:T])
        mono_c = RustCall.monomorphize_function("count_with", Dict(:T => Int32))
        @test mono_c.string_return === :none
        @test mono_c.arg_abis == ["", "str"]
        @test RustCall.call_generic_function("count_with", Int32(0), "日本語") == 3

        RustCall.register_generic_function(
            "kind_of", "pub fn kind_of<T>(_x: T) -> &'static str { \"generic\" }", [:T])
        @test RustCall.monomorphize_function("kind_of", Dict(:T => Int64)).string_return === :borrowed
        @test RustCall.call_generic_function("kind_of", Int64(1)) == "generic"

        # Registered from a rust\"\"\" block and called through @rust
        rust"""
        #[julia]
        pub fn wrap_in<T: std::fmt::Display>(x: T, open: &str, close: String) -> String {
            format!("{open}{x}{close}")
        }
        """
        @test RustCall.is_generic_function("wrap_in")
        @test RustCall.call_generic_function("wrap_in", Int32(7), "[", "]") == "[7]"

        lock(RustCall.REGISTRY_LOCK) do
            empty!(RustCall.GENERIC_FUNCTION_REGISTRY)
            empty!(RustCall.MONOMORPHIZED_FUNCTIONS)
            empty!(RustCall.MONOMORPHIZATION_OWNERS)   # rows and owners go together (#397)
        end
    end
end

@testset "Generic structs with fixed String / &str parameters (#242 review)" begin
    # The generic wrapper of an elided `&str` return names its lifetime so the
    # wrapper compiles before and after specialization.
    infos = RustCall.manifest_struct_infos(RustCall.expand_inline("""
    #[julia]
    pub struct Tagged<T> { tag: String, v: T }
    impl<T: Copy + std::fmt::Display> Tagged<T> {
        pub fn new(tag: String, v: T) -> Self { Self { tag, v } }
        pub fn label(&self, suffix: &str) -> String { format!("{}{}{}", self.tag, self.v, suffix) }
        pub fn tag_ref(&self) -> &str { &self.tag }
    }
    """).manifest)
    wrappers = Dict(name => src for (name, src, _) in only(infos).generic_wrappers)
    @test occursin("pub fn Tagged_tag_ref<'rustcall, T: Copy + std::fmt::Display + 'rustcall>", wrappers["Tagged_tag_ref"])
    @test occursin("-> &'rustcall str", wrappers["Tagged_tag_ref"])
    @test occursin("-> String", wrappers["Tagged_label"])

    if RustCall.check_rustc_available()
        rust"""
        #[julia]
        pub struct Tagged<T> { tag: String, v: T }

        impl<T: Copy + std::fmt::Display> Tagged<T> {
            pub fn new(tag: String, v: T) -> Self { Self { tag, v } }
            pub fn label(&self, suffix: &str) -> String { format!("{}{}{}", self.tag, self.v, suffix) }
            pub fn tag_ref(&self) -> &str { &self.tag }
            pub fn tag_len(&self, extra: &str) -> usize { self.tag.len() + extra.len() }
        }
        """
        a = Tagged{Int32}("n=", Int32(4))
        b = Tagged{Float64}("x", 2.5)
        @test label(a, "!") == "n=4!"
        @test label(b, "?") == "x2.5?"
        @test label(a, SubString("z;", 2)) == "n=4;"
        @test tag_ref(a) == "n="
        @test tag_ref(b) == "x"
        @test tag_len(a, "日本") == 8
        @test tag_len(b, "") == 1
        # Monomorphized wrappers carry the string ABI
        info_label = RustCall.get_monomorphized_function("Tagged_label", Dict(:T => Int32))
        @test info_label !== nothing && info_label.string_return === :owned
        @test info_label.arg_abis == ["", "str"]
        info_ref = RustCall.get_monomorphized_function("Tagged_tag_ref", Dict(:T => Float64))
        @test info_ref !== nothing && info_ref.string_return === :borrowed
        info_new = RustCall.get_monomorphized_function("Tagged_new", Dict(:T => Int32))
        @test info_new !== nothing && info_new.arg_abis == ["string", ""]
        # Temporaries and GC pressure: `self` is preserved during the call
        for i in 1:200
            @test tag_ref(Tagged{Int32}("t$i", Int32(i))) == "t$i"
            @test label(Tagged{Float64}("f", 1.5), "$i") == "f1.5$i"
            i % 25 == 0 && GC.gc()
        end
    end
end
