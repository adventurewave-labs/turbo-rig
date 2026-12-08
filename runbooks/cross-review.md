# Runbook — Cross-model review (the gate)

## Why

An independent reviewer examines the proposed diff and returns a machine-readable
verdict. The verdict informs the human merge decision. Two eligible model families
are required, and a missing or ambiguous verdict blocks approval.

## The mechanics
- Gate: `~/turbo-rig/scripts/review.sh` — pipes the branch diff (or stdin) to a headless reviewer, read-only, parses the final `VERDICT: APPROVED|REVISE` line, **fails closed**.
- Auto prefers eligible Claude, then permits eligible Codex when Claude reaches a quota threshold or the adapter fails. Explicit selection still requires an independent family.
- State the actual builder family with `--builder-family openai` for Codex, `anthropic` for native Claude, or `zai` for GLM. For manual reviews, use the build session or a verified job record to establish the family.
- Custom or proxied reviewers use `--reviewer-cmd` and `--reviewer-family`. Declare the actual upstream model family. The built-ins assume native provider configurations. GLM needs a qualified custom adapter.
- A refused route records a non-approval and the reason. A delivered review without a verdict is REVISE.

## Etiquette for builders (what the gate checks)
1. Correctness bugs and logic errors.
2. Security: injection, leaked secrets, unsafe handling of untrusted input.
3. Broken error handling / edge cases.
4. Missing tests for changed behavior.

## Rules of engagement
- Builder never reviews own diff (Law 1). Claude can review a Codex or GLM build. Authenticated Codex can review a native Claude build. When eligible reviewers are unavailable, hold the PR.
- REVISE is not failure — it's the loop working. Fix, re-gate, repeat — bounded by Law 11: **3+ gate rounds fighting the same theme on one PR, or 2 follow-up PRs in one lane, means stop and present the fork** (continue / park / different approach) instead of chaining the next fix. After that, escalate to human design review — the spec is probably wrong, not the code.
- Verdict lines are machine-parsed: exactly `VERDICT: APPROVED` or `VERDICT: REVISE — <reason>` as the final line.

## Modes (who builds vs who verifies)
- **Default — volume:** ZCode builds → gate (Claude) reviews. Cheapest per token; building burns far more than reviewing, so the volume tier builds.
- **Quality mode — big or contract-heavy builds:** Claude builds → an eligible family gates the diff. With the native lanes, use `--builder-family anthropic --reviewer codex`.
- **Behavior stage — deployable work only:** after the preview deploys (Railway PR env etc.), fill `specs/templates/uat.md` into the PR, run a ZCode session against the preview URL (browser-use plugin), write PASS/FAIL + numbered defects back into the PR. The diff gate stays mandatory; UAT adds the behavior leg. Until a deploy webhook exists this is a manual step — deliberately.

## Verdicts live in GitHub
`review.sh --pr <n> --builder-family <family>` fetches the PR diff and posts a head-pinned verdict and family attribution. `review.sh --sweep` can run declared deterministic reviews. Gate model reviews individually using trusted family information for that head.

## CI lane (optional): the gate on every PR, automatically
Advisory-only — posts the verdict as a comment; merging stays human. Worth enabling **when you have API credits** (`ANTHROPIC_API_KEY` — subscription OAuth doesn't work inside Actions). Drop this in the target repo as `.github/workflows/gate.yml` (prompt is a CI mirror of the canonical one in `review.sh` — keep them in sync):

```yaml
name: gate
on: [pull_request]
jobs:
  review:
    runs-on: ubuntu-latest
    permissions: { pull-requests: write, contents: read }
    steps:
      - uses: actions/checkout@v4
      - run: npm i -g @anthropic-ai/claude-code
      - run: |
          set -o pipefail
          d=$(mktemp)
          gh pr diff ${PR} | sed -E 's/^([+-]?[[:space:]]*)VERDICT:.*/\1[scrubbed: verdict-line]/' > "$d" || exit 1
          test -s "$d" || { echo "empty diff for PR ${PR} — refusing to review"; exit 1; }
          { cat <<'PROMPT'
          You are an adversarial code reviewer. Review ONLY the diff below. Hunt: correctness bugs, security issues (injection, leaked secrets), broken error handling, missing tests for changed behavior. Cite file:line. End with exactly one final line: VERDICT: APPROVED or VERDICT: REVISE — <reason>
          PROMPT
          echo; echo '--- DIFF ---'; cat "$d"; } | claude -p --bare > review.md || exit 1
          test -s review.md || { echo "empty review — failing closed"; exit 1; }
          gh pr comment ${PR} --body-file review.md
          cat review.md
          test "$(tail -n 1 review.md)" = "VERDICT: APPROVED"
        env:
          ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          PR: ${{ github.event.pull_request.number }}
```

Rule of thumb borrowed from elsewhere: run CI only where it creates signal — one gate workflow per repo that matters, nothing else.

## Hardening notes
- `codex exec` has a published AGENTS.md prompt-injection vector — the script only ever runs it with `--sandbox read-only`.
- Reviewers get the diff only, no tool access — nothing for injected instructions to act on.
- Reviewer output is printed in full before the verdict so a human can always audit the judge.
