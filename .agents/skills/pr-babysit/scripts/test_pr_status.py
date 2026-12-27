"""Offline API fixtures for the read-only review pass."""

import json
import unittest
from unittest.mock import Mock

from pr_status import CODEX, collect


SHA = "a" * 40
OLD = "b" * 40
HEAD = {"headRefOid": SHA}


def summary(sha=SHA, status="completed", login=CODEX):
    state = json.dumps({"code_review": {"commit_sha": sha, "status": status}})
    return {"user": {"login": login}, "body": f"<!-- codex-review-state:v1 {state} -->"}


def run(conclusion="success", sha=SHA, job=123):
    return {
        "id": job, "head_sha": sha, "name": "CI", "details_url": None,
        "status": "completed" if conclusion else "in_progress",
        "conclusion": conclusion,
    }


def checks(*entries, total=None):
    return {"total_count": len(entries) if total is None else total, "check_runs": list(entries)}


def threads(*nodes, more=False, sha=SHA):
    pr = {"headRefOid": sha, "reviewThreads": {
        "pageInfo": {"hasNextPage": more}, "nodes": nodes,
    }}
    return {"data": {"repository": {"pullRequest": pr}}}


def statuses(*entries, total=None, sha=SHA):
    return {"sha": sha, "total_count": len(entries) if total is None else total,
            "statuses": [{"context": name, "state": state, "target_url": None}
                         for name, state in entries]}


def api(*, jobs=None, contexts=None, comments=None, reviews=None, pages=None, end=HEAD):
    return Mock(side_effect=[
        HEAD, [checks(run())] if jobs is None else jobs,
        [statuses()] if contexts is None else contexts,
        [[summary()]] if comments is None else comments,
        [[]] if reviews is None else reviews,
        [threads()] if pages is None else pages, end,
    ])


class ReviewPass(unittest.TestCase):
    def test_reads_all_pages_including_after_an_empty_filtered_page(self):
        open_thread = {"id": "T", "isResolved": False, "isOutdated": True}
        review = {"commit_id": SHA, "user": {"login": "reviewer"},
                  "body": "please fix", "state": "COMMENTED", "html_url": "url"}
        request = api(
            jobs=[checks(run(), total=2), checks(run("cancelled", job=456), total=2)],
            comments=[[summary(OLD)], [summary()]], reviews=[[], [review]],
            pages=[threads({"isResolved": True}, more=True), threads(open_thread)],
        )
        report = collect(7, request)
        self.assertEqual(report["phase"], "inspect")
        self.assertEqual(report["checks"], 2)
        self.assertEqual(report["blocked"][0]["conclusion"], "cancelled")
        self.assertEqual(report["unresolved_threads"], [open_thread])
        self.assertEqual(report["reviews"][0]["body"], "please fix")
        calls = [call.args for call in request.call_args_list]
        self.assertEqual(calls[0], calls[-1])
        self.assertIn(f"/commits/{SHA}/check-runs", calls[1][3])
        self.assertIn(f"/commits/{SHA}/status?", calls[2][3])
        for args in calls[1:-1]:
            self.assertEqual(args[:3], ("api", "--paginate", "--slurp"))
        self.assertIn("after: $endCursor", calls[-2][5])
        self.assertIn("pageInfo { hasNextPage endCursor }", calls[-2][5])

    def test_unfinished_or_unverified_review(self):
        for comments in ([], [summary(OLD)], [summary(status="running")],
                         [summary(login="someone")], [summary(), summary(status="running")]):
            with self.subTest(comments=comments):
                report = collect(7, api(comments=[comments]))
                self.assertEqual(report["phase"], "pending")

    def test_pending_checks_or_no_checks(self):
        for runs in ([], [run(), run(None, job=456)]):
            report = collect(7, api(jobs=[checks(*runs)]))
            self.assertEqual(report["phase"], "pending")

    def test_latest_documentation_status_is_independent_of_actions(self):
        for state in ("pending", "error", "failure", "success"):
            with self.subTest(state=state):
                report = collect(7, api(contexts=[
                    statuses(("other", "success"), total=2),
                    statuses(("documenter/deploy", state), total=2),
                ]))
                self.assertEqual(len(report["commit_statuses"]), 2)
                self.assertEqual(report["phase"], "pending" if state == "pending" else "inspect")
                self.assertEqual(bool(report["blocked"]), state in ("error", "failure"))
                self.assertEqual(bool(report["pending"]), state == "pending")
                for item in report["blocked"] + report["pending"]:
                    self.assertEqual(item["context"], "documenter/deploy")

    def test_discard_missing_duplicate_or_changing_check_pages(self):
        for jobs in ([], [checks(run(), total=2)],
                     [checks(run(), total=2), checks(run(), total=2)],
                     [checks(run(), total=3), checks(run(job=456), total=2)]):
            with self.subTest(jobs=jobs), self.assertRaises(ValueError):
                collect(7, api(jobs=jobs))

    def test_empty_or_incomplete_status_pages(self):
        self.assertEqual(collect(7, api(contexts=[statuses()]))["phase"], "inspect")
        for pages in ([], [statuses(sha=OLD)], [statuses(total=1)],
                      [statuses(("docs", "success"), ("docs", "failure"))]):
            with self.subTest(pages=pages), self.assertRaises(ValueError):
                collect(7, api(contexts=pages))

    def test_every_blocking_result_keeps_its_job_id_even_without_logs(self):
        for result in ("failure", "timed_out", "startup_failure", "action_required",
                       "cancelled", "stale", "unknown"):
            with self.subTest(result=result):
                report = collect(7, api(jobs=[checks(run(result))]))
                self.assertEqual(report["blocked"][0]["id"], 123)
                self.assertEqual(report["blocked"][0]["conclusion"], result)
        for result in ("success", "neutral", "skipped"):
            report = collect(7, api(jobs=[checks(run(result))]))
            self.assertEqual(report["blocked"], [])
            self.assertEqual(bool(report["skipped_or_neutral"]), result != "success")

    def test_discard_incomplete_or_mixed_snapshot(self):
        for kwargs in ({"end": {"headRefOid": OLD}}, {"pages": [threads(sha=OLD)]},
                       {"jobs": [checks(run(sha=OLD))]},
                       {"pages": [threads(more=True)]}, {"comments": []},
                       {"pages": [{"errors": ["partial results"]}]}):
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                collect(7, api(**kwargs))


if __name__ == "__main__":
    unittest.main()
