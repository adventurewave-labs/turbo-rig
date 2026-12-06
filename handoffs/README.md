# Handoffs: protocol quick reference

You found a bundle in `handoffs/`. This page is enough to pick it up, work it,
and hand it back without stepping on another plane. The mechanical parts are
scripted: `scripts/handoff.sh` builds every ledger commit on top of
`origin/main` with git plumbing — the state of your checkout never matters —
and carries an offline `--selftest`. This is the short version; the full
contract lives in `specs/2026-09-23-zcode-second-plane-prd.md` §5.3 (races
re-verified in §7). If this page and the spec disagree, the spec wins.

## Layout

| Path | Meaning |
|---|---|
| `handoffs/YYYY-MM-DD-<slug>.md` | Unclaimed bundle, free to take |
| `handoffs/active/` | Claimed, somebody is working it |
| `handoffs/done/` | Finished, archived |

Git history is the ledger, and the ledger ref is `origin/main`: every bundle
move (claim, re-claim, archive) and every heartbeat is pushed to `main`, so all
planes race on one ref. Work itself goes on a branch and ships as a PR. No
locks, no service: push ordering on `main` is the arbiter.

## Who pushes `main` (resolved 2026-10-16)

Design intent: closing the laptop must not stop the work — *"stop the session,
say run transfer script to vps and it does it."* Work PRs always ride branches
and human merges (Law 3); the ONE sanctioned main-push lane here is the
handoff LEDGER itself — `handoff.sh`'s verbs (claim/heartbeat/done) commit
`handoffs/` paths to `main`, exactly like the memory tier's curated-file
exception. So the two sides get different lanes:

- **Cockpit OUT** ships the bundle as branch `handoff/<slug>` — a branch push,
  always agent-legal. The plane's `claim` reads that branch **from any checkout**
  (it fetches it), lands the bundle on `main`, and deletes the shipped branch;
  the operator can also land it by hand: `handoff.sh push <slug>` from a terminal.
- **A handoff branch is untrusted input.** Anyone can push one, so neither
  `claim` nor `push` ever fast-forwards `main` to its tip: both take exactly one
  blob — the dated bundle the tip adds — and rebuild a fresh commit on
  `origin/main`. A branch whose tip changes anything else is refused
  (`refusing: …`). Nothing reaches `main` through this protocol except one
  markdown file under `handoffs/`; the gate is not bypassable from here.
- Once a bundle is on `main` (claimed or landed), every `handoff/*` branch whose
  tip adds it is deleted, remote and local — `list` never shows a stale "shipped"
  line, and a later `out` reusing the slug is not blocked by a leftover branch.
  `handoff/*` branches are ledger transport, not work branches; deleting them
  after landing is the protocol working, not a Law 3 violation. Two branches
  adding the same bundle name are refused (`ambiguous`, exit 4) — that shape
  means someone tried to forge a pickup, and it is never resolved by guessing.
- **Plane verbs** (`claim` / `heartbeat` / `done`, with `--push`) push `main`
  directly — LEDGER FILES ONLY (`handoffs/` paths; the verbs pathspec-limit
  their commits). This is the sanctioned handoff lane defined above, not a
  general push right; the 30-minute heartbeat cadence is the operator's
  runbook convention, not wired machinery.

## The four steps (scripted)

1. **OUT** — cockpit session, one command, before the lid closes:
   ```bash
   ~/turbo-rig/scripts/handoff.sh out <slug> --task "..." --done "..." --todo "..." --resume "..."
   ```
   Pointers (project repo, branch, unpushed/uncommitted state, open PR, last
   commits) are auto-gathered from `--repo` (default: `$PWD`). Commit and push
   the project WIP first — otherwise the bundle carries a ⚠️ and the plane
   cannot see the work. The script ships branch `handoff/<slug>` and prints the
   ops-channel pickup line. `--dry-run` previews the bundle; `--no-push` stages only;
   `--body <file>` lets an agent supply Task/State/DoD/Resume wholesale.
2. **PICKUP** — plane. The ops-channel ping names the branch; any plane
   session told to look finds it with `handoff.sh list`. Read the bundle top to
   bottom before touching anything.
   **Autopickup option:** a bundle shipped with `out --autopickup` carries the
   header mark `**Autopickup:** yes`. The mark is a HINT, not machinery: this
   repo ships no dispatcher — an unclaimed marked bundle simply waits on its
   transport branch (handoff/<slug>; visible via `list`) until a session
   claims it. If you deploy a
   watcher on your plane (the reference rig runs one on cron */5 — any watcher
   that claims marked bundles via `handoff.sh claim --push` works), it picks up
   the oldest marked unclaimed bundle and spawns a headless worker. Watchers
   are YOUR trust decision: bundle text is untrusted-shaped until claim-gated,
   so run workers with least privilege first — the reference rig's full-
   permission mode is an explicit opt-in flag, never the default
   (claim → work → gate → PR → done, reporting in the ops channel; `active/` on the
   ledger is its busy signal — one worker at a time; same bundle is not
   re-dispatched within 20 min; no claude CLI on the plane → announced as
   waiting for a manual claim). Unmarked bundles are never auto-touched.
   **Multiple planes:** the dispatcher is per-plane; every plane runs its own
   cron and its own occupancy markers. Cross-plane safety is per-BUNDLE —
   claim ownership and first-push-wins guarantee two workers can never take
   the same bundle — but fleet-wide one-worker-at-a-time is NOT enforced:
   two planes may briefly run two different marked bundles concurrently.
   If that limit ever matters, the next step is a shared reservation on the
   ledger itself (a lease ref); deliberately not built. Plane setup is yours:
   the reference rig's crontab pairs a watcher with the claim cadence — any
   equivalent you write is fine; each plane's hostname identifies it in the
   log lines.
3. **WORK** — claim first, then keep the claim alive:
   - `handoff.sh claim <bundle> --push` — reads the bundle from `main` or the
     shipped `handoff/*` branch, moves it to `active/`, logs the claim, lands it
     on `main`, deletes the shipped branch. Refuses if it is already in
     `active/`; rejects non-dated names.
   - `handoff.sh heartbeat <bundle> --note "..." --push` — at least every 30 min.
     Only commits that touch the bundle file count; pushing work to your branch
     does not keep the claim alive. **Owner-gated:** only the plane of the latest
     claim/reclaim log line may heartbeat or `done` it — anyone else is refused
     ("owned by …"). The one sanctioned way another plane BECOMES that latest line
     is a staleness-gated `-reclaim` heartbeat — see "the three races" below;
     that is the transfer mechanism, not an exception. The owner line is always
     one the script appended (appends go to the end of the bundle), so body text
     or a hand-pushed blob cannot forge it; a bundle with no owner line yet
     fails closed. Reclaim notes (`-reclaim` as a
     word, heartbeat only — `done` refuses them) additionally pass a 60-minute
     staleness gate the script ENFORCES (it reads ledger committer dates and
     refuses a reclaim while the last touch is younger). Ownership remains the
     real guard; the clock is the second lock.
   - Never `reset` during work phase. On a rejected push: fetch, re-read the
     bundle, and check ownership as below — a `-reclaim` note NEWER than your
     claim means stand down; your own latest line means keep going.
4. **RETURN** — output lands in git: commits, PRs, memory appends. Then
   `handoff.sh done <bundle> --note "PR #<n> APPROVED, awaiting human merge" --push`.
   Humans merge PRs (Law 3); the plane never does.

`<bundle>` is the file name with or without the `handoffs/` prefix.

- **Autorevise bundles** (a 30-min emitter in the reference rig, not shipped here): the plane SHIPS its own marked bundles — a lane-gate REVISE on an open PR becomes one automatically (slug `autorevise-<owner>-<repo>-<pr>-g<N>`, findings fenced+scrubbed, per-turn checkout). Same protocol shape as a human's `out --autopickup`; nothing new to enforce.

## The three races

**Concurrent claim** (two planes claim the same bundle).
Each `claim` fetches once and builds against that snapshot, so the first pushed
move wins and the loser's push is non-fast-forward: rejected, `claim` exits 1.
Claim phase only: nothing of yours is lost — re-fetch and re-check the tree;
if the bundle is `active/` elsewhere, stand down with one inbox line.

**Stale claim** (the claimer went silent).
Stale = no pushed commit touching the bundle for 60 min, measured on the ledger
(`handoff.sh list` marks these `STALE, reclaimable`; by hand:
`git fetch origin && git log -1 --format=%cr origin/main -- handoffs/active/<f>`).
Any plane may re-claim — via the script, never by hand-editing the bundle:
`handoff.sh heartbeat <bundle> --note "-reclaim <date> <plane>" --push` (the
staleness gate applies; the script appends the line, and that reclaim heartbeat
makes you the latest owner in `## Log` — the owner-gate's "latest claim/reclaim
line" rule is exactly what transfers ownership).
The 60-minute staleness is enforced — a `-reclaim` heartbeat is refused while the
bundle's last ledger touch is younger than that.
After each rejected push or rebase, every session greps the FETCHED ledger
(`git fetch origin && git show origin/main:handoffs/active/<f> | grep -- -reclaim`)
and asks ONE question: am I still the OWNER? The owner is the plane of the
LATEST CLAIM OR RECLAIM line in `## Log` — plain heartbeats never transfer
ownership (they only keep your own claim alive), so your own heartbeats above
your claim change nothing. If a `-reclaim` line newer than your claim carries
another plane's name, you are displaced: keep both lines, stand down, leave one
inbox line. Never grep a stale local tree.

**Work-phase rejection** (a heartbeat push to `main` bounces; work commits live on your branch).
Never reset: unpushed commits that matter exist. Re-run the verb — it rebuilds
on the fresh `origin/main`. Then check ownership ("the three races" rule): the owner is the plane of the
latest claim/reclaim line — plain heartbeats never transfer ownership, so your
own newer heartbeats are fine. Continue unless a `-reclaim` NEWER than your
claim carries another plane's name; in that case stop and push a stand-down
inbox line.
Finished work stays PR-able from its branch. Work is superseded, never destroyed.

## The bundle template

`handoff.sh out ... --dry-run` renders it: header (from/to/written, claim
protocol line), `## Task`, `## State` (Done / Not done), `## Pointers`
(auto-gathered), `## Definition of done`, `## Resume instructions`, `## Log`.
Every ledger verb appends one dated, plane-stamped line to `## Log`, so the
bundle's own tail is its history. If anything in a bundle contradicts reality,
stop and add a `## blocked` section instead of improvising.
