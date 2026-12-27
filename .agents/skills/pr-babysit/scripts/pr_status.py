"""Collect one read-only review pass for a RustCall.jl pull request."""

import argparse
import json
import re
import subprocess
import sys


REPO = "AtelierArith/RustCall.jl"
CODEX = "chatgpt-codex-connector[bot]"
THREADS = """
query($number: Int!, $endCursor: String) {
  repository(owner: "AtelierArith", name: "RustCall.jl") {
    pullRequest(number: $number) {
      headRefOid
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved isOutdated path line
          comments(first: 1) { nodes { databaseId url body } }
        }
      }
    }
  }
}"""


def gh(*args):
    return json.loads(subprocess.check_output(["gh", *args]))


def codex_status(comments, sha):
    """A receipt or an older review cannot finish the current round."""
    states = []
    for comment in comments:
        if comment["user"]["login"] != CODEX:
            continue
        match = re.search(r"<!-- codex-review-state:v1 (.+?) -->", comment["body"])
        if match:
            review = json.loads(match[1])["code_review"]
            if review["commit_sha"] == sha:
                states.append(review)
    # Conflicting results need inspection, even if one says completed.
    return states[0] if len(states) == 1 else None


def collect(number, request=gh):
    def head():
        return request("pr", "view", str(number), "--repo", REPO,
                       "--json", "headRefOid")["headRefOid"]

    def pages(endpoint, *args):
        result = request("api", "--paginate", "--slurp", endpoint, *args)
        if not result:
            raise ValueError(f"no response pages for {endpoint}")
        return result

    sha = head()
    root = f"repos/{REPO}"
    check_pages = pages(f"{root}/commits/{sha}/check-runs?per_page=100")
    runs = [run for page in check_pages for run in page["check_runs"]]
    # A workflow can add jobs while the commit remains unchanged. A duplicate
    # at the page boundary can hide a failed job even if the count is right.
    if any(page["total_count"] != len(runs) for page in check_pages):
        raise ValueError("incomplete check runs")
    if len({run["id"] for run in runs}) != len(runs):
        raise ValueError("duplicate check run")
    # Documenter posts documenter/deploy through the commit status API,
    # separately from its Actions check. Use the latest state per context.
    status_pages = pages(f"{root}/commits/{sha}/status?per_page=100")
    statuses = [{key: entry[key] for key in ("context", "state", "target_url")}
                for page in status_pages for entry in page["statuses"]]
    if any(page["sha"] != sha or page["total_count"] != len(statuses)
           for page in status_pages):
        raise ValueError("incomplete or mixed commit statuses")
    if len({s["context"] for s in statuses}) != len(statuses):
        raise ValueError("duplicate commit status context")
    comments = [item for page in pages(f"{root}/issues/{number}/comments?per_page=100")
                for item in page]
    reviews = [item for page in pages(f"{root}/pulls/{number}/reviews?per_page=100")
               for item in page]

    unresolved = []
    for page in pages("graphql", "-f", f"query={THREADS}", "-F", f"number={number}"):
        if page.get("errors"):
            raise ValueError("incomplete GraphQL response")
        pr = page["data"]["repository"]["pullRequest"]
        if pr["headRefOid"] != sha:
            raise ValueError("head changed during thread collection")
        threads = pr["reviewThreads"]
        unresolved.extend(t for t in threads["nodes"] if not t["isResolved"])
    if threads["pageInfo"]["hasNextPage"]:
        raise ValueError("incomplete thread pagination")
    if head() != sha or any(run["head_sha"] != sha for run in runs):
        raise ValueError("head changed during collection")

    codex = codex_status(comments, sha)
    pending = []
    blocked = []
    skipped_or_neutral = []
    for run in runs:
        if run["status"] != "completed":
            bucket = pending
        elif run["conclusion"] in ("neutral", "skipped"):
            bucket = skipped_or_neutral
        elif run["conclusion"] != "success":
            bucket = blocked
        else:
            continue
        bucket.append({key: run[key] for key in
                       ("id", "name", "status", "conclusion", "details_url")})
    # GitHub reports an empty set of contexts as pending. Only an actual
    # status can delay or block the review pass.
    for status in statuses:
        if status["state"] == "pending":
            pending.append(status)
        elif status["state"] != "success":
            blocked.append(status)
    finished = runs and not pending and codex and codex["status"] == "completed"
    return {
        "pr": number, "head": sha, "phase": "inspect" if finished else "pending",
        "codex": codex, "checks": len(runs), "commit_statuses": statuses,
        "pending": pending, "blocked": blocked, "skipped_or_neutral": skipped_or_neutral,
        "unresolved_threads": unresolved,
        "reviews": [{
            "commit": r["commit_id"], "author": r["user"]["login"],
            "state": r["state"], "body": r["body"], "url": r["html_url"],
        } for r in reviews if r["body"] or r["state"] == "CHANGES_REQUESTED"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pr", type=int)
    args = parser.parse_args()
    try:
        report = collect(args.pr)
    except (OSError, subprocess.CalledProcessError, KeyError, TypeError, ValueError) as exc:
        sys.exit(f"Pending. Discard this pass. {exc}")
    print(json.dumps(report, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
