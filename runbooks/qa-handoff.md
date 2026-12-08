# QA hand-off reports, on the fly

You just shipped a batch of tickets and your QA engineer needs proof: what
merged, what's live, and a re-runnable acceptance set. The rig answers with
`scripts/qa-report.sh` — a deterministic gatherer in the proofs-before-prophets
spirit: **every evidence row in the report executed at generation time**, or it
says so. No quoted-from-memory numbers.

## What the script does (and deliberately doesn't)

| Section | Who owns it |
|---|---|
| Build/merge table (git range × merged PRs via `gh`) | script |
| Environment health (HTTP statuses, public vs auth'd) | script |
| API evidence — an **executable spec** (`status=`, `total=`, `present=`, `absent=` checks, live-verdicted) | script |
| Client bundle label scan (SPA labels live in JS chunks, never in HTML) | script |
| Re-execution quick reference (the exact curls, regenerable) | script |
| Per-ticket test cases, known issues, QA acceptance scope | **agent** (judgment — filled from PR/ticket records) |

Exit codes make the matrix a live regression sweep: `0` = no FAIL rows,
`1` = at least one FAIL, `2` = setup error (bad flags, unresolved range,
zero-chunk bundle page). Precedence: SETUP (`2`) outranks FAIL (`1`) — a broken
harness is not a verdict. Health rows treat 2xx/3xx as healthy (307-to-login
on gated pages is by design).

## Requesting one, from any plane

In any session (laptop, VPS, Codespace), the ask is one sentence — "run the rig
QA report for `<repo>` covering `<range>`" — and the command underneath is:

```bash
~/turbo-rig/scripts/qa-report.sh \
  --repo ~/your-project \
  --range 'c22986ae..ce5ba090' \
  --base-url 'https://your-site.example' \
  --config ~/turbo-rig/configs/qa.conf \
  --cookie-file /tmp/qa-cookies.txt \
  --title 'Your Project — Sprint N QA Hand-off' \
  --out ~/Downloads/qa-$(date +%F).md
```

The agent then fills sections 6–8 from the PR records (original problem →
test-case table with FRESH/QA-RE-EXECUTE provenance, known issues, minimum
acceptance set) and delivers. First working example: a sprint hand-off
(all tickets, pass/fail counts, record links).

## Per-repo matrix configs

The API matrix lives in `configs/<repo>-qa.conf` in the rig repo (single
source, any plane can read it). Create a matrix in `configs/<repo>-qa.conf` using this pattern:

- **Pin structural checks** — status codes, `present=`/`absent=` labels. These
  should hold forever; a FAIL is a real regression.
- **Record data-dependent totals** (`total` without `=N`). Listing counts drift
  with real data; don't fail a sweep on drift. Pin them (`total=33`) only for a
  regression run right after a release, and re-baseline when data legitimately
  moves.
- **Auth'd rows** send the session cookie from the `--cookie-file` jar. The
  cookie is referenced by path only — never echoed, logged, or embedded. Never
  commit a cookie jar.

Creating a session jar for auth'd checks (credentials via a temp file, never
argv; delete both when done):

```bash
umask 077; printf '{...login payload...}' > /tmp/qa-login.json
curl -s -c /tmp/qa-cookies.txt -H 'content-type: application/json' \
  --data @/tmp/qa-login.json https://<app>/api/auth/login
rm -f /tmp/qa-login.json
```

## Sanity

`qa-report.sh --selftest` exercises the parser, every verdict kind
(fail-closed on unknown checks *and* on failed fetches — a network outage is a
FAIL row, never a green `absent=`), pipe-safe verdict splitting, bundler-family
chunk extraction, and the build-table renderer against a throwaway git repo —
no network needed. Run it on any new plane before
trusting the gatherer there.

## Post-merge QA

After a merge, run:

```sh
scripts/merge-qa.sh --repo owner/name --pr 123
```

Use `--all` to scan the repositories in `repos.txt`. The scanner records the actual
GitHub merger, repository-scoped gate history, and live-check coverage. Reports land
in `qa/<repo>/<UTC-date>-pr<N>.md` with an index row in `qa/INDEX.md`. The targeted
command leaves the per-repo watermark in place.

Authenticated rows are skipped unless you supply `--cookie-file`. Keep scheduled
matrices away from endpoints that trigger work. Exit 0 means zero flagged reports,
exit 1 means flagged findings, and exit 2 or higher indicates a setup failure.
