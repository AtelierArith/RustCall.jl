# Agent instructions

This file is the single source of truth for agents working on RustCall.jl.

RustCall.jl lets Julia 1.12+ call Rust through a C-compatible ABI. Start at
[`src/RustCall.jl`](src/RustCall.jl) for the public macros and include order.
The [internals guide](docs/src/en/internals.md) describes the compilation and dispatch paths.

## Project conventions

- Use four spaces, CamelCase for modules and types, and snake_case for functions and variables.
- Extend the existing build and binding paths. Keep generated code deterministic and cache-aware.
- Export only the user-facing macros listed in `src/RustCall.jl`. Qualify other names with `RustCall.` or import them explicitly. See `test/test_exports.jl`.
- Keep mutable registries in `RustCall.STATE`. Follow the lock ordering in the `RustCallState` docstring in `src/loading/state.jl`. Hold the lock only for in-memory transactions.
- Resolve FFI call targets from a single library generation. Keep function pointers, error channels and liveness flags together.
- Add tests for new behavior and regression tests for fixes.

## Project skills

Canonical project skills live under `.agents/skills/`:

- [`.agents/skills/pr-babysit/SKILL.md`](.agents/skills/pr-babysit/SKILL.md)
  monitors a pull request through current-head CI and a converged review.
- [`.agents/skills/release-rustcall/SKILL.md`](.agents/skills/release-rustcall/SKILL.md)
  defines the release procedure. Read it before bumping a version or posting
  release notes. Registration is requested on issue #229 with
  `@JuliaRegistrator register`, never on a pull request; Rust crate publication
  uses the separate `PublishCrates.yml` workflow.

The matching paths under `.claude/skills/` are compatibility symlinks. Edit the
canonical `.agents/skills/` files only.

## Pull request loop

1. Branch off `origin/main`, never commit to `main`. Open a **draft** PR; commit in steps that each leave `Pkg.test()` green.
2. Comment `@codex review` the moment a push lands — the first push and every fix push — without waiting for CI; CI and Codex run in parallel. Codex does **not** re-review on its own here: a push without a fresh request gets no review. Do not push mid-round.
3. Track CI and Codex **per head SHA**.
4. For every finding: fix it with a regression test, reply on the thread with the fixing SHA, resolve. Do not resolve threads you did not act on.
5. When findings converge on one class that a tech-debt issue owns, post a "scope decision" comment naming that issue, stop re-requesting review, merge on green, and record the deferred items on the issue.
6. `Closes #N` only when every acceptance criterion of #N has a named test (criterion → test in the PR body); otherwise `Advances #N` with the remainder listed.
7. Squash-merge with subject `<PR title> (#PR)` once CI is green and no threads are unresolved.

## Before running tests

- Build the extractor with `julia --project deps/build.jl` (or `Pkg.build("RustCall")`) and export `RUSTCALL_EXTRACT="$PWD/deps/rustcall_extract/target/release/rustcall-extract"`. The build script also writes the extractor's identity record beside the binary (#409); a raw `cd deps/rustcall_extract && cargo build --release` works too, but that binary has no record and is identified by its bytes, so the toolchain fingerprint — and every cache key — moves on each rebuild.
- Golden corpus: run the plain `cargo test` in `deps/rustcall_julia_core` first; a golden failure means the extractor output changed. Only if that change is intended, regenerate with `UPDATE_GOLDEN=1 cargo test` (it overwrites without comparing) and review `git diff tests/corpus`.
- All `scripts/lint_*.sh src` must pass; `julia --project=docs docs/make.jl` must exit 0.
- Check PyO3 test output for `skipping` and inspect the reported reason. A `:link_libpython` wrapper needs a linkable interpreter library. Install the Python development package or set `PYO3_PYTHON` to an interpreter with a linkable library. Once that prerequisite holds, wrapper build and load errors must fail the test. See `test/pyo3_wrapper_helpers.jl`.

## Local checks

After the build and golden tests above, run `julia --project -e 'using Pkg; Pkg.test()'`.
To check the export contract alone, run `julia --project test/test_exports.jl`.

For a run with zero `Broken` results, use
`julia --threads=4 --project test/runtests.jl --full --jobs=2`.
It enables the external crate and PythonCall integrations and fails on any
skip or known failure. It needs network access on a cold cache. The
[project guide](docs/src/en/project_guide.md#Test-Suite) covers Python setup.
Report skipped tests separately when running the default suite.

For Rust changes, run `cargo fmt --check`, `cargo clippy --all-targets --all-features -- -D warnings`
and `cargo test --all-features` in each affected crate.

## Rules CI enforces

- No `(@ref)` links to internal bindings in `src/*.jl` docstrings.
- No `include` lines in `test/runtests.jl`; `test_*.jl` files are discovered automatically.
- No regexes over Rust source in `src/`; Rust syntax is parsed only in `deps/rustcall_julia_core`.
- Use `src/artifacts/artifact_id.jl` for artifact identity, `src/ffi/ffi_contract.jl` for FFI types and `src/loading/loadpolicy.jl` for library loading and unloading.
- Windows: unload libraries before deleting temp trees; a mapped DLL cannot be removed.
- Finalizers must never lock, resolve symbols or log. Capture pointers at construction time. See `test/test_finalizers.jl`.

## Rust crate versions

- The three crates published on crates.io — `rustcall_julia_core`, `rustcall_julia_macros`, `rustcall_julia_macros_impl` — share **one version of their own**, never bumped to match `Project.toml`. `test/test_schema_version.jl` fails when the three drift. `rustcall_extract` is not published and is kept in step with the package.
- A published-crate bump edits their `Cargo.toml`s, the **exact** `version = "=x.y.z"` requirement each puts on the one below it, and the committed lockfiles that record them as path dependencies — `deps/rustcall_extract/Cargo.lock`, the three `test/fixtures/sample_crate*/Cargo.lock` and `examples/SafeLedger.jl/deps/safe_ledger/Cargo.lock`, refreshed with `cargo update -w --offline` in each directory (`deps/build.jl` builds the extractor with `--locked`, so a stale entry fails every `Pkg.build`; `test/test_schema_version.jl` fails when any of those entries disagrees with the crates' version) (`rustcall_julia_macros` → `rustcall_julia_macros_impl` → `rustcall_julia_core`); `test/test_schema_version.jl` fails when a requirement is not exact or names another version. The path stays; the version is what crates.io resolves after the path is stripped, and it is exact because the facade's checked-in `rt.rs` is generated by the core of the same version — a caret requirement would let Cargo pair an old facade with a newer proc macro. Publish in that dependency order, `cargo publish --dry-run` at each step.
- `RustCall.BINDINGS_FORMAT_VERSION`, the format of a `write_bindings_to_file` file, is the package's `Project.toml` `MAJOR.MINOR` read at load time (`RELEASE_FORMAT_IDENTIFIER`, shared with `MANIFEST_SCHEMA_VERSION`; #489), never a separately bumped integer. A file loads when its `MAJOR.MINOR` equals the loading RustCall's (patch may differ); another minor or major — and every file of the old integer format (13 and below, RustCall ≤ v0.6.6), which declares no `_BINDINGS_FORMAT` — is refused with a message to regenerate it with `write_bindings_to_file`. So a bindings-format change ships only in a minor or major release, and a `MAJOR.MINOR` bump updates the marker quoted in `docs/src/en/crate_bindings.md` (`test/test_crate_bindings.jl` compares it with the constant).
- Their version is semver for the crates' own API, not the package's: every `pub mod` of `rustcall_julia_core/src/lib.rs` is public API, so removing or changing a `pub` item reachable through it (a function, a signature, a field of a `pub` struct) — or making `#[julia]` refuse or lower differently what it accepted — is a **minor** bump while they are `0.x` (`0.1.0` → `0.2.0` for #470, #475, #479, #480, #483, #492, #498; #487). Additive-only changes are a patch. The bump is a separate decision from the package's release and is recorded in the changelog's entry for the release that carries it.
- `rustcall_julia_core::manifest::SCHEMA_VERSION` is a **literal** equal to the package's `Project.toml` `MAJOR.MINOR`, not derived from any crate version; `test/test_schema_version.jl` compares it through the extractor's `schema-version` output. A package `MAJOR.MINOR` bump updates that literal (and `deps/rustcall_extract/Cargo.lock` when `rustcall_extract`'s `Cargo.toml` moves).
- Every `RUSTCALL_RELEASE_CRATES` crate's `[package] version` stays out of artifact identities (#372, #409), so a version-only bump must move no cache key. Only the version lines are left out: every other byte of those `Cargo.toml`s — a comment included — is hashed, so a bump edits nothing else in them (a stale `0.1.0` in a comment is cheaper than a moved cache key).
- Publishing is automated: `.github/workflows/PublishCrates.yml` runs `scripts/publish_rust_crates.sh` after a green `CI` **push** run of this repository's `main` (a pull-request run whose branch is named `main` does not qualify; a manual dispatch is accepted only from `main`), publishing whichever of the three is not on crates.io yet, in dependency order. The script is idempotent; its `--dry-run` runs `cargo publish --dry-run` on every crate it would upload whose dependencies are already on crates.io, and names (rather than passes) a crate it cannot check because a sibling earlier in the same run is not uploaded yet. The `CARGO_REGISTRY_TOKEN` secret lives in the `release` environment and must never reach a pull request.
