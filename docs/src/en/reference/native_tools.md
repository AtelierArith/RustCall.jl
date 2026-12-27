# Native tools

`Pkg.build("RustCall")` builds two Rust crates. The `rustcall_helpers` library
manages Rust-owned values such as `RustVec`. The `rustcall-extract` executable
reads Rust source and emits the [FFI manifest](manifest.md).

## Build and lookup paths

In a development checkout, Cargo writes each product under
`deps/<crate>/target/release/`. For an installed package, RustCall uses a
version-specific Scratch directory so a shared package tree can stay read-only.
`RUSTCALL_HELPERS` and `RUSTCALL_EXTRACT` take priority during lookup.
Check the paths in the Julia process that loads the package.

```julia
RustCall.native_product_candidates(:rustcall_helpers)
RustCall.native_product_candidates(:extractor)
```

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "native_layout.jl")]
```

## Extractor identity

The build script writes `rustcall-extract.identity.toml` beside the extractor.
For a canonical build, the source digest in that record lets equivalent builds
share [cached artifacts](artifacts.md). If a Cargo setting changes the build,
or the record is missing or no longer matches the executable, RustCall uses the
binary's bytes to identify it. Rebuild with `Pkg.build("RustCall")` to refresh
the record after changing the source.

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "artifacts", "extractor_identity.jl")]
```
