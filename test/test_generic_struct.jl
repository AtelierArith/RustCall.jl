# Originally derived from the deleted `examples/generic_struct_test.jl` (removed in #9); the tests below are the reference.
using RustCall
using Test

struct NonCopyStatePayload{T} end

@testset "same-name generic rebuild retains each object's image (#291)" begin
    rust"""
    use std::sync::atomic::{AtomicI32, Ordering};
    static SAME_NAME_COUNTER: AtomicI32 = AtomicI32::new(0);
    #[julia]
    pub struct SameNameGenerationProbe<T> { value: T }
    impl<T> SameNameGenerationProbe<T> {
        pub fn new(value: T) -> Self { Self { value } }
        pub fn same_name_tick(&self) -> i32 { SAME_NAME_COUNTER.fetch_add(1, Ordering::SeqCst) + 1 }
        pub fn same_name_count(&self) -> i32 { SAME_NAME_COUNTER.load(Ordering::SeqCst) }
    }
    """
    old = SameNameGenerationProbe{Int32}(Int32(7))
    current = nothing
    try
        @test Base.invokelatest(same_name_tick, old) == 1
        RustCall.unload_library(old.lib_name)
        current = SameNameGenerationProbe{Int32}(Int32(8))
        @test current.lib_name == old.lib_name
        @test getfield(current, :alive) !== getfield(old, :alive)
        @test Base.invokelatest(same_name_count, current) == 0
        @test Base.invokelatest(same_name_count, old) == 1
        @test Base.invokelatest(same_name_tick, current) == 1
        @test Base.invokelatest(same_name_tick, old) == 2
        for (object, value) in ((old, 7), (current, 8))
            @test object.value == value
            object.value = Int32(value + 10)
            @test object.value == value + 10
            for member in ("SameNameGenerationProbe_free", "SameNameGenerationProbe_get_value",
                           "SameNameGenerationProbe_set_value", "SameNameGenerationProbe_same_name_count")
                snapshot = RustCall._generic_artifact_member(object.lib_name, member, getfield(object, :alive))
                @test RustCall.alive_ref_for_handle(snapshot.handle, object.lib_name) === getfield(object, :alive)
            end
        end
        old_key = (old.lib_name, getfield(old, :alive))
        current_key = (current.lib_name, getfield(current, :alive))
        @test haskey(RustCall.GENERIC_STRUCT_ARTIFACTS, old_key)
        @test haskey(RustCall.GENERIC_STRUCT_ARTIFACTS, current_key)
        finalize(old)
        RustCall.close_retired_handles!(RustCall.retired_handles(old.lib_name))
        @test !haskey(RustCall.GENERIC_STRUCT_ARTIFACTS, old_key)
        @test haskey(RustCall.GENERIC_STRUCT_ARTIFACTS, current_key)
        @test Base.invokelatest(same_name_count, current) == 1
        finalize(current)
        RustCall.unload_library(current.lib_name; close = true)
        @test !haskey(RustCall.GENERIC_STRUCT_ARTIFACTS, current_key)
    finally
        finalize(old)
        current === nothing || finalize(current)
        RustCall.close_retired_handles!(RustCall.retired_handles(old.lib_name))
        RustCall.unload_library(old.lib_name; close = true)
    end
end

@testset "closed generic images reject methods and field wrappers before FFI (#291)" begin
    rust"""
    #[julia]
    pub struct ClosedGenericImage<T> { value: T }
    impl<T> ClosedGenericImage<T> {
        pub fn new(value: T) -> Self { Self { value } }
        pub fn closed_value(&self) -> T where T: Copy { self.value }
    }
    """
    object = ClosedGenericImage{Int32}(Int32(7))
    @test Base.invokelatest(closed_value, object) == 7
    @test object.value == 7
    object.value = Int32(8)
    @test Base.invokelatest(closed_value, object) == 8
    # Explicit close intentionally makes the allocation inert. The pointer
    # remains non-null: checking only finalization is not sufficient.
    RustCall.unload_library(object.lib_name; close = true)
    @test getfield(object, :ptr) != C_NULL
    @test !getfield(object, :alive)[]
    @test_throws RustCall.RustError Base.invokelatest(closed_value, object)
    @test_throws RustCall.RustError object.value
    @test_throws RustCall.RustError (object.value = Int32(9))
    before = RustCall.finalizer_failure_count()
    finalize(object)
    @test getfield(object, :ptr) == C_NULL
    @test RustCall.finalizer_failure_count() == before
end

@testset "generic group registration replaces the whole member set atomically (#251, #291)" begin
    source(member) = """
        #[julia] pub struct AtomicGenericGroup<T> { value: T }
        impl<T> AtomicGenericGroup<T> {
            pub fn new(value: T) -> Self { Self { value } }
            pub fn $(member)(&self) -> i32 { 1 }
        }
        """
    versions = [RustCall.expand_inline(source(member)) for member in ("old_member", "new_member")]
    infos = [only(RustCall.manifest_struct_infos(version.manifest)) for version in versions]
    group = Symbol("generic_struct:AtomicGenericGroup")
    expected = [Set(first(wrapper) for wrapper in info.generic_wrappers) for info in infos]
    snapshot() = lock(RustCall.REGISTRY_LOCK) do
        [info for info in values(RustCall.GENERIC_FUNCTION_REGISTRY) if info.group === group]
    end
    publish(index) = RustCall.register_generic_struct_wrappers(infos[index], versions[index].source)
    publish(1)
    @test Set(info.name for info in snapshot()) == expected[1]
    publish(2)
    @test Set(info.name for info in snapshot()) == expected[2]
    @test all(info -> info.code == versions[2].source, snapshot())
    if Threads.nthreads() < 2
        @test_skip "concurrent group publication needs Threads.nthreads() >= 2 " *
                   "(the CI matrix has a multithreaded Julia entry)"
    else
        stop = Threads.Atomic{Bool}(false)
        ready = Channel{Nothing}(3)
        readers = [Threads.@spawn(begin
            valid = true
            count = 0
            put!(ready, nothing)
            while !stop[]
                observed = snapshot()
                valid &= any(eachindex(versions)) do index
                    Set(info.name for info in observed) == expected[index] &&
                    all(info -> info.code == versions[index].source, observed)
                end
                count += 1
                yield()
            end
            (valid, count)
        end) for _ in 1:3]
        try
            foreach(_ -> take!(ready), 1:3)
            for iteration in 1:20
                publish(mod1(iteration, 2))
            end
        finally
            stop[] = true
            for reader in readers
                valid, count = fetch(reader)
                @test valid
                @test count > 0
            end
        end
    end
end

@testset "method-local type parameters do not block a generic constructor" begin
    rust"""
    #[julia]
    pub struct MethodLocalParam<T> { value: T }
    impl<T> MethodLocalParam<T> {
        pub fn new(value: T) -> Self { Self { value } }
        // Not `pub`: a `pub` method with a parameter of its own is refused at
        // the method (#477), since instantiating the struct binds only `T`.
        // The impl still carries it into every instantiation's context.
        fn map<U>(&self, value: U) -> U { value }
        pub fn local_value(&self) -> T where T: Copy { self.value }
    }
    """
    object = MethodLocalParam{Int32}(Int32(17))
    try
        @test Base.invokelatest(local_value, object) == 17
        params = Dict{Symbol, Type}(:T => Int32)
        ctor = RustCall.get_monomorphized_function("MethodLocalParam_new", params)
        free = RustCall.get_monomorphized_function("MethodLocalParam_free", params)
        @test ctor.handle == free.handle
        @test getfield(object, :free_ptr) == free.func_ptr
        @test !haskey(RustCall.GENERIC_STRUCT_ARTIFACTS[(object.lib_name, getfield(object, :alive))], "MethodLocalParam_map")
    finally
        finalize(object)
    end
end

@testset "generic objects retain their method generation across registration reload (#291)" begin
    rust"""
    #[julia]
    pub struct GenerationStableBox<T> { value: T }
    impl<T> GenerationStableBox<T> {
        pub fn new(value: T) -> Self { Self { value } }
        pub fn stable_stamp(&self) -> i32 { 111 }
        pub fn stable_label(&self) -> String { "generation 111".to_string() }
        pub fn stable_boom(&self) -> i32 { panic!("generation 111") }
    }
    """
    old = GenerationStableBox{Int32}(Int32(7))
    @test Base.invokelatest(stable_stamp, old) == 111
    members = filter(info -> info.group === Symbol("generic_struct:GenerationStableBox"),
                     collect(values(RustCall.GENERIC_FUNCTION_REGISTRY)))
    @test !isempty(members)
    # The block's library owns the members, and the defining module resolves
    # them through that library's rows (#522); a re-registration is simulated
    # by replacing both, as `_publish_generic_struct_group!` does.
    @test all(info -> !isempty(info.owner), members)
    republish(infos) = lock(RustCall.REGISTRY_LOCK) do
        for info in infos
            RustCall.GENERIC_FUNCTION_REGISTRY[info.name] = info
            RustCall.GENERIC_FUNCTIONS_BY_LIB[(info.owner, info.name)] = info
        end
    end
    stop = Threads.Atomic{Bool}(false)
    readers = Task[]
    objects = Any[old]
    before = RustCall.finalizer_failure_count()
    if Threads.nthreads() < 2
        # The reload below still runs single-threaded; only the concurrent
        # readers that enter the old image while it is replaced need threads.
        @test_skip "concurrent readers across a generic reload need " *
                   "Threads.nthreads() >= 2 (the CI matrix has a multithreaded Julia entry)"
    end
    try
        if Threads.nthreads() >= 2
            for _ in 1:3
                push!(readers, Threads.@spawn begin
                    valid = true
                    calls = 0
                    while !stop[]
                        valid &= Base.invokelatest(stable_stamp, old) == 111
                        calls += 1
                        yield()
                    end
                    (valid, calls)
                end)
            end
        end
        for version in (222, 333)
            replacements = [RustCall.GenericFunctionInfo(
                info.name, replace(info.code, "111" => string(version)), info.type_params,
                info.constraints, info.context, info.arg_types, info.return_type,
                info.path, info.compiler, info.blocked, info.group, info.cargo,
                info.owner) for info in members]
            republish(replacements)
            current = GenerationStableBox{Int32}(Int32(version))
            push!(objects, current)
            @test Base.invokelatest(stable_stamp, current) == version
            @test current.lib_name != old.lib_name
            @test Base.invokelatest(stable_stamp, old) == 111
            @test Base.invokelatest(stable_label, old) == "generation 111"
            error = try
                Base.invokelatest(stable_boom, old)
                nothing
            catch caught
                caught
            end
            @test error isa RustCall.RustPanicError
            @test occursin("generation 111", sprint(showerror, error))
            original_free = RustCall._generic_artifact_member(old.lib_name, "GenerationStableBox_free", getfield(old, :alive))
            @test original_free.func_ptr == getfield(old, :free_ptr)
            if version == 222
                # Retire the original image while readers still enter it.
                # Its object must not need the live-name registry or migrate
                # to the newly published group's methods.
                RustCall.unload_library(old.lib_name)
                @test !haskey(RustCall.RUST_LIBRARIES, old.lib_name)
                @test getfield(old, :alive)[]
                @test original_free.handle in RustCall.retired_handles(old.lib_name)
                @test Base.invokelatest(stable_stamp, old) == 111
            end
        end
    finally
        stop[] = true
        for reader in readers
            valid, calls = fetch(reader)
            @test valid
            @test calls > 0
        end
        for object in objects
            finalize(object)
        end
        republish(members)
    end
    @test RustCall.finalizer_failure_count() == before
    @test_throws RustCall.RustError Base.invokelatest(stable_stamp, old)
    # All readers joined and every object finalized: this is the explicit
    # quiescence point at which reclaiming this test's old image is safe.
    @test RustCall.close_retired_handles!(RustCall.retired_handles(old.lib_name)) > 0
    @test !getfield(old, :alive)[]
end

@testset "generic methods with stronger bounds do not block construction" begin
    rust"""
    #[derive(Default)]
    pub struct NonCopyStatePayload<T> { value: Vec<T> }
    #[julia]
    pub struct StrongBound<T> { value: T }
    impl<T> StrongBound<T> {
        pub fn new() -> Self where T: Default { Self { value: T::default() } }
        pub fn copied(&self) -> T where T: Copy { self.value }
        pub fn len(&self) -> usize { 5 }
    }
    """
    object = StrongBound{NonCopyStatePayload{Int32}}()
    @test Base.invokelatest(len, object) == 5
    @test getfield(object, :free_ptr) != C_NULL
    params = Dict(:T => NonCopyStatePayload{Int32})
    constructor = RustCall.get_monomorphized_function("StrongBound_new", params)
    destructor = RustCall.get_monomorphized_function("StrongBound_free", params)
    @test constructor.handle == destructor.handle
    @test getfield(object, :lib_name) == constructor.lib_name
    @test_throws RustCall.CompilationError RustCall.monomorphize_function("StrongBound_copied", params)
    finalize(object)
end

# The group path resolves every member through `_specialized_function_info`
# (#648) with `skip_unsupported_return` set for the members not asked for: a
# method whose concrete return the FFI contract rejects is left uncached and
# does not fail construction, and raises when it is the one requested.
@testset "a group member outside the FFI contract is skipped unless requested (#648)" begin
    rust"""
    #[julia]
    pub struct SkipRet648<T> { value: T }
    impl<T: Copy> SkipRet648<T> {
        pub fn new(value: T) -> Self { Self { value } }
        pub fn value_of(&self) -> T { self.value }
        pub fn many(&self) -> Vec<T> { vec![self.value] }
    }
    """
    previous = RustCall.FFI_STRICT[]
    try
        RustCall.FFI_STRICT[] = :error
        object = SkipRet648{Int32}(Int32(7))
        @test Base.invokelatest(value_of, object) == 7
        params = Dict(:T => Int32)
        @test RustCall.get_monomorphized_function("SkipRet648_many", params) === nothing
        err = try
            RustCall.monomorphize_function("SkipRet648_many", params)
            nothing
        catch e
            e
        end
        @test err isa RustCall.RustError
        @test occursin("FFI contract", sprint(showerror, err))
        finalize(object)
    finally
        RustCall.FFI_STRICT[] = previous
    end
end

@testset "Generic Struct Test" begin
    if !RustCall.check_rustc_available()
        @test_skip "rustc not found, skipping generic struct tests"
        return
    end

    @testset "Generic Wrapper" begin
        rust"""
        #[julia]
        pub struct Wrapper<T> {
            value: T,
        }

        impl<T> Wrapper<T> {
            pub fn new(value: T) -> Self {
                Self { value }
            }

            pub fn get_value(&self) -> T where T: Copy {
                self.value
            }

            pub fn set_value(&mut self, val: T) {
                self.value = val;
            }
        }
        """

        w = Wrapper{Int32}(Int32(42))
        @test w !== nothing

        val = get_value(w)
        @test val == 42
        @test w.value == 42

        set_value(w, Int32(100))
        val2 = get_value(w)
        @test val2 == 100
        @test w.value == 100
    end

    # A generic constructor allocates, so the object it returns must capture
    # the destructor and the liveness flag of the image that allocated it,
    # from the constructor's own snapshot. It used to take them in a second
    # step afterwards, so an unload or a reload in between paired a pointer
    # from one image with another image's `free` — and, when nothing was
    # registered under the name any more, with a freshly invented "alive"
    # flag that nothing would ever flip (#249, #277).
    @testset "a generic struct is bound to the image that allocated it" begin
        boxed_lib = rust"""
        #[julia]
        pub struct Boxed<T> {
            value: T,
        }

        impl<T> Boxed<T> {
            pub fn new(value: T) -> Self {
                Self { value }
            }

            pub fn get(&self) -> T where T: Copy {
                self.value
            }
        }
        """

        b = Boxed{Int32}(Int32(7))
        @test Base.invokelatest(get, b) == 7

        # What the finalizer will use: a real destructor, and the flag of the
        # image that exports it — not a fresh `Ref(true)`.
        free_ptr = getfield(b, :free_ptr)
        alive = getfield(b, :alive)
        @test free_ptr != C_NULL
        @test alive[]
        @test alive !== RustCall._state_read(RustCall.DEAD_ARTIFACT, identity)

        # The flag is a *registry* flag — the very `Ref` the loader holds for
        # the image that exports this destructor — and not a fresh `Ref(true)`
        # invented for a name nothing is registered under. That invention was
        # the bug: an object holding it would believe itself live forever,
        # and its finalizer would call into an image that had been closed.
        registered = lock(RustCall.REGISTRY_LOCK) do
            collect(values(RustCall.ARTIFACT_ALIVE))
        end
        @test any(f -> f === alive, registered)

        # Constructor, methods, accessors, and destructor for one type
        # instantiation share one artifact, so allocation and free use one
        # allocator (#291).
        lib = getfield(b, :lib_name)
        @test !isempty(lib)
        # This module's own `Boxed_free` — another test file may define a
        # generic `Boxed` of its own in the same worker, with its own
        # instantiation, and the bare name would be whichever registered last
        # (#522).
        own_free = RustCall.GENERIC_FUNCTIONS_BY_LIB[(boxed_lib, "Boxed_free")]
        free_info = RustCall.monomorphize_function(own_free, Dict{Symbol, Type}(:T => Int32))
        @test free_info.lib_name == lib
        @test free_info.func_ptr == free_ptr
        @test only(filter(info -> occursin("Boxed_free", info.name) && info.lib_name == lib,
                          collect(values(RustCall.MONOMORPHIZED_FUNCTIONS)))) === free_info

        # ...and the object still frees exactly once, without raising.
        before = RustCall.finalizer_failure_count()
        b = nothing
        GC.gc(true)
        @test RustCall.finalizer_failure_count() == before
    end
end

# A generic struct's wrappers are registered for monomorphization in one
# process-wide table. They used to be named `<Struct>_<method>` whatever module
# the struct lived in, so `geo::QualPt` and `gfx::QualPt` of two blocks both
# registered `QualPt_new`, and the second replaced the first: constructing the
# first block's struct ran the second block's wrapper. Every wrapper now hangs
# off the struct's FFI name, module path folded in, and Julia takes each name
# from the manifest (#462).
@testset "same-named generic structs in two modules keep their own wrappers (#462)" begin
    if !RustCall.check_rustc_available()
        @test_skip "rustc not found"
        return
    end
    @eval module GenericQualGeo
    using RustCall
    rust"""
    pub mod geo {
        #[julia]
        pub struct QualPt<T> { pub x: T }
        impl<T: Copy> QualPt<T> {
            pub fn new(x: T) -> Self { Self { x } }
            pub fn tag(&self) -> i32 { 1 }
        }
    }
    """
    end
    @eval module GenericQualGfx
    using RustCall
    rust"""
    pub mod gfx {
        #[julia]
        pub struct QualPt<T> { pub pad: i64, pub x: T }
        impl<T: Copy> QualPt<T> {
            pub fn new(x: T) -> Self { Self { pad: 99, x } }
            pub fn tag(&self) -> i32 { 2 }
        }
    }
    """
    end
    for name in ("geo__QualPt_new", "geo__QualPt_tag", "geo__QualPt_get_x", "geo__QualPt_free",
                 "gfx__QualPt_new", "gfx__QualPt_tag", "gfx__QualPt_get_pad", "gfx__QualPt_free")
        @test haskey(RustCall.GENERIC_FUNCTION_REGISTRY, name)
    end
    @test !haskey(RustCall.GENERIC_FUNCTION_REGISTRY, "QualPt_new")

    geo = Base.invokelatest(() -> GenericQualGeo.QualPt{Int32}(Int32(5)))
    gfx = Base.invokelatest(() -> GenericQualGfx.QualPt{Int32}(Int32(7)))
    @test Base.invokelatest(GenericQualGeo.tag, geo) == 1
    @test Base.invokelatest(GenericQualGfx.tag, gfx) == 2
    @test Base.invokelatest(getproperty, geo, :x) == 5
    @test Base.invokelatest(getproperty, gfx, :x) == 7
    @test Base.invokelatest(getproperty, gfx, :pad) == 99

    before = RustCall.finalizer_failure_count()
    finalize(geo)
    finalize(gfx)
    @test RustCall.finalizer_failure_count() == before
end

@testset "generic struct: borrowed sibling, Self-returning method, bare constructor (#591, #592, #593, #595)" begin
    if !RustCall.check_rustc_available()
        @test_skip "rustc not found"
        return
    end
    @eval module GenericMemberProbe
    using RustCall
    rust"""
    #[derive(JuliaStruct)]
    pub struct MemberVec<T> { pub x: T, pub y: T }

    #[julia]
    impl<T: Copy + std::ops::Add<Output = T>> MemberVec<T> {
        pub fn new(x: T, y: T) -> Self { MemberVec { x, y } }
        pub fn sum(&self, other: &MemberVec<T>) -> T { self.x + other.x }
        pub fn absorb(&mut self, other: &mut MemberVec<T>) -> T {
            self.x = self.x + other.x;
            other.y = self.y;
            self.x
        }
        pub fn update(&mut self, other: &MemberVec<T>) -> T {
            self.x = self.x + other.x;
            self.x
        }
        pub fn mix(&self, x: &MemberVec<T>, y: &mut MemberVec<T>) -> T {
            y.y = x.y;
            y.y
        }
        pub fn offset(&self, dx: T) -> Self { MemberVec { x: self.x + dx, y: self.y } }
    }

    /// The impl names its parameter `U` while the struct declares `T`.
    #[derive(JuliaStruct)]
    pub struct RenamedVec<T> { pub x: T, pub y: T }

    #[julia]
    impl<U: Copy + std::ops::Add<Output = U>> RenamedVec<U> {
        pub fn new(x: U, y: U) -> Self { RenamedVec { x, y } }
    }
    """
    end

    @testset "a borrowed sibling travels as its handle's pointer (#591)" begin
        a = Base.invokelatest(GenericMemberProbe.MemberVec{Float64}, 1.0, 2.0)
        b = Base.invokelatest(GenericMemberProbe.MemberVec{Float64}, 10.0, 20.0)
        @test Base.invokelatest(GenericMemberProbe.sum, a, b) == 11.0
        @test Base.invokelatest(GenericMemberProbe.sum, a, a) == 2.0

        # A `&mut` sibling is lent too, and its mutation is visible afterwards.
        c = Base.invokelatest(GenericMemberProbe.MemberVec{Float64}, 5.0, 6.0)
        @test Base.invokelatest(GenericMemberProbe.absorb, a, c) == 6.0
        @test c.y == 2.0
        @test Base.invokelatest(getproperty, c, :y) == 2.0

        # Two shared borrows may alias; Rust allows that.
        shared = Base.invokelatest(GenericMemberProbe.MemberVec{Float64}, 2.0, 3.0)
        @test Base.invokelatest(GenericMemberProbe.sum, shared, shared) == 4.0

        # Another instantiation, a freed handle, and any overlap involving an
        # exclusive borrow are refused before Rust sees anything.
        other = Base.invokelatest(GenericMemberProbe.MemberVec{Float32}, 1, 2)
        @test_throws ArgumentError Base.invokelatest(GenericMemberProbe.sum, a, other)
        @test_throws ArgumentError Base.invokelatest(GenericMemberProbe.absorb, a, a)
        @test_throws ArgumentError Base.invokelatest(GenericMemberProbe.update, a, a)
        @test_throws ArgumentError Base.invokelatest(GenericMemberProbe.mix, a, a, a)
        finalize(b)
        @test_throws RustCall.RustError Base.invokelatest(GenericMemberProbe.sum, a, b)

        # Distinct borrows of the same instantiation still work.
        d = Base.invokelatest(GenericMemberProbe.MemberVec{Float64}, 7.0, 8.0)
        @test Base.invokelatest(GenericMemberProbe.update, shared, d) == 9.0
        @test Base.invokelatest(GenericMemberProbe.mix, shared, d, c) == 8.0
        @test c.y == 8.0
    end

    @testset "an instance method returning the struct allocates a handle (#592)" begin
        v = Base.invokelatest(GenericMemberProbe.MemberVec{Float64}, 1.0, 2.0)
        w = Base.invokelatest(GenericMemberProbe.offset, v, 1.0)
        @test w isa GenericMemberProbe.MemberVec{Float64}
        @test Base.invokelatest(getproperty, w, :x) == 2.0
        @test Base.invokelatest(getproperty, w, :y) == 2.0
        @test Base.invokelatest(getproperty, v, :x) == 1.0   # the receiver is untouched
        # The result owns its allocation: finalizing it is safe and independent.
        finalize(w)
        @test Base.invokelatest(getproperty, v, :x) == 1.0

        f = Base.invokelatest(GenericMemberProbe.MemberVec{Float32}, 1, 2)
        g = Base.invokelatest(GenericMemberProbe.offset, f, 0.5f0)
        @test g isa GenericMemberProbe.MemberVec{Float32}
        @test Base.invokelatest(getproperty, g, :x) == 1.5f0
    end

    @testset "a bare constructor infers the struct's parameters (#593)" begin
        v = Base.invokelatest(GenericMemberProbe.MemberVec, 3.0, 4.0)
        @test v isa GenericMemberProbe.MemberVec{Float64}
        @test Base.invokelatest(getproperty, v, :x) == 3.0

        f = Base.invokelatest(GenericMemberProbe.MemberVec, 3.0f0, 4.0f0)
        @test f isa GenericMemberProbe.MemberVec{Float32}

        i = Base.invokelatest(GenericMemberProbe.MemberVec, Int64(3), Int64(4))
        @test i isa GenericMemberProbe.MemberVec{Int64}

        # The impl may name the parameter differently from the struct
        # declaration; the argument types are read in the wrapper's namespace.
        r = Base.invokelatest(GenericMemberProbe.RenamedVec, 1.0, 2.0)
        @test r isa GenericMemberProbe.RenamedVec{Float64}
        @test Base.invokelatest(getproperty, r, :y) == 2.0

        # Arguments that disagree, or a parameter no argument pins, are named.
        err = try
            Base.invokelatest(GenericMemberProbe.MemberVec, 1.0, 2)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("type parameter T", sprint(showerror, err))
    end

    @testset "an unsupported parameter is reported against the struct (#595)" begin
        err = try
            Base.invokelatest(GenericMemberProbe.MemberVec{Float16}, Float16(1), Float16(2))
            nothing
        catch e
            e
        end
        @test err isa ErrorException
        message = sprint(showerror, err)
        @test occursin("MemberVec{Float16}", message)
        @test occursin("Float16", message)
        @test occursin("Float64", message)   # the supported set is named
    end
end
