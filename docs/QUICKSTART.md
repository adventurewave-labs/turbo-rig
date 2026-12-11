# Install Turbo Rig and review your first PR

You need Git, Bash, Python 3, Node.js with npm, curl, tar, and a SHA-256 tool on
macOS or Linux. Install the GitHub CLI and run `gh auth login` for the PR steps.
The example uses Codex as the builder and Claude Code as the independent reviewer.
Bring credentials for the harnesses you use.

## 1. Install the pinned kit

### Run the npm launcher

Use these commands once v0.6.1 appears on npm. To install from the GitHub
release while npm approval is pending, use the shell installer below.

```bash
npx --yes turbo-rig@0.6.1 --check
npx --yes turbo-rig@0.6.1 install
```

The [npm launcher](https://www.npmjs.com/package/turbo-rig?activeTab=versions) pins the
GitHub release. `--check` checks prerequisites and release availability.
The install command verifies the archive's SHA-256, then installs and
bootstraps the kit. See [release verification](../README.md#release-verification)
for the GitHub Actions receipt.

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
