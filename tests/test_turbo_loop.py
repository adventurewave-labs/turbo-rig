import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


MODULE = Path(__file__).resolve().parents[1] / "scripts" / "turbo-loop.py"
SPEC = importlib.util.spec_from_file_location("turbo_loop", MODULE)
loop = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(loop)

SHA = "a" * 40
PARENT = "b" * 40
TAG = "c" * 40
ASSET = "sha256:" + "1" * 64
REPO = "repos/example/release"
REF = f"{REPO}/git/ref/tags/v1.0.0"
ASSET_PAGE = f"{REPO}/releases/42/assets?per_page=100&page="


def manifest():
    return loop.parse_manifest({
        "schema_version": 1, "run_id": "pilot",
        "repository": {"id": "123", "location": "example/release"},
        "candidate": {"revision": SHA, "version": "v1.0.0"},
        "required_changes": {"bootstrap": "1", "prepare release": "2"},
        "required_assets": {"package.zip": ASSET},
    })


def responses():
    def pull(number, revision):
        return {
            "number": number, "merged": True, "state": "closed",
            "head": {"sha": "e" * 40}, "merge_commit_sha": revision,
            "base": {"repo": {"id": 123}},
        }

    return {
        REPO: {"id": 123},
        f"{REPO}/pulls/1": pull(1, PARENT),
        f"{REPO}/pulls/2": pull(2, SHA),
        f"{REPO}/compare/{PARENT}...{SHA}": {
            "status": "ahead", "behind_by": 0,
            "base_commit": {"sha": PARENT}, "merge_base_commit": {"sha": PARENT},
        },
        REF: {"ref": "refs/tags/v1.0.0", "object": {"type": "tag", "sha": TAG}},
        f"{REPO}/git/tags/{TAG}": {"sha": TAG, "object": {"type": "commit", "sha": SHA}},
        f"{REPO}/releases/tags/v1.0.0": {
            "id": 42, "tag_name": "v1.0.0", "draft": False,
            "published_at": "2026-11-26T00:00:00Z",
        },
        ASSET_PAGE + "1": [{"name": "package.zip", "state": "uploaded", "digest": ASSET}],
    }


class ObservationTests(unittest.TestCase):
    def test_github_projects_multi_pr_release(self):
        plan = manifest()
        observed = loop.github_observe(plan, responses().__getitem__)
        result = loop.project(plan, observed)
        self.assertEqual(result["changes"]["bootstrap"]["state"], "included")
        self.assertEqual(result["changes"]["prepare release"]["state"], "included")
        self.assertTrue(result["observations_match"])
        self.assertEqual(set(result["proof"].values()), {"not_evaluated"})

    def test_moved_tag_and_bad_asset(self):
        facts = responses()
        facts[REF]["object"] = {"type": "commit", "sha": PARENT}
        facts[ASSET_PAGE + "1"][0]["digest"] = "sha256:" + "2" * 64
        result = loop.project(manifest(), loop.github_observe(manifest(), facts.__getitem__))
        self.assertFalse(result["observations_match"])
        self.assertEqual(result["tag"], "revision_mismatch")
        self.assertEqual(result["assets"], {"package.zip": "digest_mismatch"})

    def test_tag_moves_during_observation(self):
        facts = responses()

        def get(path):
            received = copy.deepcopy(facts[path])
            if path == REF:
                facts[REF]["object"] = {"type": "commit", "sha": PARENT}
            return received

        with self.assertRaisesRegex(ValueError, "changed during"):
            loop.github_observe(manifest(), get)

    def test_annotated_tag_chain_and_cycle(self):
        facts = responses()
        inner = "d" * 40
        facts[f"{REPO}/git/tags/{TAG}"]["object"] = {"type": "tag", "sha": inner}
        facts[f"{REPO}/git/tags/{inner}"] = {"sha": inner, "object": {"type": "commit", "sha": SHA}}
        self.assertEqual(loop.github_tag(facts.__getitem__, REPO, "v1.0.0"), SHA)
        facts[f"{REPO}/git/tags/{inner}"]["object"] = {"type": "tag", "sha": TAG}
        with self.assertRaisesRegex(ValueError, "cyclic"):
            loop.github_tag(facts.__getitem__, REPO, "v1.0.0")

    def test_open_pr_and_unrelated_merge(self):
        facts = responses()
        facts[f"{REPO}/pulls/2"].update(merged=False, state="open")
        facts[f"{REPO}/compare/{PARENT}...{SHA}"]["status"] = "diverged"
        result = loop.project(manifest(), loop.github_observe(manifest(), facts.__getitem__))
        self.assertEqual(result["changes"]["bootstrap"]["state"], "outside_candidate")
        self.assertEqual(result["changes"]["prepare release"]["state"], "open")
        self.assertFalse(result["observations_match"])

    def test_malformed_and_inconsistent_observation(self):
        plan = manifest()
        data = loop.github_observe(plan, responses().__getitem__)
        data["changes"]["1"]["state"] = "open"
        with self.assertRaisesRegex(ValueError, "unmerged"):
            loop.parse_observation(data)
        data["changes"]["1"]["state"] = "merged"
        data["repository_id"] = "999"
        with self.assertRaisesRegex(ValueError, "different repository"):
            loop.project(plan, loop.parse_observation(data))
        data["repository_id"] = "123"
        data["candidate_revision"] = PARENT
        with self.assertRaisesRegex(ValueError, "different candidate"):
            loop.project(plan, loop.parse_observation(data))

    def test_missing_change_and_unavailable_asset_digest(self):
        plan = manifest()
        data = loop.github_observe(plan, responses().__getitem__)
        del data["changes"]["2"]
        data["release"]["assets"]["package.zip"]["digest"] = None
        result = loop.project(plan, loop.parse_observation(data))
        self.assertEqual(result["changes"]["prepare release"]["state"], "not_observed")
        self.assertEqual(result["assets"], {"package.zip": "digest_unknown"})
        self.assertFalse(result["observations_match"])
        data["release"]["assets"]["package.zip"]["uploaded"] = False
        self.assertEqual(loop.project(plan, data)["assets"], {"package.zip": "missing"})

    def test_github_read_uses_only_get_and_sanitizes_failure(self):
        with patch.object(loop.subprocess, "run") as run:
            path = f"{REPO}/pulls/1"
            run.return_value = subprocess.CompletedProcess(
                [], 0, 'HTTP/2.0 200 OK\n\n{"test": 1}', ""
            )
            self.assertEqual(loop.github_get(path), {"test": 1})
            run.assert_called_once_with(
                ["gh", "api", "--hostname", "github.com", "--method", "GET", "--include", path],
                capture_output=True, text=True, timeout=30, check=False,
            )
            run.return_value = subprocess.CompletedProcess([], 1, "", "sensitive provider detail")
            with self.assertRaisesRegex(ValueError, "GitHub read failed") as error:
                loop.github_get(path)
            self.assertNotIn("provider detail", str(error.exception))
            run.return_value = subprocess.CompletedProcess([], 1, "HTTP/2.0 404 Not Found\n\n{}", "")
            with self.assertRaises(loop.GitHubNotFound):
                loop.github_get(path)

    def test_partial_release_preserves_observed_pr_state(self):
        facts = responses()
        facts[f"{REPO}/pulls/2"].update(merged=False, state="open")

        def get(path):
            if path in (REF, f"{REPO}/releases/tags/v1.0.0"):
                raise loop.GitHubNotFound()
            return facts[path]

        result = loop.project(manifest(), loop.github_observe(manifest(), get))
        self.assertEqual(result["changes"]["bootstrap"]["state"], "included")
        self.assertEqual(result["changes"]["prepare release"]["state"], "open")
        self.assertEqual(result["tag"], "not_observed")
        self.assertEqual(result["publication"], "not_observed")
        self.assertFalse(result["observations_match"])

    def test_assets_on_later_page_are_observed(self):
        facts = responses()
        facts[ASSET_PAGE + "2"] = facts[ASSET_PAGE + "1"]
        facts[ASSET_PAGE + "1"] = [
            {"name": f"extra-{i}", "state": "uploaded", "digest": ASSET}
            for i in range(100)
        ]
        result = loop.project(manifest(), loop.github_observe(manifest(), facts.__getitem__))
        self.assertEqual(result["assets"], {"package.zip": "match"})

    def test_wrong_provider_repository_aborts(self):
        facts = {REPO: {"id": 234}}
        with self.assertRaisesRegex(ValueError, "repository ID does not match"):
            loop.github_observe(manifest(), facts.__getitem__)

    def test_offline_replay_with_opaque_identifiers_and_forged_projection(self):
        plan = manifest()
        plan["repository"] = {"id": "project:9", "location": "local"}
        plan["candidate"]["revision"] = "snapshot:abc"
        plan["required_changes"] = {"feature": "change-22"}
        facts = {
            "schema_version": 1, "origin": "standalone", "observed_at": "2026-11-26T18:00:00Z",
            "repository_id": "project:9", "candidate_revision": "snapshot:abc",
            "tag_revision": "snapshot:abc",
            "changes": {"change-22": {
                "state": "merged", "head_revision": "head:def",
                "merge_revision": "merge:xyz", "included": True,
            }},
            "release": {
                "id": "release:1", "version": "v1.0.0", "published": False,
                "assets": {"package.zip": {"uploaded": True, "digest": ASSET}},
            },
        }
        saved = {
            "schema_version": 1, "mode": "live", "manifest": plan, "observation": facts,
            "result": {"observations_match": True, "proof": {"integrated_uat": "approved"}},
        }
        with tempfile.TemporaryDirectory() as directory:
            plan_path = Path(directory) / "manifest.json"
            report_path = Path(directory) / "observation.json"
            plan_path.write_text(json.dumps(plan), encoding="utf-8")
            report_path.write_text(json.dumps(saved), encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out), patch.object(loop, "github_observe") as live:
                code = loop.main([str(plan_path), "--replay", str(report_path), "--json"])
            live.assert_not_called()
            self.assertEqual(code, 1)
            replay = json.loads(out.getvalue())
            self.assertEqual(replay["mode"], "replay")
            self.assertEqual(replay["observation"]["origin"], "standalone")
            self.assertEqual(replay["result"]["publication"], "unpublished")
            self.assertEqual(replay["result"]["proof"]["integrated_uat"], "not_evaluated")

    def test_duplicate_work_field_and_invalid_input_exit(self):
        with tempfile.TemporaryDirectory() as directory:
            plan = Path(directory) / "manifest.json"
            plan.write_text('{"required_changes":{"item":"1","item":"2"}}', encoding="utf-8")
            with contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertEqual(loop.main([str(plan), "--json"]), 2)
            self.assertIn("duplicate JSON field", err.getvalue())


if __name__ == "__main__":
    unittest.main()
