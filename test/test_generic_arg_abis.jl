# A generic `rust"""` function whose signature carries an argument the
# monomorphized call path lowers to more than one slot (#642).
#
# `rustcall-extract specialize` reports each argument's manifest ABI, and the
# specialized wrapper takes the slots that ABI names: `Option<&str>` is an `i32`
# presence tag plus a `(ptr, len)` pair. `_call_monomorphized` used to pass every
# string-like ABI as two slots and everything else as one, so Rust read past the
# arguments it was given and the process segfaulted. `Option<&str>` is now
# passed as its three slots; an ABI the path cannot build is refused with a
# `RustError` before Rust is called.
using RustCall
using Test

const _GENERIC_ABI_BLOCK = """
pub fn opt_len<T: Copy>(x: T, s: Option<&str>) -> usize {
    let _ = x;
    match s { Some(v) => v.len(), None => 1000 }
}

pub fn slice_len<T: Copy>(x: T, xs: &[i32]) -> usize {
    let _ = x;
    xs.len()
}

pub fn opt_scalar<T: Copy>(x: T, y: Option<i32>) -> i32 {
    let _ = x;
    y.unwrap_or(-1)
}
"""

function _generic_abi_module()
    m = Module(:GenericArgAbiBlock)
    Core.eval(m, :(using RustCall))
    Core.eval(m, Meta.parse("rust\"\"\"\n" * _GENERIC_ABI_BLOCK * "\n\"\"\""))
    return m
end

@testset "generic functions with multi-slot argument ABIs (#642)" begin
    if !RustCall.check_rustc_available()
        @test_skip "rustc is not available"
    else
        m = _generic_abi_module()

        @testset "Option<&str> is passed as its three slots" begin
            @test Core.eval(m, :(@rust opt_len(Int32(1), "hello")::UInt)) == 5
            @test Core.eval(m, :(@rust opt_len(Int64(1), "")::UInt)) == 0
            @test Core.eval(m, :(@rust opt_len(Int32(1), nothing)::UInt)) == 1000
            # Anything but `nothing` or a string is refused before the call.
            err = try
                Core.eval(m, :(@rust opt_len(Int32(1), 42)::UInt))
                nothing
            catch e
                e
            end
            @test err isa ArgumentError
        end

        @testset "an ABI the generic path cannot build is refused, not called" begin
            for call in (:(@rust slice_len(Int32(1), Int32[1, 2, 3])::UInt),
                         :(@rust opt_scalar(Int32(1), Int32(5))::Int32))
                err = try
                    Core.eval(m, call)
                    nothing
                catch e
                    e
                end
                @test err isa RustCall.RustError
                @test occursin("#642", sprint(showerror, err))
            end
        end
    end
end
