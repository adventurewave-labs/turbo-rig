# Turbo Rig in GitHub Codespaces

## Set up the builder and reviewer

[Open the Codespaces creation options](https://codespaces.new/adventurewave-labs/turbo-rig)
and choose **Turbo Rig — Codex workspace-write** under **Dev container
configuration**. You can also launch that configuration from a machine signed
in to GitHub CLI.

```bash
gh codespace create --repo adventurewave-labs/turbo-rig --branch main \
  --devcontainer-path .devcontainer/codex-workspace/devcontainer.json --web
```

This configuration relaxes the development container's outer seccomp and
AppArmor profiles so Codex can create its own bubblewrap sandbox. Use it for
a dedicated development Codespace and run Codex with `workspace-write`.
The standard **Turbo Rig — execution plane** configuration retains the
default container profiles. It can run the Claude gate and handoff scripts.

Wait for `SELFTEST PASS` in the setup log. Startup installs the agent CLIs
and configures the Rig instructions. The offline self-test verifies the gate
with fixtures. Live review needs a signed-in reviewer.

For this walkthrough, sign in to **both** tools in the Codespace terminal.
Codex builds the change and Claude Code independently reviews it.

```bash
codex login
claude auth login
codex login status
claude auth status
```

If either tool is already signed in, its status command is enough. If the
Codex browser callback fails, enable device-code login in ChatGPT and use
`codex login --device-auth`. [Codex sign-in guide](https://learn.chatgpt.com/docs/auth#login-on-headless-devices)

In the kit checkout, set `rig` before changing directories. Run the self-test
again if you missed the setup output.

```bash
rig="$(git rev-parse --show-toplevel)"
bash "$rig/scripts/review.sh" --selftest
```

If Codex reports that the gate is missing, verify the path with the self-test
above and start a new Codex session in the project worktree. Run the gate
explicitly from your terminal when the change is ready for review.

Check that the Codex sandbox can start from the kit terminal.

```bash
codex sandbox -c 'sandbox_mode="workspace-write"' -- /usr/bin/true
```

The command succeeds silently. If it reports that bubblewrap lacks
permission to create a namespace, create a new Codespace with the
**Turbo Rig — Codex workspace-write** configuration.

## Gate a change before opening a PR

In a project checkout you can push to, create a worktree from an up-to-date
`main` and launch Codex. Use a different worktree name for each task.

```bash
cd /path/to/project
git switch main
git pull --ff-only
worktree="$(bash "$rig/scripts/wt.sh" rig-first-review main)"
cd "$worktree"
codex --sandbox workspace-write
```

Ask Codex to make a small change, then inspect and commit it. From the worktree
in your regular terminal, run the gate against the committed diff.

```bash
bash "$rig/scripts/review.sh" --base main --builder-family openai --reviewer claude
```

Proceed only on `VERDICT: APPROVED`. Fix any findings, commit the fix and rerun
the gate. An empty diff means there is no committed change to review.

### Open the PR and post the verdict

The default Codespaces GitHub token covers the repository that created the
Codespace. If your project is in another repo, configure GitHub credentials
that can push its branch, create a PR and post to it. Keep credentials in
Codespaces secrets or the GitHub CLI credential store. [GitHub repository access guide](https://docs.github.com/en/codespaces/managing-your-codespaces/managing-repository-access-for-your-codespaces)

```bash
gh auth status
git push -u origin HEAD
gh pr create --base main --fill
pr="$(gh pr view --json number --jq .number)"
bash "$rig/scripts/review.sh" --pr "$pr" --builder-family openai --reviewer claude
```

Check that the PR comment shows approval and that its `gated-head` matches the
current PR commit. Run the gate again after pushing a new commit. A human
reviews and merges the PR. The PR comment remains available after the Codespace
is deleted.

## Use two Codespaces

### Launch the second Codespace

Keep the first Codespace as the cockpit. Go back to the
[Codespaces creation options](https://codespaces.new/adventurewave-labs/turbo-rig)
to start a second Codespace as the rigplane. Select **Turbo Rig — Codex
workspace-write** if Codex will make edits there, or **Turbo Rig — execution
plane** if it will only run the Claude gate and handoff scripts. Wait for
`SELFTEST PASS` there, then sign in to the tools you will use.

Use a project repository with a `main` branch and a separate **private** GitHub
repository initialized with a writable `main` branch for handoffs. Set up
credentials in each Codespace with write access to both repositories. The
rigplane also needs permission to create and comment on PRs in the project.

In the kit terminal of each Codespace, substitute your repository URLs and run
these commands. Skip a clone if the checkout already exists at that path.

```bash
rig="$(git rev-parse --show-toplevel)"
project=/workspaces/rig-project
ledger=/workspaces/rig-handoff-ledger
git clone https://github.com/YOUR-ORG/YOUR-PROJECT.git "$project"
git clone https://github.com/YOUR-ORG/YOUR-PRIVATE-LEDGER.git "$ledger"
```

### Ship from the cockpit

```bash
cd "$project"
git switch main
git pull --ff-only
worktree="$(bash "$rig/scripts/wt.sh" first-handoff main)"
cd "$worktree"
```

Commit your work in the worktree. Push the branch and describe what the
rigplane should do next.

```bash
git push -u origin first-handoff
bash "$rig/scripts/handoff.sh" out first-handoff --rig "$ledger" \
  --task "Finish the documentation change on first-handoff" \
  --resume "Check the branch, finish the edit if needed, and run the gate"
```

Copy the printed bundle filename. After the rigplane claims the handoff, leave
the branch with the rigplane to avoid simultaneous edits.

### Claim and resume on the rigplane

In the second Codespace, use the variables from its setup step and replace the
example bundle name with the filename from the cockpit.

```bash
bundle='YYYY-MM-DD-first-handoff.md'
plane="${CODESPACE_NAME:-$(hostname -s)}"
bash "$rig/scripts/handoff.sh" list --rig "$ledger"
cd "$project"
git switch main
git pull --ff-only
git switch --track origin/first-handoff
```

Once the feature branch is checked out, claim the handoff and read its notes.

```bash
bash "$rig/scripts/handoff.sh" claim "$bundle" --rig "$ledger" --plane "$plane" --push
git -C "$ledger" fetch origin
git -C "$ledger" show "origin/main:handoffs/active/$bundle"
```

For longer work, record progress at least every 30 minutes while the handoff
is active.

```bash
bash "$rig/scripts/handoff.sh" heartbeat "$bundle" --rig "$ledger" \
  --plane "$plane" --note "Continuing the documentation change" --push
```

Finish and commit any remaining edits. Run the branch gate from the project
checkout before opening a PR, specifying the family that built the change
and an independent reviewer.

```bash
bash "$rig/scripts/review.sh" --base main --builder-family openai --reviewer claude
```

After approval, follow [the PR steps above](#open-the-pr-and-post-the-verdict)
from the rigplane. Once the PR has approval on its current commit, close the
handoff from the rigplane.

```bash
bash "$rig/scripts/handoff.sh" done "$bundle" --rig "$ledger" \
  --plane "$plane" --note "PR #$pr approved by the gate and ready for human review" --push
```

See the [handoff runbook](../runbooks/handoff.md) for recovery steps. The
[recorded demo](media/codespaces-demo.gif) uses the deterministic lane.
