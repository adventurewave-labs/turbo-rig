import json
from pathlib import Path
import subprocess
import tempfile
import os
import unittest
from datetime import datetime, timedelta

ROOT = Path(__file__).resolve().parents[1]


class CLI(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.base = Path(work.name)
        self.env = dict(PATH=os.environ["PATH"], HOME=work.name, TMPDIR=work.name,
                        GIT_CONFIG_NOSYSTEM="1", RIG_HOME=str(self.base/"missing"), LANG="C.UTF-8")

    def cli(self, *args, rc=0):
        p = subprocess.run(["node", ROOT/"bin/turbo-rig.js", *args], env=self.env,
                           capture_output=True, cwd=self.base, text=True, timeout=120)
        self.assertEqual(p.returncode, rc, p.stderr + p.stdout)
        return p.stdout

    def test_diagnosis(self):
        checks = json.loads(self.cli("doctor", "--json", rc=1))
        self.assertGreater(checks["failures"], 0)
        self.assertIn("Kit files", [c["check"] for c in checks["checks"] if c["status"] == "fail"])
        self.assertNotIn(str(self.base), str(checks))

    def test_disposable(self):
        self.env.update(GIT_DIR="missing", RIG_STATE_DIR=str(self.base/"outside"))
        out = self.cli("demo", "--yes")
        self.assertIn("REVISE", out)
        self.assertIn("APPROVED", out)
        self.assertEqual(list(self.base.iterdir()), [])

    def test_history(self):
        log = self.base/"history"
        now = datetime.now()
        row = dict(ts=now.isoformat(), reviewer="<private>", gh_repo="private/project",
                   target="pr#42", result="GATE: REVISE — private", findings="private",
                   duration_ms=2500, cost_usd=0.01)
        rows = [row, dict(row, result="GATE: APPROVED", reviewer="claude", cost_usd=None),
                dict(row, ts=(now-timedelta(days=15)).isoformat(), result=None),
                dict(row, ts=(now+timedelta(days=1)).isoformat())]
        log.write_text("broken\n" + "\n".join(map(json.dumps, rows)))
        for flag in ("--html", "--json", "--share"):
            out = self.cli("wrapped", "--days", "7", "--log", log, flag)
            self.assertNotIn("private", out)
            self.assertNotIn("pr#42", out)
            if flag == "--json":
                data = json.loads(out)
                for key, count in dict(runs=2, approved=1, revise=1, invalid_or_future_lines=2,
                                       repeat_runs=1, projects=1, prs=1).items():
                    self.assertEqual(data[key], count)
                self.assertEqual(data["measured_runs"]["cost_usd"], 1)
                self.assertEqual(data["totals"]["duration_ms"], 5000)
            else:
                self.assertIn("<meter", out)
                self.assertNotIn("<script", out)
        report = json.loads(self.cli("wrapped", "--days", "30", "--json", "--log", log))
        self.assertEqual(report["unknown"], 1)
        self.assertEqual(report["runs"], 3)

    def test_no_evidence(self):
        self.cli("wrapped", rc=1)
        log = self.base/"history"
        log.touch()
        self.assertIn("No runs recorded", self.cli("wrapped", "--year", "2024", "--log", log))
        self.cli("wrapped", "--days", "7", "--year", "2024", rc=2)

    def test_replay(self):
        manifest = ROOT/"examples/release-manifest.json"
        saved = ROOT/"examples/observed.json"
        self.assertIn("release: published", self.cli("loop", manifest, "--replay", saved))
        payload = json.loads(saved.read_text())
        assets = payload["observation"]["release"]["assets"]
        assets.pop(next(iter(assets)))
        path = self.base/"missing.json"
        path.write_text(json.dumps(payload))
        self.assertIn("missing", self.cli("loop", manifest, "--replay", path, rc=1))


if __name__ == "__main__":
    unittest.main()
