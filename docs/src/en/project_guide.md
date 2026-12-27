# Project Guide

This page collects repository-oriented information that no longer lives in the top-level README. Use it when you are working from a source checkout, browsing the codebase, or looking for runnable material in the repository.

For how the pieces fit together at run time, from a `rust"""` block to a `ccall`, read [How RustCall Calls Rust](internals.md) first; this page is about the repository around that mechanism.

## Repository Layout

- `src/`: main implementation. `src/RustCall.jl` is the package entry point.
- `test/`: package test suite. `test/runtests.jl` is the main entry point.
- `docs/`: Documenter sources and generated-site configuration.
- `deps/`: the Rust crates: the `syn`-based core (`rustcall_julia_core`), the `rustcall-extract` CLI, the `#[julia]` attribute crates (`rustcall_julia_macros`, `rustcall_julia_macros_impl`) and the ownership helpers (`rustcall_helpers`).
- `examples/`: runnable examples covering inline Rust, crate bindings, Pluto, and package-style usage.
- `benchmark/`: benchmark scripts for core calls, arrays, generics, and ownership helpers.

## Source directories

`src/RustCall.jl` is the package entry point and owns the include order. Its
implementation is grouped by subsystem:

- `src/artifacts/`: artifact identity, cache records, and build environment snapshots.
- `src/build/`: rustc, Cargo projects, dependency inspection, and diagnostics.
- `src/extractor/`: FFI manifest consumption (`rustcall-extract` CLI), inline expansion, and generic specialization.
- `src/ffi/`: FFI types, conversion rules, Rust-to-Julia item naming (`julia_names.jl`), ownership, numeric buffers, and wrapper code generation.
- `src/loading/`: state container (`state.jl`, `state_filter.jl`), library loading, module state, and hot reload.
- `src/macros/`: Rust string and call macros, generics, and `#[julia]` function wrappers.
- `src/crate_bindings/`: the `@rust_crate` composition root and its scanning, build, emitter, runtime, and generic-instance components.
- `src/pyo3/`: PyO3 wrapper planning and Python host integration.
- `src/native_layout.jl`: the shared build-layout policy included by `src/RustCall.jl` and `deps/build.jl`.
- `src/precompile.jl`: package-image precompile workloads (`__init__` helper-load and crate scan/hash paths).

All implementation files still define bindings in `RustCall`; the folders do
not introduce nested modules. Source-level checks follow literal includes from
the composition roots with `test/source_helpers.jl`, so moving a component does
not narrow their coverage.

## Crate binding components

`src/crate_bindings/crate_bindings.jl` composes the following files in dependency
order. They all define bindings in `RustCall`; the split introduces no new
public module, changes no function signature, and retains the written-bindings
format.

| Component | Responsibility |
| --- | --- |
| `crate_scan.jl` | Crate metadata, extraction, and Rust wrapper projects |
| `crate_build_env.jl` | Build records, precompile dependencies, environment and interpreter checks |
| `crate_module_expr.jl` | In-memory module template and shared initialization prologue |
| `crate_layout.jl` | Module tree, collision checks, emitted names, and traversal |
| `crate_wrappers_expr.jl` | Expression wrappers and shared field and payload plans |
| `crate_build.jl` | Build orchestration, artifact keys, and bindings-format checks |
| `crate_runtime.jl` | Runtime binding proxies, dynamic loading, and `@rust_crate` |
| `crate_write.jl` | Persisted bindings build and library placement |
| `crate_module_source.jl` | Source-text module and wrapper emission for persisted bindings |
| `instances.jl` | Concrete `#[julia]` Rust wrapper source for a dependency's generics |

Both emitters use the same layout, build record, field plans, and payload
plans. Keep shared decisions there when changing generation. Source-level tests
walk component includes from the composition root, and the files remain within
the `src/crate_bindings/` directory.

## Bundled Examples

- `examples/MyExample.jl`: package-style example using inline `rust"""..."""` blocks.
- `examples/SampleCrate.jl`: a Julia package with the Rust crate
  `deps/sample_crate` embedded in it, using `#[julia]` (Rust and Julia in
  separate files, bindings written by `deps/build.jl`, tested with `Pkg.test()`).
  Its `src/inline.jl` also carries a `rust"""` block beside those bindings, and
  the test suite checks that the two libraries coexist.
- `examples/RustCrateMacro.jl`: a Julia package that binds a `#[julia]` crate
  with the `@rust_crate` macro at its top level (`submodule="Bindings"`, built
  while the package is precompiled, nothing generated in the repository) and
  carries a `rust"""` block in the same module; all three front doors coexist
  and compose.
- `examples/SampleCratePyO3.jl`: a Julia package with the dual Julia/Python
  crate `deps/sample_crate_pyo3` embedded in it; `deps/sample_crate_pyo3/main.py`
  is its Python consumer.
- `examples/SampleCratePyO3Only.jl`: a Julia package with the **PyO3-only**
  crate `deps/sample_crate_pyo3_only` embedded in it — no RustCall attribute
  anywhere — bound through the wrapper crate RustCall generates
  (`write_bindings_to_file`, #275 Phase 2; see [PyO3 Crates](pyo3.md)). pyo3 is
  a mandatory dependency of that crate, so the wrapper links libpython and
  building the package needs a Python interpreter (`PYO3_PYTHON` pins one).
- `examples/SafeLedger.jl`: the worked example of
  [Safe Rust/Julia Integration](integration_guide.md).
- `examples/RustCrateMacroPyO3Only.jl`, `examples/Pyo3HostImport.jl`: the
  `@rust_crate` and Python-host variants of the PyO3 workflows
  ([PyO3 Crates](pyo3.md)).
- `examples/pluto/hello.jl`: Pluto-oriented walkthrough. CI runs it headlessly with
  Pluto (`examples/pluto/run_notebook.jl`, the `Pluto - hello.jl` job of the
  `Examples` workflow) and fails when any cell errors.

Every `examples/*.jl` directory is a Julia package, and each is self-contained:
the crate it binds lives under its own `deps/<crate>/`, in the layout the
[Precompilation Support](precompilation.md) guide prescribes, and the only
reference it makes outside its directory is the `rustcall_julia_macros` path
dependency (the crate is on crates.io, but an example takes this checkout's
copy so that it tests the attribute of the same tree; the PyO3-only crate
has none, its generated wrapper being what depends on `rustcall_julia_macros`). Run
its tests against the RustCall of this checkout from the repository root:

```bash
julia --project=examples/MyExample.jl -e 'using Pkg; Pkg.develop(path="."); Pkg.test()'
julia --project=examples/SampleCrate.jl -e 'using Pkg; Pkg.develop(path="."); Pkg.test()'
julia --project=examples/SampleCratePyO3.jl -e 'using Pkg; Pkg.develop(path="."); Pkg.test()'
julia --project=examples/SampleCratePyO3Only.jl -e 'using Pkg; Pkg.develop(path="."); Pkg.test()'
```

The Pluto notebook activates the repository root itself, so instantiate and build
the root project before running it headlessly (Pluto comes from
`examples/pluto/Project.toml`):

```bash
julia --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.build("RustCall")'
julia --project=examples/pluto -e 'using Pkg; Pkg.instantiate()'
julia --project=examples/pluto examples/pluto/run_notebook.jl
```

The `Examples` GitHub workflow runs the same `Pkg.test()` for each package on
every push.

## Manifest Schema and Releases

The extractor's manifest carries a `schema_version`, and RustCall refuses a
manifest whose identifier is not its own. Since **v0.4.0** that identifier is
the **`MAJOR.MINOR` of the release** — `"0.9"` for every v0.9.x — derived on
the Julia side from `Project.toml`, and on the Rust side a **literal**,
`rustcall_julia_core::manifest::SCHEMA_VERSION`, kept equal to it by hand and
checked by `test/test_schema_version.jl` through the extractor's
`schema-version` output (#372, #451). It is not derived from any crate's
`Cargo.toml`: the three published crates carry a version of their own (`0.1.0`
at first, `0.2.0` since #487, `0.3.0` since v0.7.1, `0.4.0` since v0.7.2, `0.4.1` since v0.8.0, `0.4.2` since v0.8.1, `0.4.3` since v0.9.0, `0.5.0` since v0.9.1, `0.6.0` since v0.9.2), independent of the package's. Through v0.3.x the identifier was an
integer bumped on every manifest edit, last `13`.

What that means in practice:

- A **patch** release never changes the identifier. An installed extractor and
  every cached artifact stay valid across it; the identifier is one input of
  `toolchain_fingerprint`, which every artifact identity folds in, so this is
  exactly what decides whether the cache survives an upgrade. Two more things
  make that true rather than nominal: the extractor enters the fingerprint as
  the digest of the sources it was built from, computed by `deps/build.jl`
  from Cargo's own view of the build and stored beside the binary keyed by its
  SHA-256 (`rustcall-extract.identity.toml`, #409) — not as the bytes of a
  binary that a version bump alone changes. That digest is claimed only for
  a *plain* build, one nothing outside the sources could have shaped (no
  `RUSTFLAGS`, wrapper, linker, profile override or source replacement in
  the environment, no `[build]`, `[target]`, `[env]` or `[source]` table in
  a discovered `config.toml`; the closed rule of #413); any other build is
  identified by its bytes, which is still exact, only not stable across a
  version bump. And this package's own release crates' `[package]
  version`, together with the lockfile lines that record it for a path
  dependency, are left out of every artifact identity. No other crate's
  version is: a crate may read `env!("CARGO_PKG_VERSION")`. The exception
  is decided by provenance, not by name: a manifest loses its version only
  when it *is* this package's `deps/<name>/Cargo.toml`, and a lockfile entry
  only when the lockfile's crate takes that name by path from this package's
  `deps/`; a fork or a stranger called `rustcall_julia_core` keeps its version.
- A **minor** release always changes it. `Pkg.build("RustCall")` rebuilds the
  extractor once, every cache key moves, and the manifest may change shape
  freely inside that release. A manifest change that has to ship in a *patch*
  must therefore be additive and optional.
- The **published** crates (`rustcall_julia_core`, `rustcall_julia_macros`,
  `rustcall_julia_macros_impl`) are on crates.io and share a version of their
  own, independent of the package's: that version says what the crates' API
  promises, while the identifier above says what manifest the release speaks.
  `test/test_schema_version.jl` fails when the three drift. A version bump of
  the crates is therefore a bump of their `Cargo.toml`s, of the exact
  `version = "=x.y.z"` requirements between them, and of the committed
  lockfiles that record them as path dependencies —
  `deps/rustcall_extract/Cargo.lock`, the three
  `test/fixtures/sample_crate*/Cargo.lock` and
  `examples/SafeLedger.jl/deps/safe_ledger/Cargo.lock`, refreshed with
  `cargo update -w --offline` in each directory (the extractor is built with
  `--locked`, so a stale entry fails every `Pkg.build`; the same test fails
  when an entry disagrees). Nothing else moves: `Project.toml`, the schema
  identifier and every cache key stay where they are.
- The **package** release is a bump of `Project.toml`, of
  `rustcall_julia_core::manifest::SCHEMA_VERSION` when its `MAJOR.MINOR` moves (the
  two must agree, and `test/test_schema_version.jl` compares them through the
  extractor), and of the internal `rustcall_extract`'s `Cargo.toml` (plus
  `deps/rustcall_extract/Cargo.lock`), which is not published and is kept in
  step with the package.

**Migrating from v0.3.x.** Nothing to do beyond `Pkg.build("RustCall")`: a
pre-v0.4 extractor reports `13`, which never equals a release string, and the
refusal names both and says to rebuild. Cached artifacts built by v0.3.x are
not reused — their keys carried `schema=13` — and are rebuilt on first use.

## Native Build Products

`Pkg.build("RustCall")` compiles two crates: `deps/rustcall_helpers` (the ownership
helper cdylib behind `RustBox`/`RustRc`/`RustArc`/`RustVec`) and
`deps/rustcall_extract` (the `rustcall-extract` CLI). Since #258 there is one
place that decides where they go and where they are found again,
`src/native_layout.jl`, included by both `src/RustCall.jl` and `deps/build.jl`.

- **A checkout** — this repository, a `Pkg.develop`ed clone, a git worktree —
  builds into `deps/<crate>/target`, the same directory the documented
  developer commands write to. Nothing changes for local work.
- **An installed package** — a tree under a depot's `packages/` directory —
  builds into a scratch space,
  `<depot>/scratchspaces/<RustCall UUID>/native-v1/<slug>/<crate>`. The
  installed package directory is never written to, so a read-only package
  store (shared and HPC depots, baked container images, system images,
  `Distributed` workers on a read-only mount) works. `<slug>` is Pkg's own
  per-version directory name, so two installed RustCall versions in one depot
  cannot pick up each other's extractor. (Pkg still writes its own
  `deps/build.log` next to the build script when it can — that is Pkg's log of
  the build, not a product of it.)

Both crates commit their `Cargo.lock` and are built with `--locked`. Moving
`CARGO_TARGET_DIR` does not move the lockfile: Cargo writes it beside the
manifest, inside the package tree, and on a read-only tree that fails the build
before anything is compiled. `--locked` asserts the resolution instead of
writing it — and fails loudly, in CI, the moment a lockfile goes stale against
its `Cargo.toml`, which is the right moment to notice.

The build is incremental. Through v0.3.4 `deps/build.jl` ran `cargo clean`
first, so every build event — including the transitive ones Pkg triggers — paid
a full Rust compile; Cargo's own fingerprint, which already covers the sources,
the profile and the `rustc` identity, replaces it. Rebuilding both crates
unchanged went from ~31 s to ~0.1 s of Cargo time on an M-series laptop.

Lookup order for each product, most authoritative first: the environment
override (`RUSTCALL_EXTRACT`, `RUSTCALL_HELPERS`; the v0.3.x alias
`RUSTCALL_RUST_HELPERS` and the old `librust_helpers` file name stopped being
looked for in v0.5, #417); **the directory a build
would write to right now**, asked of the same function the build asks, so a
read-only `DEPOT_PATH[1]` carrying an older product for the same slug cannot
shadow a successful `Pkg.build` into the writable depot behind it; the scratch
space of every other depot on `DEPOT_PATH`; and finally the pre-#258 in-package
location, which a tree built by an older RustCall and not rebuilt since still
has. `test/test_native_layout.jl` pins all of it.

## Test Suite

Julia reports skipped tests and known failures together as `Broken`. To run
the optional tests and require zero broken results, build the native tools
and run the full suite from the repository root.

```bash
julia --project deps/build.jl
julia --threads=4 --project test/runtests.jl --full --jobs=2
```

`--full` activates `test/full` and installs its Julia dependencies. PythonCall
uses CondaPkg to provision Python and NumPy by default. To use an existing
interpreter with NumPy and a linkable Python library, set
`JULIA_CONDAPKG_BACKEND=Null` and `JULIA_PYTHONCALL_EXE` to the interpreter's
absolute path. This run also downloads external Cargo dependencies. The
default `Pkg.test()` keeps those integrations optional.

For the same checks through Pkg, use
`Pkg.test(test_args=["--full", "--jobs=2"], julia_args=["--threads=4"])`.
The Network integration workflow runs the full suite with stable Julia on
Linux, macOS and Windows, plus Julia 1.12.0 on Linux. On macOS and Windows,
check both shards for the same commit. A manual run fails if a test fails
or a registry is unavailable.

`--jobs` controls the number of worker processes. Each worker uses Julia's
requested thread count, including workers that run one test file at a time.
Full mode uses at least two threads and fails on any skip or known failure
in the selected files. Permission tests need a temporary directory where
the current user cannot bypass access restrictions. On Windows use Git
for Windows (for Bash and grep), and a local NTFS temporary directory.
The tests use `icacls` on disposable fixtures only. The Windows tests pass
128-bit integers by pointer, as described in the [type contract](type_contract.md).

Use `--list` to see test names. You can select files by prefix, for example
`--full test_pyo3_host test_pyo3_wrapper`. In full mode every requested
prefix must match a test, and at least one file must remain after filtering
and sharding. A misspelled name fails the run even if another prefix matched.

- Root entry point: `test/runtests.jl`
- Fixture crates: `test/fixtures/sample_crate` (the `#[julia]` crate the crate-binding,
  hot-reload and static-method tests load, with test-only items such as `panicky_*`
  and `Divider`), `test/fixtures/sample_crate_pyo3` (dual bindings) and
  `test/fixtures/sample_crate_pyo3_only`, `_mixed`, `_optional` (crates carrying
  PyO3 attributes, used by the #275 scan and link-plan tests). They are test
  material, not examples; the examples under `examples/` embed their own crates.
- Coverage includes cache behavior, ownership types, arrays, generics, cargo dependencies, external crates, `#[julia]`, crate bindings, hot reload, and regressions.
- Documentation examples are checked by `test/test_docs_examples.jl`.
- The proc-macro crate has its own tests in `deps/rustcall_julia_macros/tests/`.
- The Rust toolchain is a **precondition, not a skip**, when `CI=true`:
  `test/test_toolchain.jl` asserts that rustc and cargo resolve and that
  `Pkg.build` produced the helpers library, so a provisioning failure fails the
  suite instead of letting sixty testsets step aside silently. Set
  `RUSTCALL_REQUIRE_TOOLCHAIN=true` to get the same behaviour locally.
- The **network-dependent tests are opt-in**. `test_external_crates.jl`,
  `test_ndarray.jl` and `test_phase4_ndarray.jl` build Cargo projects against
  serde_json, regex, uuid, chrono, libc and ndarray. Every registry-backed
  compilation in those three files sits behind a variable, so they reach
  crates.io only when asked to; the scheduled `Network integration` workflow
  sets all five:

  ```bash
  RUSTCALL_RUN_SERDE_TESTS=true \
  RUSTCALL_RUN_REGEX_TESTS=true \
  RUSTCALL_RUN_UUID_TESTS=true \
  RUSTCALL_RUN_CHRONO_TESTS=true \
  RUSTCALL_RUN_HEAVY_INTEGRATION_TESTS=true \
    julia --project -e 'using Pkg; Pkg.test()'
  ```

  Other files still build against the registry by design: `test_cargo.jl`
  exercises the `// cargo-deps:` path with `itoa`, and the PyO3 fixtures need
  pyo3.
- **The default run needs no crate from outside the declared closure.** Those
  two crates are listed in `test/fixtures/offline_prefetch/Cargo.toml`, and
  everything else the suite builds resolves through `path =` or through the
  dependency closure of `deps/rustcall_extract`, `deps/rustcall_helpers` and
  `deps/rustcall_julia_macros`. The `Offline tests` workflow fetches exactly
  those manifests into an empty `CARGO_HOME` and then runs the whole suite
  with `CARGO_NET_OFFLINE=true`, so a test that starts needing another
  registry crate fails until the crate is added to that manifest. The fixture
  crates carry a committed `Cargo.lock` so their resolution is pinned rather
  than being whatever crates.io offers today.

  What that job proves is that the declared closure is *sufficient*, not that
  Cargo makes no request at all: a test that builds a freshly generated Cargo
  project makes Cargo resolve a graph it has never seen, and resolving queries
  the index. Measured with a refusing proxy instead of offline mode, the
  testsets that still reach out are exactly those, and none of them wants an
  undeclared crate. To reproduce the job locally:

  ```bash
  export CARGO_HOME=$(mktemp -d)
  # A fresh first depot, so RustCall's artifact cache starts empty too: a
  # library an earlier run compiled would otherwise satisfy a Cargo-backed
  # test without Cargo being invoked at all.
  export JULIA_DEPOT_PATH="$(mktemp -d):$HOME/.julia"
  for m in deps/rustcall_extract deps/rustcall_helpers deps/rustcall_julia_macros; do
    cargo fetch --manifest-path "$m/Cargo.toml"
  done
  for lock in test/fixtures/*/Cargo.lock; do
    cargo fetch --locked --manifest-path "$(dirname "$lock")/Cargo.toml"
  done
  (cd deps/rustcall_extract && cargo build --release)
  julia --project -e 'using Pkg; Pkg.build("RustCall")'
  CARGO_NET_OFFLINE=true \
    RUSTCALL_EXTRACT=$PWD/deps/rustcall_extract/target/release/rustcall-extract \
    julia --project -e 'using Pkg; Pkg.test()'
  ```

Useful commands:

```bash
julia --project -e 'using Pkg; Pkg.test()'
julia --project test/test_cache.jl
cd deps/rustcall_julia_macros && cargo fmt --check
cd deps/rustcall_julia_macros && cargo clippy --all-targets --all-features -- -D warnings
cd deps/rustcall_julia_macros && cargo test --all-features
```

## Benchmarks

The benchmark project uses this checkout through a relative path in `[sources]`.
Build the native tools first. The smoke test checks that the scripts run and
return the expected results. Use the individual scripts for measurements.

```bash
julia --project deps/build.jl
julia --threads=3 --project=benchmark benchmark/smoke.jl
julia --project=benchmark benchmark/benchmarks.jl
julia --project=benchmark benchmark/benchmarks_arrays.jl
julia --project=benchmark benchmark/benchmarks_generics.jl
julia --threads=4 --project=benchmark benchmark/benchmarks_ownership.jl
```

## Development Setup

For local development from a checkout:

```bash
julia --project -e 'using Pkg; Pkg.instantiate()'
julia --project -e 'using Pkg; Pkg.build("RustCall")'
julia --project -e 'using Pkg; Pkg.test()'
julia --project=docs docs/make.jl
```

The repository also includes a local `AGENTS.md` file, the single source of
implementation notes and conventions used by coding agents working in this tree.

The repository includes a `.devcontainer/` configuration (Julia, a Rust toolchain and the editor extensions for both), so the checkout can also be opened in a VS Code Dev Container or GitHub Codespaces.

## Contributing

Pull requests are the expected contribution path.

- Start from a local checkout and run the setup commands above.
- Run `julia --project -e 'using Pkg; Pkg.test()'` before sending changes.
- If you touch the proc-macro crate, also run the Cargo checks listed in the test section.
- Follow the repository conventions documented in `AGENTS.md` when working on RustCall internals.

There is no dedicated `CONTRIBUTING.md` file in this checkout today, so this section is the current contributor-facing summary.

## License

RustCall.jl is released under the MIT License; see the top-level `LICENSE` file.

## Credits

- Inspired by [Cxx.jl](https://github.com/JuliaInterop/Cxx.jl).
- Built on [RustToolChain.jl](https://github.com/AtelierArith/RustToolChain.jl) for the Rust toolchain.
- Development has been supported by AI coding tools and agents including Codex, Claude Code, and Cursor.

## Related Projects

- [Cxx.jl](https://github.com/JuliaInterop/Cxx.jl): C++ FFI for Julia.
- [CxxWrap.jl](https://github.com/JuliaInterop/CxxWrap.jl): C++ wrapper generation for Julia.
