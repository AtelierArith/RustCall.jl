# Artifact identity and caching

Every compiled artifact — a direct `rustc` build, a generated Cargo project, a
monomorphized generic, a `@rust_crate` library — is named by an
[`RustCall.ArtifactId`](@ref) and looked up by its [`RustCall.artifact_key`](@ref).
Identity is computed in exactly one place, `src/artifacts/artifact_id.jl`; the cache in
`src/artifacts/cache.jl` stores what that identity names, in a Scratch.jl space (#252,
#278).

## Artifact identity (`src/artifacts/artifact_id.jl`)

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "artifacts", "artifact_id.jl")]
```

## Short names owned by the full key (`src/artifacts/short_name.jl`)

Where Windows' path limit makes a short id a location — a crate's Cargo target
directory, the PyO3 wrapper's Cargo package, the PyO3 host extension's cache
directory, a debug build's files — the name is spelled and owned here: a
persistent name is claimed for good by the full key, and a build holds the
name's lock from build start through copy-out (#504). A location with files but
no owner record is emptied or refused, never adopted; on a file system without
locking, emptying it is refused too and it must be removed by hand, since the
claim lock cannot keep two claimants apart there (#507 review).

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "artifacts", "short_name.jl")]
```

## Cache (`src/artifacts/cache.jl`)

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "artifacts", "cache.jl"), joinpath("src", "artifacts", "publication.jl")]
```
