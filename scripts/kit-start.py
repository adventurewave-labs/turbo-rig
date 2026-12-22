"""Portable diagnostics and an offline exercise of the installed review gate."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def doctor(args):
    checks = []

    def record(label, ok, hint, required=True):
        state = "ok" if ok else "fail" if required else "optional"
        checks.append(dict(check=label, status=state, hint="" if ok else hint))

    def succeeds(*cmd):
        try:
            return subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  stdin=subprocess.DEVNULL, timeout=8).returncode == 0
        except (OSError, subprocess.TimeoutExpired):
            return False

    for tool in ("bash", "git", "node", "npm", "curl", "tar"):
        record(tool, shutil.which(tool), "Install " + tool + " and check PATH.")
    record("Python 3.9+", sys.version_info >= (3, 9), "Update Python.")
    record("SHA-256", shutil.which("shasum") or shutil.which("sha256sum"), "Install shasum or sha256sum.")
    record("Git identity", all(succeeds("git", "var", name) for name in
                               ["GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"]), "Configure Git name and email.")
    record("GitHub CLI", shutil.which("gh"), "Install gh for PRs and live Loop checks.", False)
    home = Path.home()
    target = Path(os.environ.get("RIG_HOME") or home / "turbo-rig").expanduser().resolve()
    if "RIG_HOME" not in os.environ and not (target / "KIT-VERSION").is_file():
        # Running the launcher from a checkout is supported too.
        if "node_modules" not in ROOT.parts:
            target = ROOT
    record("Kit files", all((target / p).is_file() for p in
                            ("scripts/review.sh", "scripts/bootstrap.sh", "AGENTS.md", "KIT-VERSION")),
           "Install the kit or set RIG_HOME.")
    record("Bash parses merge QA", succeeds("bash", "-n", str(target / "scripts/merge-qa.sh")),
           "Use Bash 3.2 or newer and verify your kit.")
    for cli in ("claude", "codex"):
        record(cli, shutil.which(cli), "Install the CLI or configure a custom lane.", False)

    def read(path):
        try:
            return path.read_text(encoding="utf8")
        except (OSError, UnicodeError):
            return ""

    constitution = read(target / "AGENTS.md")
    record("Roster configured", all("roster:" + slot + " -->" in constitution and
                                   "roster:" + slot + " unset" not in constitution
                                   for slot in ("workhorse", "frontier", "reserve")),
           "Run scripts/roster.sh set with distinct builder and reviewer families.")
    for cli, filename in (("claude", "CLAUDE.md"), ("codex", "AGENTS.md")):
        pointer = home / ("." + cli) / filename
        record(cli + " wiring", str(target / "AGENTS.md") in read(pointer),
               "Inspect existing instructions and run scripts/bootstrap.sh --wire if needed.", False)
    # Do not call auth or access credentials. Authentication requires a real review.
    record("Reviewer sign-in", False, "Unverified offline. Check your selected reviewer's auth status.", False)
    # Only run the bundled probe. RIG_HOME can point at an untrusted checkout.
    backend = "unknown"
    try:
        probe = subprocess.run(["bash", str(ROOT / "scripts/secret.sh"), "backend"],
                               capture_output=True, text=True, timeout=8, check=True)
        if probe.stdout.strip() in ("keychain", "libsecret", "age", "file"):
            backend = probe.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    record("Local storage detected by launcher (" + backend + ")", backend in ("age", "libsecret", "keychain"),
           "Install age or use an OS store. New plaintext writes are disabled.", False)
    record("Handoff ledger", args.ledger and succeeds("git", "-C", args.ledger, "rev-parse", "--verify",
                                                     "refs/remotes/origin/main^{commit}"),
           "Optional. Supply --ledger PATH to check the local origin/main ref.", False)
    errors = sum(row["status"] == "fail" for row in checks)
    if args.json:
        print(json.dumps({"checks": checks, "failures": errors}, indent=2))
    else:
        print("Turbo Rig Doctor   /   offline checks")
        for row in checks:
            print("  {:8}  {}  {}".format(row["status"].upper(), row["check"], row["hint"]).rstrip())
        print(f"\n{errors} required checks failed. Run demo without signing in.")
    return int(bool(errors))


def demo(args):
    with tempfile.TemporaryDirectory(prefix="rig-demo-") as folder:
        base = Path(folder).resolve()
        repo = base / "project"
        identity = {"GIT_" + role + "_" + field: value
                    for role in ("AUTHOR", "COMMITTER")
                    for field, value in (("NAME", "Demo"), ("EMAIL", "demo@example.invalid"))}
        env = dict(identity, HOME=str(base), TMPDIR=str(base), PATH=os.environ["PATH"],
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                   GIT_TERMINAL_PROMPT="0", RIG_STATE_DIR=str(base / "state"))

        def run(cwd, *cmd, expected=0):
            child = subprocess.run(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                   capture_output=True, text=True, timeout=60)
            if child.returncode != expected:
                raise RuntimeError(f"{cmd[0]} exited {child.returncode}, expected {expected}. Run doctor.")
            return child.stdout.strip()

        def pause():
            if sys.stdin.isatty() and not args.yes:
                input("Press Enter to continue… ")

        print("Turbo Rig Demo   /   offline, deterministic, disposable")
        run(base, "git", "init", "-q", "-b", "main", str(repo))
        (repo / "AGENTS.md").write_text(
            "# Demo\n## Gate checks\n- grep -qx ready status.txt\n"
            "## Review lane\n- deterministic\n- Guards: checks/\n")
        (repo / "status.txt").write_text("pending\n")
        run(repo, "git", "add", "AGENTS.md", "status.txt")
        run(repo, "git", "commit", "-qm", "Define acceptance")
        wt = Path(run(repo, "bash", str(ROOT / "scripts/wt.sh"), "first-review", "main"))
        if wt.resolve() != repo / ".worktrees/first-review":
            raise RuntimeError("Unexpected demo worktree")
        print("1  Created a worktree. The base requires status.txt to contain ready.")
        for step, value, verdict, rc in [(2, "almost", "REVISE", 1), (3, "ready", "APPROVED", 0)]:
            pause()
            (wt / "status.txt").write_text(value + "\n")
            run(wt, "git", "commit", "-qam", "Set status to " + value)
            # An unexpected model dispatch can only fail. No provider receives data.
            out = run(wt, "bash", str(ROOT / "scripts/review.sh"), "--base", "main",
                      "--builder-family", "openai", "--reviewer-family", "anthropic",
                      "--reviewer-cmd", "exit 1", expected=rc)
            if "GATE: " + verdict not in out:
                raise RuntimeError("Expected gate verdict missing")
            print(f"{step}  status.txt = {value!r}   →   {verdict}")
        rows = [json.loads(line) for line in (base / "state/gate-log.jsonl").read_text().splitlines()]
        if [r["reviewer"] for r in rows] != ["check", "deterministic"]:
            raise RuntimeError("Unexpected gate receipts")
        print("4  Gate receipts   /   2 attempts · 1 failed · 1 passed · 0 model calls")
        print("No PR or merge. Demo history is discarded. Try doctor before a real review.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(prog="turbo-rig")
    commands = parser.add_subparsers(required=True)
    check = commands.add_parser("doctor", help="Inspect local setup without signing in")
    check.add_argument("--json", action="store_true")
    check.add_argument("--ledger", help="Local path to a separate handoff ledger")
    check.set_defaults(action=doctor)
    sample = commands.add_parser("demo", help="Try a review offline")
    sample.add_argument("-y", "--yes", action="store_true", help="Skip pauses")
    sample.set_defaults(action=demo)
    options = parser.parse_args()
    try:
        sys.exit(options.action(options))
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired, EOFError) as exc:
        sys.exit("Turbo Rig: " + str(exc))
