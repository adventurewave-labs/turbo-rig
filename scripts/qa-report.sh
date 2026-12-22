#!/usr/bin/env bash
# qa-report.sh — deterministic QA hand-off gatherer (any repo, any plane).
#
# Philosophy: proofs before prophets. The script gathers what is PROVABLE —
# the merge/build table from git, live HTTP health, API evidence rows, client
# bundle label checks — and verdicts each row against an executable spec.
# Judgment sections (per-ticket test cases, known issues, QA acceptance scope)
# are emitted as structured templates for the requesting agent to fill.
#
# Every evidence row is FRESH by construction: it ran at generation time or it
# says so. The API matrix is re-runnable — exit code 0 = no FAIL rows, 1 = at
# least one FAIL, 2 = setup/usage error. Use it as a live regression sweep.
#
# Exit codes: 0 = no FAIL rows · 1 = ≥1 FAIL row (regression sweep red) ·
# 2 = setup error (bad flags, unresolved range, zero-chunk bundle page) ·
# 4 = nothing executed (all rows skipped — e.g. auth matrix without a cookie).
# Precedence: SETUP(2) outranks FAIL(1) — a broken harness is not a verdict.
# Health rows treat 2xx/3xx as healthy (307-to-login on gated pages is by design).
#
# Usage:
#   qa-report.sh --repo ~/code/app --range v1.2..main --base-url https://app.io \
#                --config qa/rig-qa.conf [--cookie-file /tmp/c.txt] [--out FILE]
#
# Config file = a bash snippet defining any of (all optional):
#   QA_PATHS=( "/" "auth:/search" )            # health checks; auth: prefix sends the cookie
#   QA_API=(                                    # evidence matrix, rows: "[auth:]METHOD PATH|check"
#     "GET /api/listings?limit=1|total"          #   record-only: extract + quote the field
#     "GET /api/listings?minPrice=15000&maxPrice=18000&limit=1|total=33"   #   verdicted
#     "GET /api/leads|status=401"                #   http status expectation
#     "auth:GET /api/leads|status=200"
#     "GET /x|present=wa.me"                     #   substring must appear in the response
#     "GET /x|absent=topAgents"                  #   substring must NOT appear
#   )
#   QA_REUSE_PUBLIC_GET=1                       # adjacent checks of the same public GET share a live response
#   QA_BUNDLE_PAGE="auth:/search"               # SPA page whose chunks get label-scanned
#   QA_LABELS_PRESENT=( "Compartir por WhatsApp" )
#   QA_LABELS_ABSENT=( "topAgents" )
#   QA_TICKETS=( "10 — WhatsApp share|#383" )   # optional ticket|PR seeds for the build table
#
# Chunk scanning knows Next.js/_nuxt/Vite-style asset URLs; a page with zero JS
# chunks is a SETUP error (exit 2), never fabricated verdicts. A failed fetch
# (status 000 — network/timeout) is a FAIL row, never a PASS on absent= checks.
#
# Secrets law: the cookie file is referenced by PATH only — its contents are
# never echoed, logged, or embedded in the report. Raw response bodies are
# never embedded either; only extracted fields/statuses/substring counts.

set -euo pipefail

REPO_PATH="." RANGE="" BASE_URL="" CONFIG="" COOKIE_FILE="" OUT="" TITLE=""
SELFTEST=0
PASS_N=0 FAIL_N=0 REC_N=0 SKIP_N=0 SETUP_ERR=0
QA_PATHS=() QA_API=() QA_LABELS_PRESENT=() QA_LABELS_ABSENT=() QA_TICKETS=()
QA_BUNDLE_PAGE=""
QA_REUSE_PUBLIC_GET=0

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
needval() { [[ -n "${2:-}" ]] || { echo "qa-report: $1 needs a value" >&2; exit 2; } }
qlog() { echo "QA · $*" >&2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) needval "$1" "${2:-}"; REPO_PATH="$2"; shift 2 ;;
    --range) needval "$1" "${2:-}"; RANGE="$2"; shift 2 ;;
    --base-url) needval "$1" "${2:-}"; BASE_URL="${2%/}"; shift 2 ;;
    --config) needval "$1" "${2:-}"; CONFIG="$2"; shift 2 ;;
    --cookie-file) needval "$1" "${2:-}"; COOKIE_FILE="$2"; shift 2 ;;
    --out) needval "$1" "${2:-}"; OUT="$2"; shift 2 ;;
    --title) needval "$1" "${2:-}"; TITLE="$2"; shift 2 ;;
    --selftest) SELFTEST=1; shift ;;
    -h|--help) usage ;;
    *) echo "qa-report: unknown flag $1" >&2; exit 2 ;;
  esac
done

# --- deterministic engine (functions first; the selftest pins this order) ---

# parse_row "auth:GET /path|total=33" → AUTH METHOD PATH CHECK (globals)
parse_row() {
  local row="$1" rest
  AUTH=0
  [[ "$row" == auth:* ]] && { AUTH=1; row="${row#auth:}"; }
  rest="${row#*|}"; [[ "$rest" == "$row" ]] && rest=""
  row="${row%%|*}"
  METHOD="${row%% *}"; PATH_Q="${row#* }"
  if [[ "$PATH_Q" == "$METHOD" ]]; then
    PATH_Q=""; METHOD="MALFORMED"
  fi
  CHECK="$rest"
}

# json_field <body> <field> → value via python3 (jq not guaranteed on planes)
json_field() { python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(d.get(sys.argv[1],""))
except Exception: pass' "$2" <<<"$1"; }

# apply_check <status> <body> <check> → prints "evidence|verdict" (PASS/FAIL/RECORD)
apply_check() {
  local status="$1" body="$2" check="$3" ev vd want got
  if [[ -z "$status" || "$status" == 000 ]]; then
    printf 'request failed (no response — network/timeout)|FAIL'; return
  fi
  case "$check" in
    "")      ev="status=$status"; vd="RECORD" ;;
    status=*) want="${check#status=}"; ev="status=$status (want $want)"
              [[ "$status" == "$want" ]] && vd="PASS" || vd="FAIL" ;;
    total=*)  want="${check#total=}"; got="$(json_field "$body" total)"
              ev="total=${got:-<none>} (want $want)"
              [[ "$got" == "$want" ]] && vd="PASS" || vd="FAIL" ;;
    total)    got="$(json_field "$body" total)"
              if [[ -n "$got" ]]; then ev="total=$got"; vd="RECORD"
              else ev="total=<none> — 200 body is not JSON or field missing (fail-closed)"; vd="FAIL"; fi ;;
    present=*) want="${check#present=}"; if grep -qF -- "$want" <<<"$body"; then ev="found: $want"; vd="PASS"; else ev="missing: $want"; vd="FAIL"; fi ;;
    absent=*)  want="${check#absent=}";  if grep -qF -- "$want" <<<"$body"; then ev="PRESENT (must be absent): $want"; vd="FAIL"; else ev="absent: $want"; vd="PASS"; fi ;;
    *) ev="unknown check: $check"; vd="FAIL" ;;
  esac
  printf '%s|%s' "$ev" "$vd"
}

# split_verdict "<ev>|<verdict>" -> EV / VD (evidence may contain '|'; verdict never does)
split_verdict() { VD="${1##*|}"; EV="${1%|*}"; }

# extract_chunks <html-file> -> chunk URLs (Next.js / _nuxt / assets families)
extract_chunks() { grep -oE '(/_next/static/chunks|/_nuxt/js|/assets)/[^"]*\.js' "$1" | sort -u; }

# bump verdict counters
bump() { case "$1" in PASS) PASS_N=$((PASS_N+1)) ;; FAIL) FAIL_N=$((FAIL_N+1)) ;; *) REC_N=$((REC_N+1)) ;; esac; }

# fetch_status_body <url> [use_auth] → STATUS + BODY file (safe temp, bounded)
fetch_status_body() {
  local url="$1" use_auth="${2:-0}" args=(-sS --max-time 20 -o "$TMP_B" -w '%{http_code}')
  : >"$TMP_B"
  if [[ "$use_auth" == 1 && -n "$COOKIE_FILE" ]]; then args+=(-b "$COOKIE_FILE"); fi
  if ! STATUS="$(curl "${args[@]}" "$url" 2>/dev/null)"; then STATUS=000; fi
  [[ "$STATUS" =~ ^[0-9]{3}$ ]] || STATUS=000   # -w already emits 000 on failure; never let it double or mangle
}

# build_table_rows → prints markdown rows: sha | subject (+PR when matchable)
build_table_rows() {
  local sha subject pr slug i t label
  [[ -n "$RANGE" ]] || { echo "| _(live-check-only — no git evidence)_ | | |"; return; }
  [[ -d "$REPO_PATH/.git" ]] || { echo "| _(no git repo at $REPO_PATH — table left to agent)_ | | |"; return; }
  PR_KEYS=(); PR_VALS=()
  slug="$(cd "$REPO_PATH" && git remote get-url origin 2>/dev/null | sed -E 's#.*github.com[:/]##; s#\.git$##')" || slug=""
  if [[ -n "${slug:-}" ]] && command -v gh >/dev/null 2>&1; then
    qlog "build table: joining range commits to merged PRs ($slug)"
    while IFS=$'\t' read -r num oid; do PR_KEYS+=("${oid:0:8}"); PR_VALS+=("#$num"); done < <(
      gh pr list -R "$slug" --state merged --limit 200 --json number,mergeCommit \
        --jq '.[] | [.number, .mergeCommit.oid] | @tsv' 2>/dev/null || true)
  fi
  while IFS= read -r line; do
    sha="${line%% *}"; subject="${line#* }"
    pr=""
    for i in "${!PR_KEYS[@]}"; do [[ "${PR_KEYS[i]}" == "${sha:0:8}" ]] && { pr="${PR_VALS[i]}"; break; }; done
    # ticket seed match: QA_TICKETS "10 — title|#383" pins by PR number
    for t in "${QA_TICKETS[@]:-}"; do
      [[ -z "$t" ]] && continue
      if [[ -n "$pr" && ";${t#*|};" == *";$pr;"* ]]; then subject="T ${t%%|*} — $subject"; fi
    done
    printf '| `%s` | %s | %s |\n' "${sha:0:8}" "${pr:-—}" "$subject"
  done < <(cd "$REPO_PATH" && git log --oneline "$RANGE" 2>/dev/null || echo "BAD-RANGE _range unresolved — fill by hand_")
}

# bundle_scan → prints per-label markdown rows (label | chunks found | verdict)
bundle_scan() {
  local page="${QA_BUNDLE_PAGE#auth:}" bauth=0 chunk hit n vd body
  [[ "$QA_BUNDLE_PAGE" == auth:* ]] && bauth=1
  if [[ "$bauth" == 1 && -z "$COOKIE_FILE" ]]; then
    printf '| _(bundle page %s requires auth — skipped, no cookie)_ | — | SKIP |\n' "$page"
    SKIP_N=$((SKIP_N+1)); return
  fi
  fetch_status_body "$BASE_URL$page" "$bauth"
  local chunks=()
  while IFS= read -r chunk; do chunks+=("$chunk"); done < <(extract_chunks "$TMP_B")
  if [[ ${#chunks[@]} -eq 0 ]]; then
    qlog "bundle: no JS chunks found on $page — not a Next.js-style app or page fetch failed (status $STATUS)"
    printf '| _(no JS chunks on %s — not a Next.js-style app, or page fetch failed)_ | — | SETUP |\n' "$page"
    SETUP_ERR=1; return
  fi
  qlog "bundle: ${#chunks[@]} chunks from $page"
  CHUNK_URLS=("${chunks[@]}"); CHUNK_BODIES=()
  for chunk in "${chunks[@]}"; do
    fetch_status_body "$BASE_URL$chunk" 0
    CHUNK_BODIES+=("$(cat "$TMP_B")")
  done
  for label in "${QA_LABELS_PRESENT[@]:-}"; do
    [[ -z "$label" ]] && continue
    n=0; for body in "${CHUNK_BODIES[@]}"; do grep -qF -- "$label" <<<"$body" && n=$((n+1)); done
    hit="found in $n chunk(s)"; [[ $n -gt 0 ]] && vd="PASS" || vd="FAIL"
    bump "$vd"; printf '| `%s` | %s | %s |\n' "$label" "$hit" "$vd"
  done
  for label in "${QA_LABELS_ABSENT[@]:-}"; do
    [[ -z "$label" ]] && continue
    n=0; for body in "${CHUNK_BODIES[@]}"; do grep -qF -- "$label" <<<"$body" && n=$((n+1)); done
    hit="found in $n chunk(s)"; [[ $n -eq 0 ]] && vd="PASS" || vd="FAIL"
    bump "$vd"; printf '| `%s` | %s | %s |\n' "$label" "$hit (must be 0)" "$vd"
  done
}

TMP_B="$(mktemp)"; trap 'rm -f "$TMP_B"; :' EXIT

selftest() {
  local fails=0
  # parse_row: plain, auth'd, record-only
  parse_row "GET /a?x=1|total=33"
  [[ "$METHOD$AUTH$CHECK" == "GET0total=33" ]] || { echo "parse plain: got M=$METHOD A=$AUTH C=$CHECK"; fails=1; }
  [[ "$PATH_Q" == "/a?x=1" ]] || { echo "parse path: $PATH_Q"; fails=1; }
  parse_row "auth:GET /b|status=200"
  [[ "$AUTH" == 1 && "$CHECK" == "status=200" ]] || { echo "parse auth: A=$AUTH C=$CHECK"; fails=1; }
  parse_row "GET /c"
  [[ "$CHECK" == "" ]] || { echo "parse nocheck: $CHECK"; fails=1; }
  # apply_check verdicts on fixture bodies
  [[ "$(apply_check 200 '' 'status=200')" == *"|PASS" ]] || { echo "status pass"; fails=1; }
  [[ "$(apply_check 401 '' 'status=200')" == *"|FAIL" ]] || { echo "status fail"; fails=1; }
  [[ "$(apply_check 200 '{"total":33}' 'total=33')" == *"|PASS" ]] || { echo "total pass"; fails=1; }
  [[ "$(apply_check 200 '{"total":34}' 'total=33')" == *"|FAIL" ]] || { echo "total fail"; fails=1; }
  [[ "$(apply_check 200 '{"total":207}' 'total')" == "total=207|RECORD" ]] || { echo "total record"; fails=1; }
  [[ "$(apply_check 200 'has wa.me inside' 'present=wa.me')" == *"|PASS" ]] || { echo "present pass"; fails=1; }
  [[ "$(apply_check 200 'clean' 'absent=topAgents')" == *"|PASS" ]] || { echo "absent pass"; fails=1; }
  [[ "$(apply_check 200 'topAgents here' 'absent=topAgents')" == *"|FAIL" ]] || { echo "absent fail"; fails=1; }
  [[ "$(apply_check 200 'x' 'bogus=1')" == *"|FAIL" ]] || { echo "unknown check fail-closed"; fails=1; }
  # record-only total on a non-JSON 200 is FAIL, never green baseline evidence
  [[ "$(apply_check 200 '<html>login page</html>' 'total')" == *"|FAIL" ]] || { echo "non-JSON total fail-closed"; fails=1; }
  [[ "$(apply_check 200 '{"total":7}' 'total')" == "total=7|RECORD" ]] || { echo "JSON total records"; fails=1; }
  # real network failure (dead local port) yields STATUS exactly 000 —
  # catches the double-000 / mangled-status fail-open class
  local dead
  dead="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
  fetch_status_body "http://127.0.0.1:$dead/x" 0
  [[ "$STATUS" == "000" ]] || { echo "dead-port status: '$STATUS'"; fails=1; }
  [[ ! -s "$TMP_B" ]] || { echo "dead-port body not empty"; fails=1; }
  # network failure is FAIL, never a PASS on absent=
  [[ "$(apply_check 000 '' 'absent=topAgents')" == "request failed (no response — network/timeout)|FAIL" ]] || { echo "000 fail-closed"; fails=1; }
  [[ "$(apply_check '' 'stale body' 'present=x')" == "request failed (no response — network/timeout)|FAIL" ]] || { echo "empty status fail-closed"; fails=1; }
  # labels may contain '|' — verdict split takes the LAST field
  split_verdict "found: Precio | m²|PASS"
  [[ "$VD" == "PASS" && "$EV" == "found: Precio | m²" ]] || { echo "split_verdict pipe-safe: V=$VD E=$EV"; fails=1; }
  # malformed rows (no METHOD /path) never fetch
  parse_row "GET|status=200"
  [[ -z "$PATH_Q" && "$METHOD" == "MALFORMED" ]] || { echo "malformed row: P=$PATH_Q M=$METHOD"; fails=1; }
  # chunk extraction across bundler families; zero chunks is detectable
  local fx; fx="$(mktemp)"
  printf '<script src="/_next/static/chunks/a.js"></script><script src="/assets/b.js"></script>' > "$fx"
  [[ "$(extract_chunks "$fx" | wc -l | tr -d ' ')" == "2" ]] || { echo "extract_chunks families"; fails=1; }
  extract_chunks "$fx" | grep -q '^/' || { echo "extract_chunks keeps leading slash"; fails=1; }
  : > "$fx"
  [[ -z "$(extract_chunks "$fx")" ]] || { echo "extract_chunks empty"; fails=1; }
  rm -f "$fx"
  # build_table_rows on a throwaway repo (no gh, no network)
  local t; t="$(mktemp -d)"
  ( cd "$t" && git init -q . && git config user.name "QA fixture" && git config user.email qa@example.invalid && git commit -qm "zero" --allow-empty && git commit -qm "one" --allow-empty && git commit -qm "two (#383)" --allow-empty ) >/dev/null 2>&1
  REPO_PATH="$t"; RANGE="HEAD~2..HEAD"
  local rows; rows="$(build_table_rows)"
  grep -qF '#383' <<<"$rows" || { echo "build table keeps subject: $rows"; fails=1; }
  [[ "$(wc -l <<<"$rows" | tr -d ' ')" == "2" ]] || { echo "build table rows: $(wc -l <<<"$rows")"; fails=1; }
  rm -rf "$t"
  # live-loop e2e: run THIS script as a subprocess against a local HTTP fixture —
  # parse -> fetch -> apply_check -> split_verdict -> bump -> render, offline.
  local srv port pid fx out rc
  srv="$(mktemp -d)"; fx="$(mktemp)"
  printf '{"total":5}' > "$srv/a.json"; printf 'hello' > "$srv/b.json"
  { printf 'QA_PATHS=()\nQA_API=(\n  "GET /a.json|total=5"\n  "GET /b.json|absent=nope"\n  "auth:GET /a.json|status=200"\n  "GET|status=200"\n)\nQA_LABELS_PRESENT=()\nQA_LABELS_ABSENT=()\nQA_TICKETS=()\n'; } > "$fx"
  t2="$(mktemp -d)"
  ( cd "$t2" && git init -q . && git config user.name "QA fixture" && git config user.email qa@example.invalid && git commit -qm z --allow-empty && git commit -qm y --allow-empty ) >/dev/null 2>&1
  # Bind once. A fixed sleep races slow runner startup, and selecting a
  # port with a separate socket can hand our test requests to another server.
  export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
  python3 -u - "$srv" >"$srv/port" 2>"$srv/requests.log" <<'PYHTTP' &
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from functools import partial
import sys

handler = partial(SimpleHTTPRequestHandler, directory=sys.argv[1])
with ThreadingHTTPServer(("127.0.0.1", 0), handler) as httpd:
    print(httpd.server_port)
    httpd.serve_forever()
PYHTTP
  pid=$!
  local ready=0 deadline=$((SECONDS + 60))
  while (( SECONDS < deadline )) && kill -0 "$pid" 2>/dev/null; do
    if [[ -s "$srv/port" ]] && read -r port < "$srv/port" &&
       [[ "$port" =~ ^[0-9]+$ ]] &&
       [[ "$(curl -fsS --max-time 3 "http://127.0.0.1:$port/a.json" 2>/dev/null)" == '{"total":5}' ]]; then
      ready=1
      break
    fi
    sleep 0.2
  done
  if [[ $ready != 1 ]]; then
    echo "qa-report selftest: loopback server failed readiness" >&2
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -rf "$srv" "$t2" "$fx"
    exit 1
  fi
  out="$(mktemp)"
  fx3="$(mktemp)"; printf 'QA_PATHS=(\n  "auth:/search"\n)\nQA_API=(\n  "auth:GET /a.json|total=5"\n)\nQA_LABELS_PRESENT=()\nQA_LABELS_ABSENT=()\nQA_TICKETS=()\n' > "$fx3"
  out3="$(mktemp)"; rc3=0
  bash "$0" --repo "$t2" --range "HEAD~1..HEAD" --base-url "http://127.0.0.1:$port" --config "$fx3" --out "$out3" >/dev/null 2>&1 || rc3=$?
  [[ "$rc3" == 4 ]] || { echo "e2e auth-health+auth-api no-cookie exit 4 (got $rc3)"; fails=1; }
  grep -qF 'skipped (no cookie — a 307 proves' "$out3" || { echo "auth health skip row"; fails=1; }
  rm -f "$fx3" "$out3"
  fx2="$(mktemp)"; printf 'QA_PATHS=()\nQA_API=(\n  "auth:GET /a.json|total=5"\n)\nQA_LABELS_PRESENT=()\nQA_LABELS_ABSENT=()\nQA_TICKETS=()\n' > "$fx2"
  out2="$(mktemp)"; rc2=0
  bash "$0" --repo "$t2" --range "HEAD~1..HEAD" --base-url "http://127.0.0.1:$port" --config "$fx2" --out "$out2" >/dev/null 2>&1 || rc2=$?
  [[ "$rc2" == 4 ]] || { echo "e2e all-skip exit 4 (got $rc2)"; fails=1; }
  rm -f "$fx2" "$out2"
  rc=0
  bash "$0" --repo "$t2" --range "HEAD~1..HEAD" --base-url "http://127.0.0.1:$port" --config "$fx" --out "$out" >/dev/null 2>&1 || rc=$?
  local snapshot_config snapshot_report before after snapshot_rc
  snapshot_config="$(mktemp)"; snapshot_report="$(mktemp)"
  printf 'QA_REUSE_PUBLIC_GET=1\nQA_API=(
"GET /a.json|status=200"
"GET /a.json|total=5"
"GET /b.json|present=hello"
)
' > "$snapshot_config"
  before=$(grep -cF '"GET /a.json ' "$srv/requests.log" || true)
  snapshot_rc=0
  bash "$0" --base-url "http://127.0.0.1:$port" --config "$snapshot_config" --out "$snapshot_report" >/dev/null 2>&1 || snapshot_rc=$?
  after=$(grep -cF '"GET /a.json ' "$srv/requests.log" || true)
  [[ "$snapshot_rc" == 0 && $((after - before)) == 1 ]] || { echo "e2e adjacent GET checks must share one live response"; fails=1; }
  grep -qF 'Totals: 3 pass · 0 fail' "$snapshot_report" || { echo "e2e shared GET checks must each record a verdict"; fails=1; }
  rm -f "$snapshot_config" "$snapshot_report"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -qF 'total=5 (want 5) | PASS' "$out" || { echo "e2e pinned total row"; grep -F "/a.json" "$out" || true; fails=1; }
  grep -qF 'absent: nope | PASS' "$out" || { echo "e2e absent row"; fails=1; }
  grep -qF 'MALFORMED' "$out" || { echo "e2e malformed row"; fails=1; }
  grep -qF 'auth row — no cookie jar supplied | SKIP' "$out" || { echo "e2e auth-skip row"; fails=1; }
  grep -qF 'Totals: 2 pass · 1 fail · 0 record · 1 skipped (no cookie)' "$out" || { echo "e2e totals"; fails=1; }
  [[ "$rc" == 1 ]] || { echo "e2e exit rc=$rc (want 1 on FAIL row)"; fails=1; }
  rm -rf "$srv" "$t2" "$fx" "$out"
  if [[ $fails -eq 0 ]]; then echo "qa-report selftest: OK"; exit 0; fi
  echo "qa-report selftest: FAILURES above"; exit 1
}
[[ "$SELFTEST" == 1 ]] && selftest

# --- assemble ---

# --repo is optional for live-check-only mode (HTTP checks don't need a
# clone); required only when git evidence tables are wanted
if [[ -z "$RANGE" && -n "$CONFIG" ]]; then
  : # live-check-only: no repo, no range — just run the HTTP matrix
elif [[ -d "$REPO_PATH" && -n "$RANGE" ]]; then
  : # full mode: git evidence + live checks
else
  echo "qa-report: need --repo + --range (for git evidence) or --config (for live checks only)" >&2; exit 2
fi
if [[ -n "$CONFIG" ]]; then
  [[ -f "$CONFIG" ]] || { echo "qa-report: config not found: $CONFIG" >&2; exit 2; }
  # shellcheck disable=SC1090
  source "$CONFIG"
fi
GEN_TS="$(date -u +%Y-%m-%dT%H:%MZ)"
[[ -n "$TITLE" ]] || TITLE="QA Hand-off Report"

emit() {
  echo "# $TITLE"
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| **Generated** | $GEN_TS (UTC) — by rig \`qa-report.sh\`; every evidence row below executed at generation time |"
  echo "| **Repo / range** | \`$REPO_PATH\` · \`$RANGE\` |"
  [[ -n "$BASE_URL" ]] && echo "| **Base URL** | $BASE_URL |"
  if [[ -n "$COOKIE_FILE" ]]; then
    echo "| **Cookie** | by path: \`$COOKIE_FILE\` — contents never embedded |"
  else
    echo "| **Cookie** | — (public checks only) |"
  fi
  echo
  echo "> **Provenance legend** — \`PASS/FAIL\` rows ran live at generation (FRESH)."
  echo "> \`RECORD\` rows quote live values with no expectation (baseline evidence)."
  echo "> \`AGENT\` blocks are judgment sections for the requesting agent to fill; they carry no verdict until a human or live re-run provides one."
  echo
  echo "## 1. Build / merge table"
  echo
  echo "| Commit | PR | Subject |"
  echo "|---|---|---|"
  build_table_rows
  echo
  if [[ -n "$BASE_URL" ]]; then
    echo "## 2. Environment health"
    echo
    echo "| Path | Mode | Status |"
    echo "|---|---|---|"
    for p in "${QA_PATHS[@]:-}"; do
      [[ -z "$p" ]] && continue
      mode="public"; [[ "$p" == auth:* ]] && { mode="auth"; p="${p#auth:}"; }
      if [[ "$mode" == "auth" && -z "$COOKIE_FILE" ]]; then
        SKIP_N=$((SKIP_N+1))
        echo "| \`$p\` | auth | skipped (no cookie — a 307 proves the gate, not the page) |"
        continue
      fi
      fetch_status_body "$BASE_URL$p" "$([[ $mode == auth ]] && echo 1 || echo 0)"
      bump "$([[ "$STATUS" == 2* || "$STATUS" == 3* ]] && echo PASS || echo FAIL)"
      echo "| \`$p\` | $mode | $STATUS |"
    done
    echo
    echo "## 3. API evidence (executable spec)"
    echo
    if [[ "$QA_REUSE_PUBLIC_GET" == 1 ]]; then
      echo "> Adjacent checks for the same public GET share one live response."
      echo
    fi
    echo "| Method | Path | Check | Evidence | Verdict |"
    echo "|---|---|---|---|---|"
    local shared_get_path=""
    for row in "${QA_API[@]:-}"; do
      [[ -z "$row" ]] && continue
      parse_row "$row"
      if [[ -z "$PATH_Q" ]]; then
        shared_get_path=""
        EV="unparseable row (expected '[auth:]METHOD /path|check'): $row"; VD="FAIL"
      elif [[ "$AUTH" == 1 && -z "$COOKIE_FILE" ]]; then
        shared_get_path=""
        EV="auth row — no cookie jar supplied"; VD="SKIP"
      else
        if [[ "$QA_REUSE_PUBLIC_GET" == 1 && "$METHOD" == GET && "$AUTH" == 0 ]]; then
          if [[ "$shared_get_path" != "$PATH_Q" ]]; then
            fetch_status_body "$BASE_URL$PATH_Q" "$AUTH"
            shared_get_path="$PATH_Q"
          fi
        else
          shared_get_path=""
          fetch_status_body "$BASE_URL$PATH_Q" "$AUTH"
        fi
        split_verdict "$(apply_check "$STATUS" "$(cat "$TMP_B")" "$CHECK")"
      fi
      case "$VD" in SKIP) SKIP_N=$((SKIP_N+1)) ;; *) bump "$VD" ;; esac
      echo "| $METHOD | \`$PATH_Q\` | ${CHECK:-record} | $EV | $VD |"
    done
    echo
    if [[ -n "$QA_BUNDLE_PAGE" && ( ${#QA_LABELS_PRESENT[@]} -gt 0 || ${#QA_LABELS_ABSENT[@]} -gt 0 ) ]]; then
      echo "## 4. Client bundle labels (SPA surfaces — never in raw HTML)"
      echo
      echo "| Label | Evidence | Verdict |"
      echo "|---|---|---|"
      bundle_scan
      echo
    fi
    echo "## 5. Re-execution quick reference"
    echo
    echo '```bash'
    echo "# Regenerate this report (evidence re-runs live):"
    echo "#   ~/turbo-rig/scripts/qa-report.sh --repo $REPO_PATH --range '$RANGE' --base-url '$BASE_URL' \\"
    echo "#     --config '$CONFIG'${COOKIE_FILE:+ --cookie-file '$COOKIE_FILE'}"
    echo
    for row in "${QA_API[@]:-}"; do
      [[ -z "$row" ]] && continue
      parse_row "$row"
      if [[ "$AUTH" == 1 ]]; then echo "curl -s -b \$COOKIE_FILE \"$BASE_URL$PATH_Q\"   # ${CHECK:-record}"
      else echo "curl -s \"$BASE_URL$PATH_Q\"   # ${CHECK:-record}"; fi
    done
    echo '```'
    echo
  fi
  echo "## 6. Per-ticket test cases — AGENT"
  echo
  echo "> For each ticket: original problem → table of | ID | Case | Expected | Evidence | Status |."
  echo "> Mark evidence FRESH only if this report's sections 2–4 cover it; everything else is QA RE-EXECUTE."
  echo
  echo "## 7. Known issues & exclusions — AGENT"
  echo
  echo "> Residuals, out-of-scope notes, do-not-file-as-new items."
  echo
  echo "## 8. Suggested QA acceptance scope — AGENT"
  echo
  echo "> Minimum re-execution set for sign-off."
  echo
  echo "---"
  echo
  echo "*Totals: $PASS_N pass · $FAIL_N fail · $REC_N record$([[ $SKIP_N -gt 0 ]] && echo " · $SKIP_N skipped (no cookie)") · generated $GEN_TS · rig qa-report.sh*"
}

if [[ -n "$OUT" ]]; then emit > "$OUT"; qlog "report written: $OUT ($PASS_N pass / $FAIL_N fail / $REC_N record)"
else emit; qlog "($PASS_N pass / $FAIL_N fail / $REC_N record)"; fi

if [[ $SETUP_ERR == 1 ]]; then
  qlog "setup error: see SETUP row(s) above"
  exit 2
fi
[[ $FAIL_N -eq 0 ]] || exit 1
if [[ $((PASS_N + REC_N)) -eq 0 && $SKIP_N -gt 0 ]]; then
  qlog "nothing executed — $SKIP_N row(s) skipped (no cookie); not a green sweep"
  exit 4
fi
exit 0
