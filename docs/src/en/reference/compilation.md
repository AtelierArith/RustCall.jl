# Front doors: `rust"""..."""`, `@rust`

The front doors a user writes. The pipeline behind them — the `rustc`
invocation and the `ccall` expressions generated from the
[FFI manifest](manifest.md) — is on [Compiler and codegen](codegen.md).

## `rust"""..."""` (`src/macros/ruststr.jl`)

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "macros", "ruststr.jl")]
```

## `@rust` (`src/macros/rustmacro.jl`)

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "macros", "rustmacro.jl"), joinpath("src", "macros", "rust_call_expansion.jl")]
```

## Precompilation and module state

[Precompilation](../precompilation.md) records the blocks owned by a module.
When a library gets a new name on reload, the module must keep its original
block order so that `@rust` still selects the same definition.

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "precompile.jl"), joinpath("src", "loading", "module_state.jl")]
```
