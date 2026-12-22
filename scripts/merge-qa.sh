#!/usr/bin/env bash
# rig-log (spec §5.9): one outcome line per run — appended at exit via trap
mq_rig_log() { local rc="${1:-0}"
  # exit 1 = "flagged reports" = a successful run that did its job (the signal
  # carries the FLAGGED count) — only rc>=2 is a real failure
  local sig="${FOUND:+$FOUND report(s), ${FLAGGED:-0} flagged}"   # inner default: set -u safe even if FOUND alone is ever set
  [[ -n "$sig" ]] || sig="early exit (pre-run guards)"
  bash "$(dirname "${BASH_SOURCE[0]}")/rig-log.sh" task-10-merge-qa \
    "$([[ $rc -le 1 ]] && echo ok || echo fail)" "$sig" \
    || echo "merge-qa: WARNING rig-log append failed (measurement gap for this run)" >&2; }
# merge-qa.sh — automatic QA reports for merged PRs.
#
# Trigger: a merge. For every PR merged since the last run (per-repo state
# file), assemble the QA record — what was done, and how the tests went:
#
#   1. identity    gh: PR number/title/merger/merge-commit/files, merged-at
#   2. gate record the append-only gate log: every run for that PR —
#                  reviewer, verdict, tokens, cost, duration, trajectory
#   3. live checks configs/<repo>-qa.conf + scripts/qa-report.sh, re-run
#                  against the deployed app post-merge (auth rows skip
#                  cleanly when no --cookie-file; automation carries none)
#
# Reports land in <rig>/qa/<repo>/<date>-pr<N>.md + a row in qa/INDEX.md —
# git-versioned, so they're backed up with the repo and easy to find.
# State: ~/.local/state/turbo-rig/merge-qa.state (per-repo last merge ts).
#
# Usage:
#   merge-qa.sh --all                    every repos.txt slug
#   merge-qa.sh --repo owner/name        one repo
#   merge-qa.sh --repo owner/name --pr N   re-report one merged PR
#   merge-qa.sh --all --cookie-file F    full auth matrix for live checks
#   merge-qa.sh --all --force            re-report PRs already processed
#   merge-qa.sh --selftest               offline fixtures
#
# Exit codes: 0 = nothing new / all reports clean · 1 = ≥1 report flags a
# finding (live FAIL, live-check setup error, or merged with an outstanding
# REVISE) · 2 = setup error. UNGATED merges are notes, not flags — branch-mode
# gating evidence lives in PR gate comments.
# First run on a repo backfills 7 days (override: MERGE_QA_BACKFILL_HOURS).

set -euo pipefail

RIG="$(cd "$(dirname "$0")/.." && pwd)"
REPOS_TXT="$RIG/repos.txt"
STATE_FILE="${RIG_STATE_DIR:-$HOME/.local/state/turbo-rig}/merge-qa.state"
QA_DIR="$RIG/qa"
MODE="" PR="" COOKIE_FILE="" FORCE=0 SELFTEST=0

usage() { sed -n '/^# Usage:/,/^# Exit codes:/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }
needval() { [[ -n "${2:-}" ]] || { echo "merge-qa: $1 needs a value" >&2; exit 2; } }
mlog() { echo "MQA · $*" >&2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all) MODE=all; shift ;;
    --repo) needval "$1" "${2:-}"; MODE="$2"; shift 2 ;;
    --pr) needval "$1" "${2:-}"; PR="$2"; shift 2 ;;
    --cookie-file) needval "$1" "${2:-}"; COOKIE_FILE="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --selftest) SELFTEST=1; shift ;;
    -h|--help) usage ;;
    *) echo "merge-qa: unknown flag $1" >&2; exit 2 ;;
  esac
done
[[ -n "$MODE" || "$SELFTEST" == 1 ]] || { echo "merge-qa: pick --all or --repo owner/name" >&2; exit 2; }
if [[ -n "$PR" ]] && { [[ ! "$MODE" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || [[ ! "$PR" =~ ^[1-9][0-9]*$ ]]; }; then
  echo "merge-qa: --pr requires --repo owner/name and a positive PR number" >&2
  exit 2
fi

# local-clone resolution for qa-report build tables (env-overridable).
# Live HTTP checks DON'T need a clone — they hit production URLs from the
# config. The clone only enriches the report with git-merge evidence.
# Use explicit mappings or look in the standard checkout locations.
local_clone() {
  local short="${1##*/}" root="${2:-$HOME}" mapping candidate
  for mapping in ${RIG_CLONES:-}; do
    [[ "$mapping" == "$1="* ]] || continue
    candidate="${mapping#*=}"
    if [[ -n "$candidate" && -e "$candidate/.git" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  # env override: SHORT_NAME_LOCAL (e.g., SAMPLE_APP_LOCAL, EXAMPLE_SITE_LOCAL);
  # strip dots and anything bash can't use in a variable name
  local var="$(echo "$short" | tr '[:lower:]' '[:upper:]' | tr '-' '_' | tr -cd 'A-Z_0-9')_LOCAL"
  # bash variable names cannot start with a digit — prefix with R_
  [[ "$var" =~ ^[0-9] ]] && var="R_$var"
  [[ -n "$var" && "$var" != "_LOCAL" && "$var" != "R__LOCAL" ]] && [[ -n "${!var:-}" ]] && { echo "${!var}"; return; }
  if [[ "$short" == turbo-rig && -n "${RIG_LOCAL:-}" ]]; then
    printf '%s\n' "$RIG_LOCAL"
    return
  fi
  for candidate in "$root/src/$short" "$root/$short"; do
    if [[ -e "$candidate/.git" ]]; then printf '%s\n' "$candidate"; return; fi
  done
  if [[ "$short" == turbo-rig && -e "$root/rig/.git" ]]; then
    printf '%s\n' "$root/rig"
  fi
  return 0
}
short_name() { echo "${1##*/}"; }

# state helpers: <slug> <iso-ts>
state_get() {
  [[ ! -f "$STATE_FILE" ]] || awk -v key="$1=" 'index($0,key)==1 {value=substr($0,length(key)+1); seen=1} END {if (seen) print value}' "$STATE_FILE"
}
state_set() {
  mkdir -p "$(dirname "$STATE_FILE")" && touch "$STATE_FILE" || return 1
  local tmp
  tmp="$(mktemp "$STATE_FILE.XXXXXX")" || return 1
  if awk -v key="$1=" -v value="$2" 'index($0,key)!=1; END {print key value}' "$STATE_FILE" > "$tmp" &&
    mv -f "$tmp" "$STATE_FILE"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# new_watermark <prs-tsv> <latest-in-batch> -> ts to persist
# At/over the fetch limit the list is likely truncated: hold at the batch-oldest
# so the next run re-covers anything stranded beyond the limit.
new_watermark() {
  local prs="$1" latest="$2" n oldest
  n="$(grep -c . <<<"$prs" || true)"
  if [[ "$n" -ge 100 ]]; then
    oldest="$(cut -f5 <<<"$prs" | sort | head -1)"
    echo "${oldest:-$latest}"
  else
    echo "${latest:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  fi
}

# infer_live_exit <qa-report-output> -> 0 pass · 1 fail · 4 nothing-executed (all skipped)
#                                                             · 5 partial (passed, some skipped) · 2 no report
# Anchored to the Totals line — never claims PASS without at least one executed check.
infer_live_exit() {
  local f="$1" line pass fail
  [[ -n "$f" && -f "$f" ]] || { echo 2; return; }
  line="$(grep -F 'Totals:' "$f" | tail -1)"
  if [[ -z "$line" ]]; then echo 2; return; fi
  pass="$(sed -n 's/.*Totals: \([0-9][0-9]*\) pass.*/\1/p' <<<"$line")"
  fail="$(sed -n 's/.*· \([0-9][0-9]*\) fail.*/\1/p' <<<"$line")"
  rec="$(sed -n 's/.*· \([0-9][0-9]*\) record.*/\1/p' <<<"$line")"
  pass="${pass:-0}"; fail="${fail:-0}"; rec="${rec:-0}"
  if grep -qE '\| FAIL \|' "$f"; then echo 1; return; fi
  if [[ "$fail" != 0 ]]; then echo 1
  elif [[ "$((pass + rec))" != 0 ]]; then
    if grep -q 'skipped' <<<"$line"; then echo 5; else echo 0; fi
  else echo 4
  fi
}

# build_head_conflicts <rig-dir> <outfile>
# One PARALLEL pre-pass per run: every repos.txt slug's recent merged PRs
# (number, head). A (number, head) pair owned by 2+ DISTINCT slugs is a
# genuine cross-claim conflict; those pairs — and only those — disqualify
# the head-branch alias. gh failures degrade to that repo's absence (the
# same 50-PR window merge-qa itself trusts) and are logged, never silent.
# TRUST BOUNDARY (stated, not hidden): the map vouches "unique within
# repos.txt" — repos outside the list are invisible to merge-qa entirely
# (their PRs never generate reports), but their WORKTREES' gate rows share
# this per-plane log. A same-named worktree in an unlisted repo colliding
# on number+branch+window is the residual risk; it is strictly narrower
# than the pre-fix alias path, which had the same exposure with NO map.
build_head_conflicts() {
  local rig="$1" out="$2" requested="${3:-}" slug safe
  local tmpdir; tmpdir="$(mktemp -d)"
  # RETURN traps need functrace; enable it locally so cleanup is real
  local -i ft_was=0
  [[ "$(shopt -po functrace 2>/dev/null)" == *on* ]] && ft_was=1
  set -o functrace
  trap 'rm -rf "$tmpdir"' RETURN
  : > "$out"
  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    # collision-proof filename: percent-encode every non-alnum char
    # (o/a vs o__a vs o.a must NEVER share a file — a collision fakes
    # fetched==total and un-blinds the map)
    safe="$(printf '%s' "$slug" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')"
    (
      # each repo writes ITS OWN file (no shared-append races); rows are
      # tagged with the slug so only DISTINCT-owner pairs count as dupes
      if gh pr list -R "$slug" --state merged --limit 50 \
             --json number,headRefName \
             --jq '.[] | select(.headRefName != "") | [.number,.headRefName] | @tsv' \
             > "$tmpdir/$safe.raw" 2>/dev/null \
         && awk -F'\t' -v tag="$slug" '{print $1"\t"$2"\t"tag}' \
              < "$tmpdir/$safe.raw" > "$tmpdir/$safe"; then
        : > "$tmpdir/$safe.ok"    # SUCCESS marker (gh AND awk both ok):
        rm -f "$tmpdir/$safe.raw" # zero merged PRs is a VALID empty
                                  # fetch, not a failure
      else
        : > "$tmpdir/$safe"       # absent entries, logged loudly
        rm -f "$tmpdir/$safe.raw"
        echo "head-conflict map: $slug fetch failed (entries absent)" >&2
      fi
    ) &
  done < <({ grep -v '^#' "$rig/repos.txt" 2>/dev/null || true
             [[ "$requested" != all ]] && printf '%s\n' "$requested" || true
           } | grep '/' | sort -fu || true)
  wait
  for f in "$tmpdir"/*; do
    case "$f" in
      *.ok|*.raw) continue;;          # markers and gh's raw output
                                     # never enter the map
    esac
    [[ -f "$f" ]] || continue
    cat "$f" >> "$out"
  done
  # pairs owned by 2+ DISTINCT slugs
  sort -u "$out" | awk -F'\t' '{key=$1"\t"$2; if (seen[key] && seen[key] != $3) dup[key]=1; seen[key]=$3}
    END {for (k in dup) print k}' > "$out.dups"
  mv "$out.dups" "$out"
  # provenance line: "0 of N" fetched means the map cannot adjudicate —
  # the join reads it and fail-CLOSES the head alias (withhold + stderr)
  local fetched=0 total=0
  for f in "$tmpdir"/*.ok; do
    [[ -f "$f" ]] && fetched=$((fetched+1))
  done
  for f in "$tmpdir"/*; do
    [[ -f "$f" ]] || continue
    case "$f" in *.ok|*.raw) continue;; esac
    total=$((total+1))
  done
  printf 'PROVENANCE\t%s\t%s\n' "$fetched" "$total" >> "$out"
  rm -rf "$tmpdir"
  trap - RETURN
  if [[ $ft_was -eq 0 ]]; then set +o functrace; fi
  return 0
}

# gate-log rows for a PR: target == pr#<N>
# <pr> <logfile> <owner/name> [head-branch] [conflicts-file]
gate_rows_for_pr() { # [mergedAt ISO]
  python3 - "$1" "$2" "$3" "${4:-}" "${5:-}" "${6:-}" "$REPOS_TXT" <<'PY'
import json, re, sys
want = "pr#%s" % sys.argv[1]
slug = sys.argv[3].lower()
head, conflicts_file, merged_at, repos_path = sys.argv[4:]
repo_name = re.compile(r"[a-z0-9_.-]+/[a-z0-9_.-]+")
repos = {slug}
try:
    with open(repos_path, encoding="utf-8") as inventory:
        repos.update(line.strip().lower() for line in inventory if repo_name.fullmatch(line.strip().lower()))
except OSError:
    pass

def legacy_owners(label):
    if "/" in label:
        return {label}
    return {repo for repo in repos
            if label == repo.split("/")[-1] or label.startswith(repo.split("/")[-1] + "-wt-")
            or (repo.endswith("/turbo-rig") and label in {"rig", "turbo-rig-dev"})}

rows = []
try:
    for line in open(sys.argv[2]):
        line = line.strip()
        if not line:
            continue
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if not isinstance(r, dict) or r.get("target") != want:
            continue
        recorded_repo = r.get("gh_repo")
        if recorded_repo is not None:
            # A modern row's repository is authoritative, even when its worktree
            # happens to look like this PR's branch or a legacy alias.
            if isinstance(recorded_repo, str) and recorded_repo.lower() == slug:
                rows.append((r, "repo"))
            continue
        rr = str(r.get("repo") or "")
        owners = legacy_owners(rr.lower())
        if owners:
            if owners == {slug}:
                rows.append((r, "alias"))
        elif head and rr == head:
            # temporal bound: a PR's own gate history lives within
            # [mergedAt - 14d, mergedAt]. Same-named worktrees from an
            # older lane never bleed in. No mergedAt => no bound =>
            # fail closed (never claim rows without their window).
            if not merged_at:
                continue
            try:
                from datetime import datetime, timedelta, timezone
                row_dt = datetime.strptime(
                    str(r.get("ts", ""))[:16], "%Y-%m-%dT%H:%M")
                # gate-log ts is LOCAL (house convention); mergedAt is
                # UTC ("Z") — convert at this ONE comparison point or
                # the window shifts by the plane's offset (the trap
                # which can reuse a PR number)
                mg = datetime.strptime(
                    merged_at[:19].replace("Z", ""),
                    "%Y-%m-%dT%H:%M:%S").replace(
                        tzinfo=timezone.utc).astimezone().replace(
                            tzinfo=None)
                # row ts is minute-truncated; mg carries seconds — a row
                # in the merge minute reads as "after merge" purely from
                # the truncation. Widen the upper edge by one minute.
                if row_dt < mg - timedelta(days=14) \
                        or row_dt > mg + timedelta(minutes=1):
                    print("gate join: %s row %s outside "
                          "[merged-14d, merged] — dropped (temporal "
                          "bound)" % (want, r.get("ts", "?")),
                          file=sys.stderr)
                    continue
            except ValueError:
                print("gate join: %s row clock unparseable — dropped "
                      "(fail closed)" % want, file=sys.stderr)
                continue
            rows.append((r, "head"))   # wt.sh: branch == worktree name ==
                                       # gate-log repo — but the log is
                                       # per-plane and unnamespaced, so a
                                       # same-numbered PR with the same
                                       # branch in ANOTHER repo would
                                       # cross-claim; claimed only after
                                       # the exclusivity check below
except OSError:
    pass

def verdict(r):
    res = str(r.get("result", "")).lstrip()
    if res.startswith("GATE: APPROVED"):
        return "OK"
    if res.startswith("GATE: REVISE"):
        return "REV"
    return "?"

head_rows = [r for r, via in rows if via == "head"]
if head_rows and not conflicts_file:
    # no map was passed (unset/empty): the alias cannot be adjudicated —
    # withhold, never claim unadjudicated
    print("gate join: no conflicts map — head-alias rows WITHHELD for %s "
          "(fail closed)" % want, file=sys.stderr)
    rows = [(r, via) for r, via in rows if via != "head"]
    head_rows = []
# fail closed until provenance proves completeness AND no line is malformed
map_blind = True
map_garbled = False       # sticky: a later PROVENANCE line cannot un-blind
conflicts = set()
if head_rows and conflicts_file:
    try:
        with open(conflicts_file) as fh:
            for line in fh:
                line = line.rstrip("\n")
                if line.startswith("PROVENANCE\t"):
                    _, got, tot = line.split("\t")
                    if int(tot) > 0 and int(got) == int(tot):
                        map_blind = False   # every fetch succeeded
                    continue
                if not line:
                    continue               # blank line from an empty
                                           # per-repo file: absence, not
                                           # corruption
                parts = line.split("\t")
                if len(parts) >= 2:
                    conflicts.add((parts[0], parts[1]))
                else:
                    map_garbled = True    # malformed line: the map is
                                          # untrustworthy, whatever the
                                          # provenance says
    except (OSError, ValueError):
        map_blind = True    # unreadable/garbled map: blind
if head_rows and (map_blind or map_garbled) and conflicts_file:
    # partial fetch (some repos absent) or blind map: withhold — never
    # claim unadjudicated (a missing repos.txt makes tot==0 -> stays
    # blind -> withheld)
    print("gate join: head-conflict map incomplete/blind — head-alias "
          "rows WITHHELD for %s (fail closed)" % want, file=sys.stderr)
    rows = [(r, via) for r, via in rows if via != "head"]
elif head_rows and conflicts_file and (sys.argv[1], head) in conflicts:
    # the pre-pass adjudicated: this (number, head) pair is owned by 2+
    # distinct repos — withhold (never a guess)
    rows = [(r, via) for r, via in rows if via != "head"]

for r, _via in rows:
    print("%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" % (
        r.get("ts", ""), r.get("repo", ""), r.get("reviewer", ""),
        verdict(r), r.get("in") or 0, r.get("out") or 0,
        r.get("cost_usd") or 0, r.get("duration_ms") or 0))
PY
}


# Branch-mode pilot gates publish a source-bound status linking the approval.
# A free-text PR comment alone is never sufficient gate evidence.
gate_app_approval() {
  python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json, re, subprocess, sys
from urllib.parse import quote

repo, number, head, base, merged = sys.argv[1:]
if not re.fullmatch(r"[0-9a-f]{40}", head):
    sys.exit(0)

def get(path):
    return json.loads(subprocess.check_output(
        ["gh", "api", path], stderr=subprocess.DEVNULL, timeout=25))

try:
    prefix = f"repos/{repo}"
    latest = next(row for row in get(f"{prefix}/commits/{head}/status")["statuses"]
                  if row["context"] == "gate-verdict")
    url = latest.get("target_url") or ""
    expected_url = f"https://github.com/{repo}/pull/{number}#issuecomment-"
    comment_id = url[len(expected_url):]
    if (latest["state"] != "success" or not latest.get("created_at") or latest["created_at"] > merged
            or not url.startswith(expected_url) or not re.fullmatch(r"[0-9]+", comment_id)):
        sys.exit(0)
    apps = {check["integration_id"] for rule in get(f"{prefix}/rules/branches/{quote(base, safe='')}")
            if rule["type"] == "required_status_checks"
            for check in rule["parameters"]["required_status_checks"] if check["context"] == "gate-verdict"}
    if len(apps) != 1:
        sys.exit(0)
    expected_app = next(iter(apps))
    if type(expected_app) is not int or expected_app <= 0:
        sys.exit(0)
    comment = get(f"{prefix}/issues/comments/{comment_id}")
    lines = comment["body"].rstrip().splitlines()
    if (comment["html_url"] == url and comment["issue_url"] == f"https://api.github.com/{prefix}/issues/{number}"
            and (comment.get("performed_via_github_app") or {}).get("id") == expected_app
            and comment["updated_at"] <= merged
            and [line for line in lines if line.startswith("gated-head:")] == [f"gated-head: {head}"]
            and [line for line in lines if line.startswith("VERDICT:")] == ["VERDICT: APPROVED"]
            and lines[-1] == "VERDICT: APPROVED"):
        print(url)
except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, StopIteration):
    pass
PY
}


# render_report <slug> <outdir> <number> <title> <merger> <mergedAt> <sha> <files> <logfile> <gateExit> <liveExit> <liveFile> [head]
render_report() {
  local slug="$1" out="$2" n="$3" title="$4" merger="$5" merged="$6" sha="$7" files="$8"
  local logfile="$9" live_exit="${10}" live_file="${11}" head="${12:-}" gate_url="${13:-}"
  local short; short="$(short_name "$slug")"
  mkdir -p "$(dirname "$out")"
  local rows final rounds tokens cost
  # the truncation note counts temporal drops from the REAL join's stderr
  # (map passed through), so it can never claim truncation for rows that
  # were actually withheld by the fail-closed map check
  local bound_note=""
  if [[ -n "${head:-}" ]]; then
    bound_note="$(gate_rows_for_pr "$n" "$logfile" "$slug" "$head" "${CONFLICTS_FILE:-}" "$merged" 2>&1 >/dev/null | grep -c 'temporal bound' || true)"
    [[ "${bound_note:-0}" -gt 0 ]] && bound_note=" (${bound_note} older run(s) outside the 14-day window — truncated)" || bound_note=""
  fi
  rows="$(gate_rows_for_pr "$n" "$logfile" "$slug" "$head" "${CONFLICTS_FILE:-}" "$merged" || true)"
  rounds="$(grep -c . <<<"$rows" || true)"
  final="UNGATED"
  if [[ "${rounds:-0}" -gt 0 ]]; then
    final="$(tail -1 <<<"$rows" | cut -f4)"
  elif [[ -n "$gate_url" ]]; then
    final="OK"
  fi
  tokens="$(awk -F'\t' '{t+=$5+$6} END{printf "%.1fK", t/1000}' <<<"$rows")"
  cost="$(awk -F'\t' '{t+=$7} END{printf "%.2f", t}' <<<"$rows")"
  {
    echo "# Merge QA — ${short} #${n} — ${title}"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| **Merged** | ${merged} by ${merger} · merge \`${sha:0:8}\` · ${files} files |"
    if [[ -n "$gate_url" && "${rounds:-0}" -eq 0 ]]; then
      echo "| **Gate** | **APPROVED** · exact-head Gate App evidence |"
    else
      echo "| **Gate** | ${rounds} run(s) · final **${final}** · ~${tokens} tokens · \$${cost} API-equiv${bound_note:-} |"
    fi
    if [[ -z "${live_file:-}" ]]; then
      echo "| **Live checks** | not configured for this repo |"
    else
      local live_label
      case "$live_exit" in
        0) live_label="PASS (see below)" ;;
        1) live_label="**FAIL — see red rows below**" ;;
        2) live_label="setup error — see report" ;;
        4) live_label="not executed — auth matrix needs a cookie" ;;
        5) live_label="PARTIAL — public rows PASS · auth rows skipped (re-run: --cookie-file)" ;;
        *) live_label="no verdict" ;;
      esac
      echo "| **Live checks** | $live_label |"
    fi
    echo "| **Generated** | $(date -u +%Y-%m-%dT%H:%MZ) by rig merge-qa.sh |"
    echo
    echo "## Gate record (append-only log)"
    echo
    if [[ -n "$gate_url" && "${rounds:-0}" -eq 0 ]]; then
      echo "[Exact-head Gate App approval]($gate_url)"
    elif [[ "${rounds:-0}" -eq 0 ]]; then
      echo "> No gate runs logged for pr#${n}. Branch-mode runs (main..HEAD in a"
      echo "> worktree) are not PR-attributable in the log — if this PR was gated"
      echo "> that way, the evidence lives in its PR gate comments on GitHub."
    else
      echo "| ts | reviewer | verdict | in | out | cost | dur |"
      echo "|---|---|---|---|---|---|---|"
      while IFS=$'\t' read -r ts _repo reviewer rev _in _out _c _d; do
        local label
        case "$rev" in OK) label=PASS ;; REV) label=REVISE ;; *) label='?' ;; esac
        echo "| ${ts} | ${reviewer} | ${rev} — $label | ${_in} | ${_out} | \$${_c} | $((_d / 1000))s |"
      done <<<"$rows"
    fi
    echo
    if [[ -n "$live_file" && -f "$live_file" ]]; then
      echo "## Post-merge live checks (qa-report.sh)"
      echo
      cat "$live_file"
    else
      echo "## Post-merge live checks"
      echo
      echo "> No live matrix configured for ${short} (add \`configs/${short}-qa.conf\` to enable)."
    fi
    echo
    echo "## Verdict"
    echo
    local flags=() notes=()
    [[ "$final" == "REV" ]] && flags+=("merged with an outstanding **REVISE**")
    [[ "$final" == "?" ]] && flags+=("final gate verdict **unparseable** in the log — inspect rows below")
    [[ "$live_exit" == "1" ]] && flags+=("live checks **FAILED**")
    [[ "$live_exit" == "2" ]] && flags+=("live-check harness **ERRORED** (setup) — re-run merge-qa; not clean")
    [[ "$live_exit" == "4" || "$live_exit" == "5" ]] && notes+=("live checks incomplete (no cookie) — re-run with --cookie-file for the full matrix")
    if [[ ${#flags[@]} -eq 0 ]]; then
      local live_word
      case "$live_exit" in
        0) live_word="live checks green" ;;
        4) live_word="live checks not executed (no cookie)" ;;
        5) live_word="live checks PARTIAL — public rows green, auth rows skipped" ;;
        3|"") live_word="live checks not configured for this repo" ;;
        *) live_word="live checks outcome unverified (live_exit=$live_exit)" ;;
      esac
      if [[ "$final" == "UNGATED" ]]; then
        echo "**INCOMPLETE** — no PR-attributed gate runs. Check PR comments for branch evidence. Live status — $live_word."
      elif [[ "$live_exit" != 0 || ! -s "$live_file" ]]; then
        echo "**INCOMPLETE** — gate approved. Live evidence missing or partial ($live_word)."
      else
        echo "**✅ CLEAN** — merged, gate-approved, ${live_word}."
      fi
    else
      printf '**⚠️ FLAGGED** — %s\n' "${flags[*]}"
    fi
    if [[ ${#notes[@]} -gt 0 ]]; then printf '\n> Note: %s\n' "${notes[*]}"; fi
  } > "$out"
  # INDEX row (idempotent per repo#N)
  local idx="$QA_DIR/INDEX.md" row
  mkdir -p "$QA_DIR"
  [[ -f "$idx" ]] || printf '# Merge QA index (append-order; newest at bottom)\n\n| Date | Repo #PR | Gate | Live | Report |\n|---|---|---|---|---|\n' > "$idx"
  local g="UNGATED" l="n/a"
  [[ "$final" == "OK" ]] && g="APPROVED"
  [[ "$final" == "REV" ]] && g="REVISE!"
  case "$live_exit" in 0) l="PASS" ;; 1) l="FAIL!" ;; 2) l="setup" ;; 4) l="no-cookie" ;; 5) l="partial" ;; esac
  local rel; rel="$(python3 -c "import os.path,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))" "$out" "$QA_DIR")"
  row="| ${merged%%T*} | ${short} #${n} | ${g} | ${l} | [report](${rel}) |"
  local key=" ${short} #${n} "
  if awk -F '|' -v key="$key" '$3 != key' "$idx" > "$idx.tmp"; then
    # sanity guard: never replace the index with a dramatically smaller temp.
    # 2026-10-31 23:13 a truncated temp write (disk-full window) replaced
    # 626 lines with 6 — history only survived in git. Refusing the swap
    # costs a temporary duplicate row (self-healing: the exact-column filter removes all
    # rows for the key on the next clean swap); losing the index costs history.
    local rows tmp_rows
    rows=$(wc -l < "$idx" 2>/dev/null | tr -d ' ' || echo 0)
    tmp_rows=$(wc -l < "$idx.tmp" 2>/dev/null | tr -d ' ' || echo 0)
    if (( rows > 20 && tmp_rows * 2 < rows )); then
      echo "merge-qa: INDEX swap REFUSED — temp $tmp_rows lines vs index $rows (truncated write?); appending without dedupe" >&2
    else
      # atomic rename, not a re-write: cat > idx can itself tear under disk-full
      mv -f "$idx.tmp" "$idx" || echo "merge-qa: INDEX swap mv failed — index kept intact, appending without dedupe" >&2
    fi
  fi
  rm -f "$idx.tmp"; echo "$row" >> "$idx"
}

process_repo() { # <slug> -> sets FOUND/FLAGGED
  local slug="$1" since backfill latest prs fields row
  fields=number,title,mergedBy,mergeCommit,mergedAt,changedFiles,headRefName,headRefOid,baseRefName
  row='[.number, .title, (.mergedBy.login // "unknown"), .mergeCommit.oid, .mergedAt, .changedFiles, (.headRefName // "-"), .headRefOid, .baseRefName] | @tsv'
  if [[ -n "$PR" ]]; then
    prs="$(gh pr view "$PR" -R "$slug" --json "$fields,state" \
        --jq "select(.state == \"MERGED\") | $row")" && [[ -n "$prs" ]] || {
      mlog "$slug #$PR: failed to read a merged PR"
      return 2
    }
  else
    backfill="${MERGE_QA_BACKFILL_HOURS:-168}"
    since=""
    [[ "$FORCE" != 1 ]] && since="$(state_get "$slug")"
    [[ -n "$since" ]] || since="$(date -u -v-${backfill}H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-${backfill} hours" +%Y-%m-%dT%H:%M:%SZ)"
    prs="$(gh pr list -R "$slug" --state merged --limit 100 --json "$fields" \
          --jq ".[] | select(.mergedAt >= \"$since\") | $row" 2>/dev/null)" || {
      mlog "$slug: gh query failed — watermark held, will retry next run"
      return 0
    }
  fi
  if [[ -z "$prs" ]]; then mlog "$slug: no merges since $since"; return 0; fi
  local short clone conf
  short="$(short_name "$slug")"; clone="$(local_clone "$slug")"; conf="$RIG/configs/${short}-qa.conf"
  local n title merger sha merged files head head_sha base
  while IFS=$'\t' read -r n title merger sha merged files head head_sha base; do
    [[ -n "${n:-}" ]] || continue
    [[ "$head" != "-" ]] || head=""
    mlog "$slug #$n merged $merged — generating QA report"
    local out live_exit="" live_file=""
    out="$QA_DIR/${short}/${merged%%T*}-pr${n}.md"
    mkdir -p "$QA_DIR/${short}"
    # Live checks fire whenever a config EXISTS — the HTTP checks hit
    # production URLs and don't need a local clone. The clone only
    # enriches the git-merge evidence table (passed when available).
    if [[ -f "$conf" ]]; then
      live_file="$(mktemp)"
      local -a repo_args=()
      [[ -n "$clone" ]] && repo_args=(--repo "$clone" --range "${sha}^..${sha}")
      "$RIG/scripts/qa-report.sh" "${repo_args[@]+"${repo_args[@]}"}" \
        --config "$conf" ${COOKIE_FILE:+--cookie-file "$COOKIE_FILE"} \
        --title "${short} #${n} — post-merge live checks" --out "$live_file" >/dev/null 2>&1 || true
      live_exit="$(infer_live_exit "$live_file")"
    fi
    local final_v gate_url=""
    final_v="$(tail -1 <<<"$(gate_rows_for_pr "$n" "${RIG_STATE_DIR:-$HOME/.local/state/turbo-rig}/gate-log.jsonl" "$slug" "$head" "${CONFLICTS_FILE:-}" "$merged" || true)" | cut -f4)"
    if [[ -z "$final_v" ]]; then
      gate_url="$(gate_app_approval "$slug" "$n" "$head_sha" "$base" "$merged")"
    fi
    render_report "$slug" "$out" "$n" "$title" "$merger" "$merged" "$sha" "${files:-?}" \
      "${RIG_STATE_DIR:-$HOME/.local/state/turbo-rig}/gate-log.jsonl" "${live_exit:-3}" "${live_file:-}" "$head" "$gate_url"
    [[ -n "$live_file" ]] && rm -f "$live_file"
    if [[ "${live_exit:-3}" == "1" || "${live_exit:-3}" == "2" ]] || [[ "$final_v" == "REV" || "$final_v" == "?" ]]; then
      FLAGGED=$((FLAGGED+1))
    fi
    [[ "${live_exit:-3}" == "4" ]] && mlog "$slug #$n: live matrix not executed (no cookie) — noted in report"
    FOUND=$((FOUND+1))
    if [[ -z "${latest:-}" || "$merged" > "$latest" ]]; then latest="$merged"; fi
  done <<<"$prs"
  if [[ -z "$PR" ]]; then
    state_set "$slug" "$(new_watermark "$prs" "${latest:-}")"
  fi
}

# ---------- selftest ----------
selftest() {
  local fails=0 t
  t="$(mktemp -d)"
  QA_DIR="$t/qa"; mkdir -p "$QA_DIR"   # isolate ALL renders before any fixture runs
  # state helpers round-trip + overwrite
  RIG_STATE_DIR="$t" STATE_FILE="$t/merge-qa.state" REPOS_TXT="$t/repos.txt"
  : > "$REPOS_TXT"
  state_set "org/repo" "2026-09-20T10:00:00Z"
  [[ "$(state_get org/repo)" == "2026-09-20T10:00:00Z" ]] || { echo "state round-trip"; fails=1; }
  state_set "org/repo" "2026-09-21T10:00:00Z"
  [[ "$(grep -c 'org/repo=' "$STATE_FILE")" == "1" ]] || { echo "state overwrite dedupes"; fails=1; }
  [[ "$(state_get org/repo)" == "2026-09-21T10:00:00Z" ]] || { echo "state newest wins"; fails=1; }
  state_set "myorg/repo" "2026-09-23T10:00:00Z"
  [[ "$(state_get org/repo)" == "2026-09-21T10:00:00Z" ]] || { echo "state key collision on read"; fails=1; }
  state_set "org/repo" "2026-09-21T10:00:00Z"
  [[ "$(state_get myorg/repo)" == "2026-09-23T10:00:00Z" ]] || { echo "state key collision on write"; fails=1; }
  chmod 000 "$STATE_FILE" 2>/dev/null || true
  state_set "org/repo" "2026-09-22T10:00:00Z" 2>/dev/null || true
  chmod 644 "$STATE_FILE" 2>/dev/null || true
  grep -qF "2026-09-21T10:00:00Z" "$STATE_FILE" || { echo "state survives unreadable rewrite"; fails=1; }
  # gate join: target match only, verdict parsed, hostile json skipped
  cat > "$t/gate-log.jsonl" <<'LOG'
{"ts":"2026-09-20T12:00","repo":"sample-app","target":"pr#405","reviewer":"claude","result":"GATE: REVISE    (reviewer: claude) — fix and re-gate","in":2,"out":900,"cost_usd":0.3,"duration_ms":20000}
{"ts":"2026-09-20T12:30","repo":"sample-app","target":"pr#405","reviewer":"claude","result":"GATE: APPROVED    (reviewer: claude)","in":2,"out":800,"cost_usd":0.3,"duration_ms":15000}
{"ts":"2026-09-20T12:35","repo":"sample-app","target":"main..HEAD","reviewer":"claude","result":"GATE: APPROVED    (reviewer: claude)","in":2,"out":1,"cost_usd":0.1,"duration_ms":9000}
not json at all
LOG
  cat >> "$t/gate-log.jsonl" <<'LOG'
{"ts":"2026-09-20T11:00","repo":"rig","target":"pr#405","reviewer":"claude","result":"GATE: APPROVED    (reviewer: claude)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1000}
LOG
  local rows; rows="$(gate_rows_for_pr 405 "$t/gate-log.jsonl" example-owner/sample-app)"
  [[ "$(grep -c . <<<"$rows")" == "2" ]] || { echo "gate join row count: $(grep -c . <<<"$rows")"; fails=1; }
  tail -1 <<<"$rows" | grep -qF $'claude\tOK' || { echo "gate join final verdict"; fails=1; }
  gate_rows_for_pr 999 "$t/gate-log.jsonl" example-owner/sample-app | grep -q . && { echo "gate join no false match"; fails=1; }
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-owner/sample-app | grep -qF $'\trig\t' && { echo "cross-repo row leaked into sample-app"; fails=1; }
  printf '{"ts":"2026-09-20T13:00","repo":"sample-app","target":"pr#77","reviewer":"claude","result":"WEIRD RESULT LINE","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  render_report "example-owner/sample-app" "$t/qa/sample-app/pr77.md" 77 "Odd" "operator" "2026-09-24T23:00:00Z" "7777" 1 "$t/gate-log.jsonl" 3 ""
  grep -qF "final gate verdict **unparseable**" "$t/qa/sample-app/pr77.md" || { echo "unparseable verdict must flag"; fails=1; }
  grep -qF "✅ CLEAN" "$t/qa/sample-app/pr77.md" && { echo "unparseable verdict must not be CLEAN"; fails=1; }
  [[ "$(gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig | grep -c .)" == "1" ]] || { echo "alias map rig->turbo-rig"; fails=1; }
  [[ "$(gate_rows_for_pr 405 "$t/gate-log.jsonl" other-owner/turbo-rig | grep -c .)" == 1 ]] \
    || { echo "fork lost unambiguous legacy rig evidence"; fails=1; }
  printf 'other-owner/turbo-rig\nexample-org/turbo-rig\n' > "$t/rig-collisions"
  [[ -z "$(REPOS_TXT="$t/rig-collisions" gate_rows_for_pr 405 "$t/gate-log.jsonl" other-owner/turbo-rig)" ]] \
    || { echo "ambiguous rig alias was accepted"; fails=1; }
  printf '{"ts":"2026-09-20T10:30","repo":"sample-app-wt-t14","target":"pr#404","reviewer":"claude","result":"GATE: REVISE    (reviewer: claude)","in":2,"out":100,"cost_usd":0.2,"duration_ms":25000}\n' >> "$t/gate-log.jsonl"
  gate_rows_for_pr 404 "$t/gate-log.jsonl" example-owner/sample-app | grep -qF 'sample-app-wt-t14' || { echo "worktree-prefix attribution (sample-app-* -> sample-app)"; fails=1; }
  gate_rows_for_pr 404 "$t/gate-log.jsonl" example-org/turbo-rig | grep -qF 'sample-app-wt-t14' && { echo "worktree leak across repos"; fails=1; }
  # Repository identity takes precedence over worktree labels. A legacy
  # short label cannot claim a different repo just because it is a prefix.
  cat >> "$t/gate-log.jsonl" <<'LOG'
{"ts":"2026-09-20T11:00","repo":"rig","target":"pr#91","reviewer":"unrelated","result":"GATE: REVISE"}
{"ts":"2026-09-20T11:01","repo":"rig-standard-ci-pilot-qzlk","gh_repo":"somewhere/else","target":"pr#91","reviewer":"foreign","result":"GATE: REVISE"}
{"ts":"2026-09-20T11:02","repo":"detached-review","gh_repo":"example-owner/Rig-Standard-CI-Pilot-QZLK","target":"pr#91","reviewer":"expected","result":"GATE: APPROVED"}
{"ts":"2026-09-20T11:03","repo":"same-name","target":"pr#92","reviewer":"ambiguous","result":"GATE: APPROVED"}
LOG
  rows="$(gate_rows_for_pr 91 "$t/gate-log.jsonl" example-owner/rig-standard-ci-pilot-qzlk)"
  [[ "$(grep -c . <<<"$rows")" == "1" && "$rows" == *$'expected\tOK'* ]] \
    || { echo "wrong repo gate history claimed or explicit identity lost"; fails=1; }
  printf 'owner1/same-name\nowner2/same-name\n' > "$t/ambiguous-repos"
  rows="$(REPOS_TXT="$t/ambiguous-repos" gate_rows_for_pr 92 "$t/gate-log.jsonl" owner1/same-name)"
  [[ -z "$rows" ]] || { echo "ambiguous legacy label claimed"; fails=1; }

  # head-branch alias: a PR gated from a NAMED worktree (loop.py's lane
  # convention) joins on the PR's own head — the turbo-rig UNGATED gap
  printf '{"ts":"2026-09-24T12:00:00","repo":"loop-board","target":"pr#405","result":"GATE: APPROVED    (reviewer: claude)","in":2,"out":100,"cost_usd":0.2,"duration_ms":25000}\n' >> "$t/gate-log.jsonl"
  printf 'PROVENANCE\t12\t12\n' > "$t/cf_first"
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board "$t/cf_first" "2026-09-24T23:00:00Z" | grep -qF 'loop-board' || { echo "head-branch alias missing its lane rows"; fails=1; }
  # no map at all -> withheld (fail closed), never claimed unadjudicated
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board 2>/dev/null | grep -qF 'loop-board' && { echo "no-map path claimed head rows"; fails=1; }
  # pre-merge rows beyond the 14-day bound never bleed in
  printf '{"ts":"2026-08-01T12:00:00","repo":"loop-board","target":"pr#405","result":"GATE: APPROVED    (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board "$t/cf_first" "2026-09-24T23:00:00Z" | grep -cF 'loop-board' | grep -qx 1 || { echo "stale same-named row bled in"; fails=1; }
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-owner/sample-app some-other-head "$t/cf_first" "2026-09-24T23:00:00Z" | grep -qF 'loop-board' && { echo "head alias leaked across repos"; fails=1; }
  # conflicts-file adjudication: same pr# + same head owned by 2+ slugs
  # -> head rows withheld; everything else claimed. No gh in the loop.
  printf '405\tloop-board\nPROVENANCE\t12\t12\n' > "$t/conflicts"
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board "$t/conflicts" "2026-09-24T23:00:00Z" \
    | grep -qF 'loop-board' && { echo "conflicted head claimed (cross-repo leak)"; fails=1; }
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board "$t/conflicts" "2026-09-24T23:00:00Z" \
    | grep -qF $'\trig\t' || { echo "alias rows must survive the head withhold"; fails=1; }
  # a DIFFERENT pair in the file must not block this PR's head
  printf '999\tother-head\nPROVENANCE\t12\t12\n' > "$t/conflicts2"
  gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board "$t/conflicts2" "2026-09-24T23:00:00Z" \
    | grep -qF 'loop-board' || { echo "unconflicted head wrongly withheld"; fails=1; }
  # build_head_conflicts: duplicate (number,head) across slugs is flagged
  mkdir -p "$t/rig"
  printf 'o/a\n' > "$t/rig/repos.txt"
  printf '405\tloop-board\to/a\n405\tloop-board\tturbo-rig\n406\tx\to/a\n' > "$t/map"
  sort -u "$t/map" | awk -F'\t' '{key=$1"\t"$2; if (seen[key] && seen[key] != $3) dup[key]=1; seen[key]=$3}
    END {for (k in dup) print k}' > "$t/dups"
  grep -qF $'405\tloop-board' "$t/dups" && ! grep -qF $'406\tx' "$t/dups" \
    || { echo "dup detection wrong"; fails=1; }

  # build_head_conflicts end-to-end: fake gh, two repos, one shared pair
  mkdir -p "$t/bin"
  cat > "$t/bin/gh" <<'GH'
#!/bin/sh
case "$*" in
  *"-R o/a"*) printf '7\tshared-head\n8\ta-head\n';;
  *"-R o/b"*) printf '7\tshared-head\n9\tb-head\n';;
  *) printf '';;
esac
GH
  chmod +x "$t/bin/gh"
  printf 'o/a\no/b\n' > "$t/rig/repos.txt"
  PATH="$t/bin:$PATH" build_head_conflicts "$t/rig" "$t/cf"
  grep -qF $'7\tshared-head' "$t/cf" || { echo "shared pair not flagged"; fails=1; }
  grep -qF $'8\ta-head' "$t/cf" && { echo "unique pair wrongly flagged"; fails=1; }
  grep -qF $'9\tb-head' "$t/cf" && { echo "unique pair wrongly flagged (b)"; fails=1; }

  # a failing gh in the pre-pass logs loudly and contributes nothing
  cat > "$t/bin/gh" <<'GH2'
#!/bin/sh
exit 1
GH2
  chmod +x "$t/bin/gh"
  printf 'o/a\n' > "$t/rig/repos.txt"
  err="$(PATH="$t/bin:$PATH" build_head_conflicts "$t/rig" "$t/cf2" 2>&1)"
  grep -qF 'o/a fetch failed' <<<"$err" || { echo "failed gh not logged"; fails=1; }
  # no DUPLICATE entries — only the PROVENANCE line (0 of 1 = blind)
  if grep -vF PROVENANCE "$t/cf2" | grep -q .; then
    echo "failed gh produced dup entries"; fails=1
  fi
  grep -qF $'PROVENANCE\t0\t1' "$t/cf2" || { echo "provenance not blind-marked"; fails=1; }
  # zero-merged-PRs is a SUCCESSFUL fetch (counted, not blind)
  cat > "$t/bin/gh" <<'GH3'
#!/bin/sh
case "$*" in
  *"-R o/full"*) printf '5\th\n';;
  *) printf '';;            # o/empty: zero merged PRs, exit 0
esac
GH3
  chmod +x "$t/bin/gh"
  printf 'o/full\no/empty\n' > "$t/rig/repos.txt"
  PATH="$t/bin:$PATH" build_head_conflicts "$t/rig" "$t/cf3"
  grep -qF $'PROVENANCE\t2\t2' "$t/cf3" || { echo "empty repo miscounted as failure"; fails=1; }
  printf '{"ts":"2026-09-18T10:33:00","repo":"preview-check","target":"pr#8","result":"GATE: REVISE    (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  printf '{"ts":"2026-09-18T10:46:00","repo":"preview-check","target":"pr#8","result":"GATE: APPROVED  (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  # partial map (1 of 2 fetched): WITHHELD — a missing repo could own
  # the collision; never claim unadjudicated
  printf '8\tpreview-check\nPROVENANCE\t1\t2\n' > "$t/cf_partial"
  part_out="$(gate_rows_for_pr 8 "$t/gate-log.jsonl" example-org/turbo-rig preview-check "$t/cf_partial" "2026-09-19T16:57:07Z" 2>&1)"
  grep -qF 'WITHHELD' <<<"$part_out" || { echo "partial map did not fail-close"; fails=1; }
  grep -qF 'preview-check' <<<"$part_out" && { echo "partial map leaked"; fails=1; }
  # garbled map line: blind, withheld
  printf 'not-a-pair\nPROVENANCE\t2\t2\n' > "$t/cf_garbled"
  garb_out="$(gate_rows_for_pr 8 "$t/gate-log.jsonl" example-org/turbo-rig preview-check "$t/cf_garbled" "2026-09-19T16:57:07Z" 2>&1)"
  grep -qF 'WITHHELD' <<<"$garb_out" || { echo "garbled map did not fail-close"; fails=1; }
  # full map + not conflicted: claimed (the happy path)
  printf 'PROVENANCE\t2\t2\n' > "$t/cf_ok"
  ok_out="$(gate_rows_for_pr 8 "$t/gate-log.jsonl" example-org/turbo-rig preview-check "$t/cf_ok" "2026-09-19T16:57:07Z" 2>&1)"
  grep -qF 'preview-check' <<<"$ok_out" || { echo "full map withheld wrongly"; fails=1; }

  # dotted slug + empty repo file: counted, no garble
  cat > "$t/bin/gh" <<'GH4'
#!/bin/sh
case "$*" in
  *"-R o/dotted.name"*) printf '5\th\n';;
  *) printf '';;
esac
GH4
  chmod +x "$t/bin/gh"
  printf 'o/dotted.name\no/empty\n' > "$t/rig/repos.txt"
  PATH="$t/bin:$PATH" build_head_conflicts "$t/rig" "$t/cf5"
  grep -qF $'PROVENANCE\t2\t2' "$t/cf5" || { echo "dotted slug miscounted"; fails=1; }
  printf '{"ts":"2026-09-24T12:00:00","repo":"d-lane","target":"pr#5","result":"GATE: APPROVED  (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  gate_rows_for_pr 5 "$t/gate-log.jsonl" o/dotted.name d-lane "$t/cf5" "2026-09-24T23:00:00Z" \
    | grep -qF 'd-lane' || { echo "empty-file blank line caused blind withhold"; fails=1; }

  # slug-encoding collisions are impossible: distinct slugs, distinct
  # hex filenames (o/a, o.a, o__a, o__b all differ)
  printf 'o/a\no.a\no__a\no__b\n' > "$t/rig/repos.txt"
  hex_a="$(printf '%s' "o/a" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')"
  hex_dot="$(printf '%s' "o.a" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')"
  hex_usa="$(printf '%s' "o__a" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')"
  hex_usb="$(printf '%s' "o__b" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')"
  [[ "$hex_a" != "$hex_dot" && "$hex_a" != "$hex_usa" \
     && "$hex_dot" != "$hex_usa" && "$hex_usa" != "$hex_usb" ]] \
    || { echo "slug hex encoding collides"; fails=1; }

  # truncation marker renders when older same-named rows exist
  printf '{"ts":"2026-09-24T12:00:00","repo":"loop-board","target":"pr#9","result":"GATE: APPROVED  (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n{"ts":"2026-08-01T12:00:00","repo":"loop-board","target":"pr#9","result":"GATE: REVISE    (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  render_report "org/trunc" "$t/qa/trunc/pr9.md" 9 "T" "operator" "2026-09-24T23:00:00Z" "9999" 1 "$t/gate-log.jsonl" 3 "" "loop-board"
  grep -qF "outside the 14-day window — truncated" "$t/qa/trunc/pr9.md" \
    || { echo "truncation note missing"; fails=1; }
  # blind map + out-of-window rows: the note counts ONLY bound drops
  # (unconditional), the report shows 0 runs (in-window rows withheld) —
  # the note never claims rows the map withheld
  printf 'PROVENANCE\t0\t1\n' > "$t/cf_blind"
  CONFLICTS_FILE="$t/cf_blind" render_report "org/trunc" "$t/qa/trunc/pr9b.md" 9 "T" "operator" "2026-09-24T23:00:00Z" "9999" 1 "$t/gate-log.jsonl" 3 "" "loop-board" 2>/dev/null
  gate_line="$(grep -F '| **Gate** |' "$t/qa/trunc/pr9b.md")"
  grep -qF "0 run(s)" <<<"$gate_line" || { echo "blind map: in-window rows not withheld"; fails=1; }
  grep -qF "1 older run(s) outside the 14-day window" <<<"$gate_line" \
    || { echo "bound drop count missing under blind map"; fails=1; }

  # leftover .raw files never inflate total (would fake blind)
  d="$(mktemp -d)"; touch "$d/x.ok" "$d/x.raw" "$d/x"
  cnt=0
  for f in "$d"/*; do
    [[ -f "$f" ]] || continue
    case "$f" in *.ok|*.raw) continue;; esac
    cnt=$((cnt+1))
  done
  [[ $cnt -eq 1 ]] || { echo ".raw inflated total"; fails=1; }
  rm -rf "$d"

  # day-before-merge gating is the PR's own history (preview-check/#8):
  # head-alias attribution is CORRECT for rows gated any time before merge
  printf 'PROVENANCE\t2\t2\n' > "$t/cf4"   # full map, not conflicted
  joined8="$(gate_rows_for_pr 8 "$t/gate-log.jsonl" example-org/turbo-rig preview-check "$t/cf4" "2026-09-19T16:57:07Z")"
  [[ "$(grep -c preview-check <<<"$joined8")" == "2" ]] || { echo "day-before gating not attributed"; fails=1; }
  # Zulu mergedAt vs LOCAL row clock: the window must not shift.
  # Own gate-log, ALL timestamps relative to now (the original mixed
  # now-stamped rows with September-fixed fixture dates — a time bomb that
  # began failing mid-October purely from calendar aging).
  zulu_merged="$(python3 -c "from datetime import datetime,timezone; print(datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
  for h in 1 2 25; do
    ts="$(python3 -c "from datetime import datetime,timedelta; print((datetime.now()-timedelta(hours=$h)).strftime('%Y-%m-%dT%H:%M:%S'))")"
    printf '{"ts":"%s","repo":"preview-check","target":"pr#8","result":"GATE: APPROVED  (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' "$ts" >> "$t/gate-log-zulu.jsonl"
  done
  printf 'PROVENANCE\t1\t1\n' > "$t/cf-zulu"
  joined8z="$(gate_rows_for_pr 8 "$t/gate-log-zulu.jsonl" example-org/turbo-rig preview-check "$t/cf-zulu" "$zulu_merged")"
  [[ "$(grep -c preview-check <<<"$joined8z")" == "3" ]] || { echo "zulu mergedAt dropped a local 1h-pre-merge row"; fails=1; }

  # merge-minute row (truncated ts, mg with seconds) stays in-window
  # tz-agnostic: the row sits IN the merge minute of THIS machine's clock
  mm="$(python3 -c "from datetime import datetime, timezone; print(datetime.strptime('2026-09-19T16:57:07','%Y-%m-%dT%H:%M:%S').replace(tzinfo=timezone.utc).astimezone().strftime('%Y-%m-%dT%H:%M'))")"
  printf '{"ts":"%s:00","repo":"preview-check","target":"pr#8","result":"GATE: APPROVED  (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' "$mm" >> "$t/gate-log.jsonl"
  joined8m="$(gate_rows_for_pr 8 "$t/gate-log.jsonl" example-org/turbo-rig preview-check "$t/cf4" "2026-09-19T16:57:07Z" 2>/dev/null)"
  grep -qF "$mm" <<<"$joined8m" || { echo "merge-minute row dropped by truncation"; fails=1; }

  # post-merge same-named row: dropped by the temporal bound
  printf '{"ts":"2026-09-21T10:00:00","repo":"preview-check","target":"pr#8","result":"GATE: APPROVED  (r)","in":1,"out":1,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl"
  joined8b="$(gate_rows_for_pr 8 "$t/gate-log.jsonl" example-org/turbo-rig preview-check "$t/cf4" "2026-09-19T16:57:07Z" 2>/dev/null)"
  grep -qF "2026-09-21T10:00" <<<"$joined8b" && { echo "post-merge row not bounded"; fails=1; }
  grep -qF "$mm" <<<"$joined8b" || { echo "in-window rows lost with the post-merge drop"; fails=1; }
  # a blind map fail-CLOSES the head alias (rows withheld, stderr loud)
  printf '{"ts":"2026-09-24T12:00:00","repo":"loop-board","target":"pr#405","result":"GATE: REVISE    (r)","in":2,"out":10,"cost_usd":0.1,"duration_ms":1}\n' >> "$t/gate-log.jsonl.b405"
  cp "$t/gate-log.jsonl" "$t/gate-log.jsonl.keep"
  cat "$t/gate-log.jsonl.b405" >> "$t/gate-log.jsonl"
  blind_out="$(gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board "$t/cf2" "2026-09-24T23:00:00Z" 2>&1)"
  grep -qF 'WITHHELD' <<<"$blind_out" || { echo "blind map did not fail-close"; fails=1; }
  grep -qF 'loop-board' <<<"$blind_out" && { echo "blind map leaked head rows"; fails=1; }
  mv "$t/gate-log.jsonl.keep" "$t/gate-log.jsonl"

  # (the fixture's repo="rig" pr#405 row legitimately matches via the
  # ALIAS path too — both lanes are turbo-rig's; the FINAL verdict is the
  # newest by file order)
  [[ "$(gate_rows_for_pr 405 "$t/gate-log.jsonl" example-org/turbo-rig loop-board | tail -1 | cut -f4)" == "OK" ]] || { echo "head-alias final verdict wrong"; fails=1; }

  # render: clean + flagged paths
  render_report "example-owner/sample-app" "$t/qa/sample-app/pr405.md" 405 "Test PR" "operator" "2026-09-20T13:00:00Z" "abcdef1234567890" 7 "$t/gate-log.jsonl" 0 ""
  grep -qF "INCOMPLETE" "$t/qa/sample-app/pr405.md" || { echo "missing live file must be incomplete"; fails=1; }
  grep -qF '| claude | OK — PASS |' "$t/qa/sample-app/pr405.md" || { echo "gate table row binds tuple correctly"; fails=1; }
  grep -qF '| ? ' "$t/qa/sample-app/pr405.md" && { echo "gate table must not show ? for parsed verdicts"; fails=1; }
  grep -qF "not configured for this repo" "$t/qa/sample-app/pr405.md" || { echo "no live file must say not-configured"; fails=1; }
  grep -qF "PASS (see below)" "$t/qa/sample-app/pr405.md" && { echo "no live file must not claim PASS"; fails=1; }
  printf 'live report\n' > "$t/passed"
  render_report "org/clean" "$t/qa/clean.md" 12 "Complete" "operator" "2026-09-20T13:00:00Z" "abcdef" 1 "$t/gate-log.jsonl" 0 "$t/passed" "" "https://example.invalid/receipt"
  grep -qF "✅ CLEAN" "$t/qa/clean.md" || { echo "render clean verdict"; fails=1; }
  render_report "org/partial" "$t/qa/partial.md" 13 "Partial" "operator" "2026-09-20T13:00:00Z" "abcdef" 1 "$t/gate-log.jsonl" 5 "$t/passed" "" "https://example.invalid/receipt"
  grep -qF "INCOMPLETE" "$t/qa/partial.md" || { echo "partial checks must be incomplete"; fails=1; }
  printf 'setup exploded' > "$t/l2b"
  render_report "org/z" "$t/qa/z/pr3.md" 3 "Setup-err" "operator" "2026-09-20T16:00:00Z" "3333" 1 "$t/gate-log.jsonl" 2 "$t/l2b"
  grep -qF "live-check harness **ERRORED**" "$t/qa/z/pr3.md" || { echo "setup error must flag, not CLEAN"; fails=1; }
  grep -qF "✅ CLEAN" "$t/qa/z/pr3.md" && { echo "setup error must not be CLEAN"; fails=1; }
  render_report "org/x" "$t/qa/x/pr1.md" 1 "Ungated-livefail" "operator" "2026-09-20T14:00:00Z" "1111" 1 "$t/gate-log.jsonl" 1 ""
  grep -qF "live checks **FAILED**" "$t/qa/x/pr1.md" || { echo "render live-fail flag"; fails=1; }
  render_report "org/y" "$t/qa/y/pr2.md" 2 "Just-ungated" "operator" "2026-09-20T15:00:00Z" "2222" 1 "$t/gate-log.jsonl" 3 ""
  grep -qF "INCOMPLETE** — no PR-attributed gate runs" "$t/qa/y/pr2.md" || { echo "ungated note not flag"; fails=1; }
  render_report "example-owner/web-sample-app" "$t/qa/web-sample-app.md" 405 "Distinct repo" "operator" "2026-09-20T13:00:00Z" "abcdef1234567890" 7 "$t/gate-log.jsonl" 0 ""
  render_report "example-owner/sample-app" "$t/qa/sample-app/pr405.md" 405 "Test PR" "operator" "2026-09-20T13:00:00Z" "abcdef1234567890" 7 "$t/gate-log.jsonl" 0 ""
  grep -qF '| web-sample-app #405 |' "$QA_DIR/INDEX.md" || { echo "index repo name collision"; fails=1; }
  # INDEX idempotent
  [[ "$(grep -cF '| sample-app #405 |' "$QA_DIR/INDEX.md")" == "1" ]] || { echo "index row count"; fails=1; }
  grep -q '| Date |' "$QA_DIR/INDEX.md" || { echo "index header"; fails=1; }
  head -1 "$QA_DIR/INDEX.md" | grep -q '^# Merge QA index' || { echo "index title survives"; fails=1; }
  # live-exit inference — no false greens
  printf '*Totals: 6 pass · 0 fail · 7 record*' > "$t/l0"
  [[ "$(infer_live_exit "$t/l0")" == "0" ]] || { echo "infer pass"; fails=1; }
  printf '*Totals: 6 pass · 0 fail · 7 record · 3 skipped (no cookie) · x*' > "$t/l0s"
  [[ "$(infer_live_exit "$t/l0s")" == "5" ]] || { echo "infer pass+skip -> 5"; fails=1; }
  printf '*Totals: 0 pass · 2 fail · 0 record*' > "$t/l1"
  [[ "$(infer_live_exit "$t/l1")" == "1" ]] || { echo "infer fail"; fails=1; }
  printf '*Totals: 3 pass · 0 fail · 2 record · 4 skipped (no cookie)*' > "$t/l5"
  [[ "$(infer_live_exit "$t/l5")" == "5" ]] || { echo "infer partial -> 5, got $(infer_live_exit "$t/l5")"; fails=1; }
  printf '*Totals: 0 pass · 0 fail · 0 record · 11 skipped (no cookie)*' > "$t/l4"
  [[ "$(infer_live_exit "$t/l4")" == "4" ]] || { echo "infer all-skip -> 4, got $(infer_live_exit "$t/l4")"; fails=1; }
  printf '*Totals: 0 pass · 0 fail · 7 record*' > "$t/lr"
  [[ "$(infer_live_exit "$t/lr")" == "0" ]] || { echo "record-only = executed+green, got $(infer_live_exit "$t/lr")"; fails=1; }
  printf 'no totals here' > "$t/l2"
  [[ "$(infer_live_exit "$t/l2")" == "2" ]] || { echo "infer no-totals"; fails=1; }
  [[ "$(infer_live_exit "$t/missing")" == "2" ]] || { echo "infer missing"; fails=1; }
  # watermark: normal advances, truncation holds at batch-oldest
  local prs3; prs3="$(printf '1\t\t\t\t2026-09-20T10:00:00Z\t1\n2\t\t\t\t2026-09-21T10:00:00Z\t1\n')"
  [[ "$(new_watermark "$prs3" 2026-09-21T10:00:00Z)" == "2026-09-21T10:00:00Z" ]] || { echo "watermark normal"; fails=1; }
  local big; big="$(python3 -c "print('\n'.join('%d\t\t\t\t2026-09-%02dT10:00:00Z\t1' % (i, 1+i//28) for i in range(100)))")"
  [[ "$(new_watermark "$big" 2026-09-30T10:00:00Z)" == "2026-09-01T10:00:00Z" ]] || { echo "watermark holds at oldest under truncation, got $(new_watermark "$big" x)"; fails=1; }
  # local clone map
  [[ "$(short_name org/turbo-rig)" == "turbo-rig" ]] || { echo "short name"; fails=1; }
  mkdir -p "$t/clone-home/src"
  git init -q "$t/clone-home/src/sample-app"
  git -C "$t/clone-home/src/sample-app" -c user.name=fixture -c user.email=fixture@example.test \
    -c core.hooksPath=/dev/null commit -q --allow-empty -m fixture
  git -C "$t/clone-home/src/sample-app" worktree add -q --detach "$t/linked"
  [[ "$(RIG_CLONES=example-owner/sample-app=$t/linked local_clone example-owner/sample-app "$t/clone-home")" == "$t/linked" ]] \
    || { echo "mapped linked worktree lookup failed"; fails=1; }
  mkdir "$t/clone-home/src/sample-app/subdir"
  [[ "$(RIG_CLONES=example-owner/sample-app=$t/clone-home/src/sample-app/subdir local_clone example-owner/sample-app "$t/clone-home")" == "$t/clone-home/src/sample-app" ]] \
    || { echo "mapping accepted a nested directory instead of a checkout"; fails=1; }
  [[ "$(RIG_CLONES=example-owner/sample-app=$t/missing local_clone example-owner/sample-app "$t/clone-home")" == "$t/clone-home/src/sample-app" ]] \
    || { echo "missing mapped checkout did not fall back to src"; fails=1; }
  [[ "$(RIG_CLONES=example-owner/sample-app= local_clone example-owner/sample-app "$t/clone-home")" == "$t/clone-home/src/sample-app" ]] \
    || { echo "empty clone mapping blocked fallback"; fails=1; }
  # A single-PR rerun uses the merger field and a verified Gate App
  # receipt, and does not advance the scheduled scan's watermark.
  mkdir -p "$t/app-bin"
  cat > "$t/app-bin/gh" <<'GH_APP'
#!/usr/bin/env bash
head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
url=https://github.com/test/pilot/pull/3#issuecomment-123
case "$1 $2" in
  "pr view")
    [[ "$3" == 3 && "$*" == *'mergedBy'* && "$*" == *'.mergedBy.login'* ]] || exit 2
    printf '3\tProfile\tactual-merger\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\t2026-11-29T22:22:07Z\t2\trig-pilot/run\t%s\tmain\n' "$head"
    ;;
  "api repos/test/pilot/commits/$head/status")
    status=success created=2026-11-29T21:00:00Z
    case "${TEST_GATE_CASE:-valid}" in
      status-after-merge) created=2026-11-29T23:00:00Z ;;
      failed-status) status=failure ;;
      other-pr) url=https://github.com/test/pilot/pull/4#issuecomment-123 ;;
    esac
    printf '{"statuses":[{"context":"gate-verdict","state":"%s","target_url":"%s","created_at":"%s"}]}\n' "$status" "$url" "$created"
    ;;
  "api repos/test/pilot/rules/branches/main")
    app="${TEST_RULE_APP:-42}"
    printf '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"gate-verdict","integration_id":%s}]}}]\n' "$app"
    ;;
  "api repos/test/pilot/issues/comments/123")
    updated=2026-11-29T21:00:00Z evidence="$head" verdict='VERDICT: APPROVED'
    case "${TEST_GATE_CASE:-valid}" in
      comment-after-merge) updated=2026-11-29T23:00:00Z ;;
      wrong-head) evidence=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
      double-verdict) verdict='VERDICT: REVISE\nVERDICT: APPROVED' ;;
      text-after-verdict) verdict='VERDICT: APPROVED\nExtra text' ;;
    esac
    printf '{"html_url":"%s","issue_url":"https://api.github.com/repos/test/pilot/issues/3","performed_via_github_app":{"id":%s},"updated_at":"%s","body":"gated-head: %s\\n%s"}\n' \
      "$url" "${TEST_APP_ID:-42}" "$updated" "$evidence" "$verdict"
    ;;
  *) exit 2 ;;
esac
GH_APP
  chmod +x "$t/app-bin/gh"
  local mock_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  FOUND=0 FLAGGED=0
  state_set test/pilot 2026-11-30T00:00:00Z
  local failed_pr_rc=0
  mkdir -p "$t/targeted-cli/scripts"
  cp "${BASH_SOURCE[0]}" "$(dirname "${BASH_SOURCE[0]}")/rig-log.sh" "$t/targeted-cli/scripts/"
  : > "$t/targeted-cli/repos.txt"
  PATH="$t/app-bin:$PATH" RIG_STATE_DIR="$t" RIG_LOG="$t/targeted-cli/rig-log.jsonl" bash "$t/targeted-cli/scripts/merge-qa.sh" \
    --repo test/pilot --pr 999 2>/dev/null || failed_pr_rc=$?
  [[ "$failed_pr_rc" == 2 ]] || { echo "unavailable targeted PR did not return 2"; fails=1; }
  PATH="$t/app-bin:$PATH" PR=3 process_repo test/pilot
  local pilot_report="$t/qa/pilot/2026-11-29-pr3.md"
  grep -qF 'by actual-merger' "$pilot_report" || { echo "actual merger not reported"; fails=1; }
  grep -qF '[Exact-head Gate App approval](https://github.com/test/pilot/pull/3#issuecomment-123)' "$pilot_report" \
    || { echo "verified Gate App approval not reported"; fails=1; }
  [[ "$(state_get test/pilot)" == "2026-11-30T00:00:00Z" ]] || { echo "single PR rewrote watermark"; fails=1; }
  [[ -z "$(PATH="$t/app-bin:$PATH" TEST_APP_ID=99 gate_app_approval test/pilot 3 "$mock_head" main 2026-11-29T22:22:07Z)" ]] \
    || { echo "untrusted Gate App accepted"; fails=1; }
  [[ -z "$(PATH="$t/app-bin:$PATH" TEST_RULE_APP=null gate_app_approval test/pilot 3 "$mock_head" main 2026-11-29T22:22:07Z)" ]] \
    || { echo "Gate App without a trusted ruleset id was accepted"; fails=1; }
  local gate_case
  for gate_case in status-after-merge failed-status other-pr comment-after-merge wrong-head double-verdict text-after-verdict; do
    [[ -z "$(PATH="$t/app-bin:$PATH" TEST_GATE_CASE="$gate_case" gate_app_approval test/pilot 3 "$mock_head" main 2026-11-29T22:22:07Z)" ]] \
      || { echo "invalid Gate App evidence accepted: $gate_case"; fails=1; }
  done

  rm -rf "$t"
  # gate r10/r11: the SHIPPED trap line AND the real mq_rig_log, both extracted
  # from this script, with rig-log.sh copied alongside and RIG_LOG pointed at a
  # temp file — exit 1 must survive the trap (the hourly automation branches on
  # rc==1) AND the outcome row must actually land (no stubbed logger)
  trapdir="$(mktemp -d)"
  awk '/^mq_rig_log\(\) \{/{f=1} f{print} f && /; \}$/{exit}' "${BASH_SOURCE[0]}" > "$trapdir/func"
  grep -m1 '^trap .*mq_rig_log' "${BASH_SOURCE[0]}" > "$trapdir/trapline"
  cp "$RIG/scripts/rig-log.sh" "$trapdir/rig-log.sh"
  { cat "$trapdir/func" "$trapdir/trapline"; echo 'exit 1'; } > "$trapdir/trap-test.sh"
  trc=0; RIG_LOG="$trapdir/rig-log.jsonl" bash "$trapdir/trap-test.sh" 2>/dev/null || trc=$?
  rowok=0
  if [ -s "$trapdir/rig-log.jsonl" ] && python3 -c '
import json, sys
try:
    rows = [json.loads(l) for l in open(sys.argv[1])]
    assert rows and rows[0]["task"] == "task-10-merge-qa" and rows[0]["outcome"] == "ok", rows
except Exception:
    sys.exit(1)
' "$trapdir/rig-log.jsonl"; then rowok=1; fi
  rm -rf "$trapdir"
  if [[ "$trc" == 1 && "$rowok" == 1 ]]; then :; else
    echo "trap contract broken (rc=$trc, row landed=$rowok)"; fails=1
  fi
  if [[ $fails -eq 0 ]]; then echo "merge-qa selftest: OK"; exit 0; fi
  echo "merge-qa selftest: FAILURES above"; exit 1
}
[[ "$SELFTEST" == 1 ]] && selftest

# ---------- run ----------
# trap installed BEFORE the guards + mktemp on purpose: pre-run exits get logged.
# Discipline (gate r10): capture rc first; rm only a non-empty path (BSD rm -f
# still errors on ""); log with stdout suppressed so the trap's own status can
# never matter — and exit EXPLICITLY with the captured rc so the documented
# exit-1 contract ("flagged reports") survives the trap on every bash version
trap 'mq_rc=$?; [[ -n "${CONFLICTS_FILE:-}" ]] && rm -f -- "$CONFLICTS_FILE"; mq_rig_log "$mq_rc" >/dev/null; exit "$mq_rc"' EXIT
command -v gh >/dev/null 2>&1 || { echo "merge-qa: gh is required (merge detection)" >&2; exit 2; }
[[ -f "${RIG_STATE_DIR:-$HOME/.local/state/turbo-rig}/gate-log.jsonl" ]] || { echo "merge-qa: no gate log at ${RIG_STATE_DIR:-$HOME/.local/state/turbo-rig}/gate-log.jsonl" >&2; exit 2; }

FOUND=0 FLAGGED=0
# head-branch-alias conflicts: ONE parallel pre-pass per RUN (not per repo)
CONFLICTS_FILE="$(mktemp)"
build_head_conflicts "$RIG" "$CONFLICTS_FILE" "$MODE"
if [[ "$MODE" == "all" ]]; then
  while IFS= read -r r; do
    [[ -z "$r" || "$r" == \#* ]] && continue
    process_repo "$r"
  done < "$REPOS_TXT"
else
  process_repo "$MODE"
fi

mlog "done: $FOUND report(s) generated · $FLAGGED flagged"
[[ $FOUND -gt 0 ]] || exit 0
[[ $FLAGGED -eq 0 ]] && exit 0 || exit 1
