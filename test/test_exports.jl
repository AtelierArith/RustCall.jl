# Pin the minimal-exports contract (CLAUDE.md): only the four user-facing
# macros are exported by `RustCall`; every other API is reached as
# `RustCall.name` or `import RustCall: name`.

using RustCall
using Test

@testset "RustCall exports only user-facing macros" begin
    expected = Set([
        :RustCall,
        Symbol("@rust"),
        Symbol("@rust_str"),
        Symbol("@rust_crate"),
        Symbol("@register_ffi_struct"),
    ])
    @test Set(names(RustCall)) == expected
end
