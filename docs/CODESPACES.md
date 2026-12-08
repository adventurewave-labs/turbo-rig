# Turbo Rig in GitHub Codespaces

In the kit repository, choose **Code → Codespaces → Create codespace**.
Wait for the post-create step to finish. It installs the agent CLIs, wires the
constitution for the Codespace user, and runs the offline gate self-test. The
terminal readiness message reads `SELFTEST PASS`.

Run `claude auth login` or `codex login` for the harnesses you use. Follow
[the reviewer and first-PR steps](QUICKSTART.md#2-configure-your-reviewer), using
the path from the Codespace workspace as `rig`.

The Codespace's GitHub token is scoped to its source repository. To push to a
different repository, configure GitHub credentials with access to that
repository. Keep any tokens in Codespaces secrets or the GitHub CLI credential
store.

Codespaces are disposable. Push work on your feature branch before deleting the
Codespace. The local gate log is ephemeral. A PR receipt remains in GitHub.


## Use two Codespaces

Open two workspaces with the kit installed. Use the cockpit to prepare work and
the rigplane to continue it. Clone the same private ledger repository in both
workspaces. The ledger needs a writable `main` branch. Each space also needs
access to the project repository.

On the cockpit, create a worktree in your project and push the committed work.

```bash
rig=/workspaces/turbo-rig
ledger="$HOME/rig-handoff-ledger"
cd /path/to/project
worktree="$(bash "$rig/scripts/wt.sh" first-handoff main)"
cd "$worktree"
# Commit your changes here before pushing the branch.
git push -u origin first-handoff
bundle="$(bash "$rig/scripts/handoff.sh" out first-handoff --rig "$ledger" \
  --task "Review the changes on first-handoff")"
printf '%s\n' "$bundle"
```

Take that bundle name to the rigplane. Set `rig` and `ledger` to their local
paths and replace the example bundle name below. Claim the handoff and switch
to the pushed branch. This example uses Codex as the builder and Claude Code as
the reviewer. Use the family that actually built the change and an independent
reviewer.

```bash
bundle='YYYY-MM-DD-first-handoff.md'
bash "$rig/scripts/handoff.sh" claim "$bundle" --rig "$ledger" --plane rigplane --push
cd /path/to/project
git fetch origin
git switch --track origin/first-handoff
bash "$rig/scripts/review.sh" --base main --builder-family openai --reviewer claude
```

Fix any findings, commit the fixes, and repeat the branch gate until the latest
commit is approved. Then push that approved commit and open the PR. Run the PR
gate to attach a receipt to its current head.

```bash
git push
gh pr create --base main --fill
pr=$(gh pr view --json number --jq .number)
bash "$rig/scripts/review.sh" --pr "$pr" --builder-family openai --reviewer claude
```

If the PR gate finds issues, fix them, push the new head, and rerun the PR gate.
After approval, close the ledger entry. A human reviews the PR and decides when
to merge.

```bash
bash "$rig/scripts/handoff.sh" done "$bundle" --rig "$ledger" --plane rigplane \
  --note "PR #$pr approved by the gate and ready for human review" --push
```

The [recorded demo](media/codespaces-demo.gif) uses the deterministic lane in
two disposable Codespaces. In a project using model review, sign in to an
independent reviewer on the rigplane and follow the gate command above.
