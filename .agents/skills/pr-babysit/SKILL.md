---
name: pr-babysit
description: "Check a RustCall.jl pull request through CI and Codex review. Collect feedback for one commit, verify findings, batch fixes and track replies through merge."
---

# PR babysitting

Follow the pull request loop in [AGENTS.md](../../../AGENTS.md). Work on the
PR branch. Publish changes or merge only within the user's authorized scope.
One pass collects evidence for one commit. Repeat while monitoring is requested.

## Collect a consistent snapshot

From the repository root, use the PR number supplied by the user or get the
current branch's number. Run the read-only helper with Python 3 and an
authenticated GitHub CLI.

```bash
PR=${PR:-$(gh pr view --json number --jq .number)}
python3 .agents/skills/pr-babysit/scripts/pr_status.py "$PR"
```

[pr_status.py](scripts/pr_status.py) records the full head SHA and reads all
pages of check runs, commit statuses, review summaries, top-level reviews
and open threads. The `documenter/deploy` commit status reports the
preview deployment separately from the documentation build.
It verifies the head again before printing the report. It never pushes,
comments, changes a thread or approves a merge.

- A nonzero exit invalidates the pass. Discard partial results. Retry the
  failed lookup before making changes.
- `pending` means no checks, an unfinished check or commit status, or no completed Codex summary
  for that exact SHA. A receipt or older review is insufficient. Wait without
  editing or pushing. If the summary format changed, inspect the review
  records and the bot's status on GitHub.
- `inspect` means collection finished. Check `blocked`, `unresolved_threads`,
  `reviews` and the Codex summary before deciding what to do. Inspect
  `skipped_or_neutral` for any missing test coverage. Read the thread
  history at each first comment's URL, including outdated unresolved threads.
  Check older review bodies for outstanding requests and recent PR comments
  for instructions. A count of zero P2 findings alone proves nothing.

Repeat the lookup after collecting logs and before changing code or merging.
Require the same SHA and completed checks and review. If the head moved,
restart the pass for the new commit. Report meaningful progress and blockers.

## Verify the findings

For a blocked commit status, inspect its `context` and `target_url`.
For a blocked Actions check, use its job ID and details URL. A cancelled
or failed check still needs a disposition even if no log is available.

```bash
log=$(mktemp)
gh run view --job "$JOB_ID" --log > "$log"
rg -n -e "Test Failed|Error During|ERROR:|error\[" "$log" | head
```

Reproduce locally when possible. For platform-specific failures, record what
the failing job shows and what the next CI run must verify. For each review
finding, including P2, inspect the cited code, callers and tests. Record the
evidence, proposed fix, regression test and thread ID. If a defect recurs,
check the underlying assumption before making another change.

## Finish the round

1. Add a regression test for each confirmed defect. Use one commit per
   logical fix, running the required checks in AGENTS.md. Push the round's
   commits together. Request `@codex review` immediately on every push.
2. Reply on each fixed thread with the short fixing SHA and named test.
   Use the first comment's `databaseId` for the reply and the thread's `id`
   to resolve. Resolve only after a successful reply, and only for changes
   you actually made.
3. For a disputed finding, explain the evidence and leave the thread open.
   Respond to actionable top-level reviews on the PR. Avoid a push solely to
   trigger another review. Follow the scope decision rule in AGENTS.md for
   a class of findings owned by a tech-debt issue.

```bash
gh api --method POST "repos/AtelierArith/RustCall.jl/pulls/$PR/comments/$COMMENT_ID/replies" \
  -f body="Fixed in $FIX_SHA. Covered by $TEST_NAME." &&
gh api graphql -f query='mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{isResolved}}}' \
  -f id="$THREAD_ID"
```

Collect a fresh snapshot after every push. If the same job fails twice with
the same error after a fix, report the cause and evidence before another retry.
Complete the PR only with green checks, verified dispositions and zero open
threads. For an authorized squash merge, use the subject format from AGENTS.md
and `--match-head-commit` with the verified SHA. Confirm the merged state and
report the result, remaining checks and any deferred items.
