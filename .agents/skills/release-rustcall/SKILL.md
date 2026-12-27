---
name: release-rustcall
description: Release RustCall.jl through its registration issue, including explicit breaking-change notes for pre-1.0 minor releases and verification of General registration and TagBot. Use when asked to release or register this repository, not for unrelated version edits.
---

# Release RustCall.jl

Follow the user's requested scope and the current [AGENTS.md](../../../AGENTS.md).
Start with a read-only check of the source on `main`.

## Establish the release state

Pin the remote commit before reading `Project.toml` or inspecting checks. Use
the GitHub connector or run these commands with an authenticated GitHub CLI.
Stop the check if a lookup fails.

```sh
repo=AtelierArith/RustCall.jl
source_sha=$(gh api "repos/$repo/commits/main" --jq .sha)
printf '%s\n' "$source_sha"
gh api -H 'Accept: application/vnd.github.raw+json' \
  "repos/$repo/contents/Project.toml?ref=$source_sha"
gh run list --repo "$repo" --branch main --commit "$source_sha" \
  --workflow CI.yml --event push --json databaseId,status,conclusion,url
gh run list --repo "$repo" --branch main --commit "$source_sha" \
  --workflow NetworkIntegration.yml --json databaseId,event,status,conclusion,url
```

Compare the version with the request. Check the changelog and merged changes
since the previous registered version. Inspect the following before deciding
whether to register.

- [Registration issue #229](https://github.com/AtelierArith/RustCall.jl/issues/229),
  including the latest Registrator request and response.
- Any General registry PR linked by Registrator, its version, source commit,
  checks, and merge state.
- The corresponding Git tag and GitHub release, if already present.

## Choose the next step

- If the version is registered, continue with TagBot verification.
- If registration is pending for this source, follow the existing PR.
- Investigate any mismatched commit or failed request before retrying.
- If registration is needed and the requested version is on `main`, use that
  source directly. An `Unreleased` heading alone needs no new PR.
- For necessary source or version changes, use the PR loop in AGENTS.md.
  Repeat the source check after merging.

When reporting test coverage, distinguish the default CI run from a
[full run](../../../docs/src/en/project_guide.md#test-suite). An empty
workflow list means no matching run was found. For scheduled runs, inspect
the actual test steps because the workflow tolerates registry failures.
For macOS and Windows, verify that both shards completed on the same SHA.
Claim zero `Broken` results only for a successful `--full` run on the
intended source. Keep any missing evidence explicit.

## Register with release notes

When the user has authorized registration, post to **issue #229**. Registrator
is disabled for PR comments here. Prefer the GitHub connector. The CLI also
accepts a prepared comment file.

```sh
gh issue comment 229 --repo AtelierArith/RustCall.jl --body-file /tmp/rustcall-release-notes.md
```

Prepare the exact comment in a file or structured tool argument. Immediately
before posting, recheck remote `main`; if it moved, inspect the new commit and
confirm the intended version and notes still apply. Use this shape, replacing
the guidance with verified facts:

```markdown
@JuliaRegistrator register

Release notes:

## Breaking changes

RustCall.jl vX.Y.Z is a breaking minor release in the pre-1.0 series.

- Describe each incompatible change, who is affected, and the migration action.

## Added

- Describe the new capabilities.

## Fixed

- Describe the user-visible fixes.

See the [CHANGELOG](link-to-the-registered-source).
```

For a pre-1.0 minor release with breaking changes, explicitly name them under
`## Breaking changes`; “new features” or a changelog link alone is insufficient.
Do not infer every release's changes from a previous release's notes. For a
patch release, omit empty headings and describe the actual changes.

In particular, verify these contracts for the release being registered:

- The manifest schema and written-bindings format track the Julia package's
  `MAJOR.MINOR`. When that changes, name the old and new identifiers, explain
  that older-minor written bindings are rejected, and instruct users to
  regenerate them with `RustCall.write_bindings_to_file`. Editing a saved format
  marker is not a migration.
- Explain required extractor or Rust producer rebuilds and ABI-marker refusals
  when the release changes generated shims. Identify affected signatures;
  avoid claiming that all existing Rust libraries require rebuilding without
  evidence.
- The three published Rust crates have an **independent shared version**.
  Name their actual version and public API/ABI changes when relevant, rather
  than equating it with the Julia package's version.

## Verify the result

Read Registrator's response and follow its General PR. Verify that the version
and source commit match the intended release. Report actionable failures from
the actual check output; do not treat posting the comment as a completed release.

After General merges, confirm that TagBot creates the expected tag and GitHub
release for the registered source. This repository's TagBot responds to the
`JuliaTagBot` actor and supports manual dispatch; an ordinary user's issue
comment does not directly run its job. If TagBot fails or has not run, inspect
its workflow and logs before retrying. Do not create a competing manual tag or
move an existing release tag to hide a mismatch.

Keep the states distinct in reports: registration requested, registry PR pending,
registered, and GitHub tag/release published. Include the relevant URLs. If the
user asked only for the issue comment, report the comment and any observed
response; do not expand the task into workflow changes or unrelated publishing.

## Rust crate publication is separate

Check crates.io and the current status of `Publish Rust crates` when crate
publication matters to the requested release. A workflow file in the repository
does not prove that its workflow is enabled. Read
[PublishCrates.yml](../../../.github/workflows/PublishCrates.yml) and
[publish_rust_crates.sh](../../../scripts/publish_rust_crates.sh) when acting on
that publication path.

The dependency order is `rustcall_julia_core` → `rustcall_julia_macros_impl` →
`rustcall_julia_macros`. Follow AGENTS.md for versions, exact dependency pins,
lockfiles, dry runs, and the green-main publication gate. A dry run that cannot
check a crate because its sibling dependency is unpublished is not a pass for
that crate.

Report unpublished crates or a disabled workflow separately from Julia
registration. Respect any explicit “issue comment only” scope: do not enable a
workflow, dispatch publication, or upload crates as a side effect of that task.
