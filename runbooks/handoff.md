# Handoff: moving a live session to the plane

The trigger is an **intent, not an incantation**. Any request that means
*"the laptop is closing / I'm stepping away, and this work must continue on
the plane"* — however it is phrased: "handoff to vps", "hand this off to the
vps", "transfer this to the plane", "I'm closing my laptop, move it over" —
runs the protocol on this page. Match the meaning, never the exact words.

A request that means *"make this thing run on the VPS"* — a watcher, a
service, a docker build, standing infrastructure — is **not** a handoff;
that is the remote-execution lane: [`remote-execution.md`](remote-execution.md).
If one request wants both (deploy the standing piece AND continue the session
work), do both, each through its own lane. Genuinely unsure which is meant?
One short question beats picking the wrong layer.

The protocol and ownership rules are in
[`handoffs/README.md`](../handoffs/README.md).

## Set up your handoff ledger

Handoffs require a Git checkout with a writable `origin/main`. Create a private
repository with a `main` branch for your ledger. Clone it on the cockpit and
each execution plane so they share the same ledger. Keep handoff notes private.

The kit itself can use the archive install. Supply the ledger checkout with
`--rig` because the archive has no Git history. Run these commands on each plane
with its own local ledger path.

```bash
rig="$HOME/turbo-rig"
ledger="$HOME/rig-handoff-ledger"
git clone https://github.com/YOUR-ORG/YOUR-PRIVATE-LEDGER.git "$ledger"
```

## What the session does (cockpit side)

1. **Get the WIP onto a work branch and push it** — the plane sees only pushed
   work, and it must not land on the project's `main`. If you are on `main`,
   create a branch first (`git switch -c handoff-<slug>`), then commit and
   push that branch. Never push WIP to `main` in any repo.
2. Run the transfer, picking a short slug and filling the flags from its own
   context (preview with `--dry-run`):
   ```bash
   bash "$rig/scripts/handoff.sh" out <slug> --rig "$ledger" --task "<one line>" \
     --done "<done so far>" --todo "<what's left>" --resume "<exact next steps>"
   ```
3. Show the operator every line that starts with `HANDOFF`.

### Autopickup (optional — the plane takes it with no ping)

Add `--autopickup` to the `out` command when the work should be picked up
**without any channel ping**: the bundle carries an `**Autopickup:** yes` header
mark, the plane's dispatcher (the reference rig runs one every 5 min — the dispatch tier is not shipped in this repo; any watcher that claims marked bundles works)
spawns a fresh headless claude worker for the oldest marked unclaimed bundle —
claim → work → gate → PR → done — and reports start/finish in the ops channel. One
worker at a time (`handoffs/active/` is the busy signal); unmarked bundles are
never auto-touched and keep the human-routed flow. Use it for well-scoped,
self-contained work; use the manual flow when you want a specific channel's
session on it.

### Autorevise (the gate loop closes itself)

When the lane gate posts `LANE VERDICT: REVISE` on an open PR, the VPS emitter
(a 30-min emitter in the reference rig) ships an `--autopickup` bundle for
it on its own: the dispatcher's worker fixes the findings, pushes to the SAME
PR branch, and the lane gate re-reviews the new head. Bounded to 2 turns per PR
(then a human ping), 3 beads/hour, and a queue ceiling; the verdict must cover
the PR's current head and the branch tip must still be that head. Kill switch:
a kill-switch flag file (the reference rig's convention — its emitter defines
the flag's path; nothing here reads it). Merges stay human
throughout — this only shortens the wait for your one click.

## What the operator does

- **Close the laptop.** The session suspends; leave it parked once the plane
  claims (a suspended session that resumes onto the same branch collides).
- **Your ops channel gets the shipment announcement** (the reference rig's
  watch cron posts the bundle + claim command within 5 minutes; if you run no
  watcher, the session's printed pickup line is the announcement). Forward it
  to the channel that should work the task, or paste the printed
  `Pick up handoff branch …` line from the session; either works.
- Watch that channel; merge the PR it produces when ready. Humans merge.

## What the plane does (the session in that channel)

```bash
bash "$rig/scripts/handoff.sh" claim <bundle> --rig "$ledger" --push
bash "$rig/scripts/handoff.sh" heartbeat <bundle> --rig "$ledger" --note "…" --push   # ≥ every 30 min
bash "$rig/scripts/handoff.sh" done <bundle> --rig "$ledger" --note "PR #n APPROVED, awaiting human merge" --push
```

`claim` lands the bundle on `main` in `handoffs/active/` and deletes the
transport branch; `done` archives it. Gate the work, open a PR, never merge
(Law 3).

## When something prints ⚠️ / fails

- `⚠️ uncommitted / unpushed` — the session skipped step 1: push the branch,
  re-run `out` (same slug is fine; nothing shipped yet).
- `already exists` — that slug already shipped today: pick another slug.
- `branch push FAILED` — the bundle is safe on the local `handoff/<slug>`
  branch; run the printed command from your own Terminal.
- Plane side refusals (`already claimed`, `owned by`, `not stale`,
  `ambiguous`, `divergent`): the script is refusing a race or a forged state —
  read `handoffs/README.md`, "The three races". Do not force anything.

## Known limits (on the record)

- **Multiple planes, per-bundle safety only.** Two planes can never take the
  same bundle (claim ownership, first-push-wins), but two planes may run two
  *different* marked bundles concurrently — fleet-wide one-worker-at-a-time is
  not enforced. A shared reservation on the ledger is the documented next step
  if that limit is ever needed.
- **Autopickup trust scope.** A marked bundle can command the plane with no
  human in the loop — the accepted cost of no-pickup. Bounded by bundle-shape
  validation (the protocol's exactly-one-added-dated-bundle rule, enforced by
  the readers in `handoff.sh` / the dispatcher), ownership gating, and the
  APPROVED-only completion rule. The worker runs with skip-permissions only
  when the cron install sets `HANDOFF_AP_REMOTE=1` — an **opt-in convention,
  not environment detection**: nobody should export it anywhere else, and a
  Mac that did would run the worker with full permissions (Law 4 violation).
- **Failures the system can see are never silent — IF you deploy a dispatcher.**
  No dispatcher ships here; if you run one, every failure path it can observe
  (worker died, post failed, launch failed, retry) must be announced in your
  ops channel with the recovery command. But a dead
  plane, a stopped cron, or a channel outage cannot announce itself — those are
  caught only by the wider rig (digest, canaries, heartbeat liveness), not by
  this lane.
