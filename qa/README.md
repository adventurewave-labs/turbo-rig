# qa/ — the merge-QA tier

`scripts/merge-qa.sh --all` (hourly on the reference rig) writes one
report per merged PR: gate verdicts joined from the gate log, live
checks, flags. `INDEX.md` is the append-order index (one row per
repo#PR, idempotent, swap-guarded and atomically replaced). Reports are
markdown, reviewable in git, and the digest reads the index.

Inputs: `repos.txt` (slugs), the gate log, optional local clones
(`RIG_CLONES="owner/repo=/path ..."`). This tier ships EMPTY — your
first `--all` run creates INDEX.md and the first reports.
