# Runbook — Swapping a harness (roster change)

Roles are fixed — workhorse/builder, frontier/reviewer, reserve. The harness
filling each role is a roster line, not architecture. **The machinery (gate,
worktrees, memory, scripts) is harness-neutral: nothing to reinstall, no code
to change.**

## The one rule

≥2 model families at all times; the reviewer is never the builder's family. A
single-family rig is self-review — the author approving the author — and
abandons the design choice the rig is built on. Never "simplify" into one
family. `scripts/roster.sh` enforces this at stamp time (including the reserve
lane — the gate's fallback reviewer).

## Steps (~15 minutes)

1. **Pick the roster.** Common ones:
   - *Cost-optimal:* a cheap high-context workhorse builds · a frontier harness reviews · a third family holds reserve.
   - *GLM-free:* Codex builds · Claude reviews · reserve Gemini or Grok (API). The controlled study measured cross-model review strongest in this direction — keep the strongest analyst on the review side. For a **client agreement** rather than preference, you don't need the global swap — a repo whose own `AGENTS.md` declares a model restriction outranks the global roster (see the constitution, "The rig").
2. **Auth the new builder** if needed: `codex login` (ChatGPT) or `claude login`.
3. **Restamp the roster:** `scripts/roster.sh set --workhorse "…" --frontier "…" --reserve "…"` — one command; the constitution, the family check, and every import inherit it.
4. **Check your scheduled jobs.** Update any jobs that name the old harness or execution plane.
5. **Test:** `~/turbo-rig/scripts/review.sh --base main` (the installed gate) on any branch → reviewer fires, verdict parses, exit code correct.
6. **Commit the roster change** to the rig repo — `git pull` on the other plane picks it up.

## Evaluating a swap: task-replay, not vibes

Before committing a roster change, replay history at it: pick several past
tasks from your own repos (a commit that resolved a known issue), check out
the *parent* of that commit, give the candidate model+harness the same task,
and score the result against the accepted commit's tests. Several samples, no
human eval — the accepted code is the ground truth. You already own the raw
material: your git history.

**Field notes for roster decisions** (practitioner reports, 2026-09 — priors
to test via replay, not verdicts): model *temperament* is a real, unmeasured
variable — Anthropic models are consistently skeptical of unconventional or
unproven codebases; Kimi-family reportedly more willing to engage; GLM field
reports split on speed across versions.

## Plugging in any harness (the three sockets)

A harness doesn't need to be "supported" — it needs to fill sockets:

1. **Spine reader** — loads `AGENTS.md`/`CLAUDE.md` natively (nearly all do; it's the standard now).
2. **Reviewer backend** — a scriptable headless mode. Built-ins: `claude`, `codex`. **Anything else:** `review.sh --reviewer-cmd '<command>'` — the command receives the prompt+diff on stdin and prints its review (ending with the verdict line) to stdout. Fail-closed applies to custom reviewers too: no verdict line = REVISE.
3. **Scheduler** — harness-native recurring tasks, or plain cron.

**Candidate verdicts (2026-09 field research):**

| Harness | Sockets filled | Verdict |
|---|---|---|
| **OpenCode** (MIT, model-agnostic) | all three (`opencode run` headless) | **Best first addition** — one CLI brings *any* model (local, OpenRouter, budget APIs) as builder or reviewer; the freedom-insurance lane |
| **grok-cli** (community) | reviewer via `--reviewer-cmd` + `GROK_API_KEY` | **Budget reviewer lane** — cheapest tokens in the field |
| **Crush** (Charm) | spine reader (Claude-compatible skills — picks up our symlinks); CLI review unconfirmed | TUI crowd; verify headless before rostering |
| **Amp** (Sourcegraph) | partial | Situational; free tier worth trying before DevPod |
| **Antigravity** (Google) | sub-walled, closed CLI | Poor fit (API-key users only) |
| **Aider** | — | Dead (unmaintained since May 2026) |

Whichever someone plugs in, the roster rule doesn't move: ≥2 model families, reviewer ≠ builder's family, humans merge.

## Notes

- **Kimi (Moonshot), DeepSeek, Qwen are also Chinese vendors** — they do not satisfy a "no Chinese models" constraint. The non-Chinese bench: Claude, Codex/GPT, Gemini (API), Grok, or Llama/Mistral via an open harness (OpenCode) for self-hosting.
- Leaving the old harness installed while unused costs nothing — its skills and AGENTS.md links just sit dormant.
- The gate's auto mode is reviewer-first (`claude -p`, then `codex exec` if authed) — it never depended on the cockpit, so roster changes don't touch it.
