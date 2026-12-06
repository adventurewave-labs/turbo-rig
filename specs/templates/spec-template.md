# Spec: <short-name>

- **Date:** YYYY-MM-DD
- **Status:** draft
  lifecycle: draft → approved → shipped; `approved` requires the Signoff line filled.
- **Repo / path:** <where the work lands>
- **Builder:** zcode | claude | human
- **Reviewer:** must be a different agent than builder (Law 1)
- **Signoff:**
  Fill ON THIS LINE when approving: `- **Signoff:** who, date`. The gate reads
  the same-line value only and reports it in the `gated-spec:` evidence
  (scrubbed, length-bounded, code-spanned); the human's merge is the binding
  signature. An unsigned spec shows no signoff evidence — correct at draft.

## Intent
One paragraph: the outcome for a human — why this exists, what breaks or blocks
without it. An agent reading only this section knows what success looks like.

## Constraints
Rules the change must uphold — pointers beat prose (constitution laws, repo
invariants, security/compliance requirements). These are claims the gate's
reviewer checks against the diff, not decoration.

## Delta — what changes (and only what changes)
- **BEHAVIOR:** today X happens → after this, Y happens.
- **DATA:** schema/state changes, migrations.
- **INTERFACE:** API/CLI/UI surface changes.
- **NON-goals:** explicitly out of scope (guards against scope creep by agents).

## Tasks
- [ ] ...

## Verification (evals)
How we prove it works — exact commands and expected output. Written BEFORE
implementation; machine-checkable where possible, each line runnable or
observable. The gate (`review.sh`) injects this section into the review as the
acceptance criteria when the PR declares `Spec: <this file>` — the diff is
checked against it, and the verdict comment carries the `gated-spec:` pin.
If the change is deployable, also copy `uat.md` (same dir) into the PR —
behavior gets verified against the preview URL after deploy.

## Open questions
`[NEEDS CLARIFICATION]` markers resolve before implementation starts.
