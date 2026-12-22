# Install Turbo Rig and review your first PR

You need Git, Bash, Python 3.9+, Node.js with npm, curl, tar, and a SHA-256 tool on
macOS or Linux. Install the GitHub CLI and run `gh auth login` for the PR steps.
The example uses Codex as the builder and Claude Code as the independent reviewer.
Bring credentials for the harnesses you use.

## Try the Holiday Edition from this checkout

Run these from the repository root with Git 2.28+, Bash, Python 3.9+ and Node.js.
The demo needs no login. Doctor lists any setup still needed for real work.

```bash
node bin/turbo-rig.js demo --yes
node bin/turbo-rig.js doctor
node bin/turbo-rig.js wrapped --days 7
node bin/turbo-rig.js wrapped --html > wrapped.html
node bin/turbo-rig.js loop examples/release-manifest.json --replay examples/observed.json
```

## 1. Install the pinned kit

The shell example installs the previous stable kit. For the four new commands use this checkout until v0.7.0 ships. Use a fresh directory and keep existing state intact.

### Inspect the shell installer first

Download and inspect the installer before running it. It downloads the tagged
archive, checks the published SHA-256, and installs into `~/turbo-rig`.
Bootstrap installs missing Claude Code and Codex CLIs and creates the Rig config
directory. Use a fresh directory if you already have a checkout or installation.

```bash
rig_installer="$(mktemp)"
curl -fsSL https://raw.githubusercontent.com/adventurewave-labs/turbo-rig/v0.6.1/install.sh -o "$rig_installer"
less "$rig_installer"
RIG_VERSION=v0.6.1 bash "$rig_installer" --check
RIG_VERSION=v0.6.1 bash "$rig_installer"
rm -f "$rig_installer"
```

Use `RIG_HOME=/path/to/rig` on the install command for a different location and
adjust the paths below. Optional Git and harness wiring is available through
`~/turbo-rig/scripts/bootstrap.sh --wire`.

### Run the npm launcher

Use these commands once v0.7.0 appears on npm. To install from the GitHub
release after it ships, update both version pins in the shell example above.

```bash
npx --yes turbo-rig@0.7.0 --check
npx --yes turbo-rig@0.7.0 install
```

The [npm launcher](https://www.npmjs.com/package/turbo-rig?activeTab=versions) pins the
GitHub release. `--check` checks prerequisites and release availability.
The install command verifies the archive's SHA-256, then installs and
bootstraps the kit. See [release verification](../README.md#release-verification)
for the GitHub Actions receipt.

## 2. Configure your reviewer

```bash
rig="$HOME/turbo-rig"
bash "$rig/scripts/roster.sh" set --workhorse "Codex" --frontier "Claude Code" --reserve "Gemini CLI"
bash "$rig/scripts/review.sh" --selftest
claude auth login
```

The self-test runs offline. A real review uses the credentials for the
selected reviewer. If you already signed in, use `claude auth status` to confirm.
The reserve is a roster entry for a possible fallback. This example selects
Claude explicitly and requires only the builder and reviewer accounts.

## 3. Run the first review

In a GitHub repository you control with a local `main` branch, start from an
up-to-date checkout and create an isolated worktree.

```bash
git switch main
git pull --ff-only
worktree="$(bash "$rig/scripts/wt.sh" rig-first-review main)"
cd "$worktree"
```

Ask Codex to make a small documentation change in the worktree, inspect the
change, and commit it. Then run the gate against the committed diff.

```bash
bash "$rig/scripts/review.sh" --base main --builder-family openai --reviewer claude
```

Use the actual builder's family. A REVISE or missing verdict means fix the
reported issue and run the gate again. Once the gate approves, publish the branch
and open the PR.

```bash
git push -u origin rig-first-review
gh pr create --base main --fill
```

For a head-pinned GitHub receipt, run the gate against your new PR number.

```bash
bash "$rig/scripts/review.sh" --pr 123 --builder-family openai --reviewer claude
```

A human checks the current PR, its checks and the verdict before merging. See
[post-merge QA](../runbooks/qa-handoff.md) to add repository-specific checks.

## Holiday commands

Use `node bin/turbo-rig.js` from the kit root, or `turbo-rig` after installing the
matching launcher. Each command accepts `--help`.

- **Doctor** checks the installation at `RIG_HOME` or the default home and can
  inspect a checkout. Run `doctor --json` for machine-readable results or
  `doctor --ledger /path/to/ledger` to check the local origin/main reference.
  Missing prerequisites or an unset roster return 1. Optional checks include
  wiring and encrypted storage. Sign-in, network access and a working reviewer
  require a separate real review. Backend detection alone cannot prove a write.
- **Demo** makes a temporary Git project with a deterministic check, walks
  through REVISE and APPROVED, checks the receipts and discards the project.
  Use `demo --yes` in CI. No model is called and no PR is created.
- **Wrapped** summarizes the current local calendar year by default. Use
  `wrapped --year 2026`, `--days 7` or `--days 30`. The default log is
  `$RIG_STATE_DIR/gate-log.jsonl` or `~/.local/state/turbo-rig/gate-log.jsonl`.
  Use `--log FILE` to choose another. An unreadable log returns 1. The demo
  discards its receipts, so try this after real reviews. Only records with
  GitHub attribution count toward projects and repeat PR runs. Repeats include
  unresolved PRs. Usage is per measured run, with missing observations excluded
  and cost shown as an API-equivalent estimate. Use `--json` for aggregates or
  `--share > wrapped.html` for an offline copy. Both omit paths, names of
  repositories, PR identifiers, raw findings and diffs. Inspect dates, activity
  and estimates before sharing. Nothing is uploaded.
- **Turbo Loop** compares the manifest with GitHub via authenticated, read-only
  `gh api` requests. Run `loop examples/release-manifest.json --json > observed.json`
  to check the historical v0.6.1 example live. Supply `--replay observed.json`
  to recompute the result offline from that snapshot. A replay depends on the
  integrity and age of its input. Use your own repository ID, merged PR numbers,
  full revision, tag, asset names and expected SHA-256 digests for a new release.
  A mismatch returns 1. Input or observation failures return 2. GitHub metadata
  cannot establish functional readiness, package registry availability or
  authorization to publish. Keep independent review and installation tests.

Merge QA now reports **INCOMPLETE** for missing gate records or missing or
partial live evidence. Inspect the report even when the process exits zero.
Only flagged problems count toward the existing nonzero findings exit status.
