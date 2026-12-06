#!/usr/bin/env bash
# rig-log.sh — one structured outcome line per automation run (spec §5.9).
#   The measurement floor: what ran, when, on which plane, what it found, what it
#   cost. JSONL beside the gate log; the digest's automation-ROI section reads it.
#   Law 8 mechanized: kill what finds nothing — but decide on data, not vibes.
#
# Usage: rig-log.sh <task-slug> <ok|fail> [signal-found] [cost-usd]
#   task-slug   e.g. task-9-gate-sweep (letters/digits/dot/dash/underscore only)
#   signal      one line, quoted — what the run actually found ("" for none)
#   cost-usd    optional number
#   env: RIG_LOG path override (selftest); plane id from ~/.config/rig/plane
# Exit: 0 appended · 2 usage/append error. --selftest runs fixtures.
set -uo pipefail

die() { echo "rig-log: $*" >&2; exit 2; }

if [[ "${1:-}" == "--selftest" ]]; then
  T="$(mktemp -d)"; export RIG_LOG="$T/rig-log.jsonl"; RL_RC=0
  t() { if eval "$2"; then echo "  PASS $1"; else echo "  FAIL $1"; RL_RC=1; fi; }
  row_check() { python3 - "$RIG_LOG" "$1" "$2" "$3" "${4:-}" "${5:-}" <<'RCP'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
r = rows[int(sys.argv[2]) - 1]
assert r["task"] == sys.argv[3] and r["outcome"] == sys.argv[4], r
if sys.argv[5]:
    assert r.get("signal") == sys.argv[5], r          # the payload fields
if sys.argv[6]:
    assert r.get("cost_usd") == float(sys.argv[6]), r # round-trip (gate r10)
RCP
}
  bash "$0" task-s-selftest ok "fixture signal" 0.01 >/dev/null 2>&1
  t "valid append" '[[ $(wc -l < "$RIG_LOG" | tr -d "[:space:]") == 1 ]]'
  row_check 1 task-s-selftest ok "fixture signal" 0.01 && echo "  PASS row 1 content incl. signal+cost round-trip" || { echo "  FAIL row 1 content"; RL_RC=1; }
  bash "$0" task-s-selftest fail "" >/dev/null 2>&1
  t "second append" '[[ $(wc -l < "$RIG_LOG" | tr -d "[:space:]") == 2 ]]'
  row_check 2 task-s-selftest fail && echo "  PASS row 2 content" || { echo "  FAIL row 2 content"; RL_RC=1; }
  rc0() { c=0; bash "$0" "$@" >/dev/null 2>&1 || c=$?; echo "$c"; }

  n_before=$(wc -l < "$RIG_LOG" | tr -d "[:space:]")
  c=$(rc0 task-x maybe); t "outcome rejected (rc=$c)" '[[ "$c" == 2 ]]'
  c=$(rc0 "bad task;rm" ok); t "task slug validated (rc=$c)" '[[ "$c" == 2 ]]'
  c=$(rc0 only-task); t "missing args rejected (rc=$c)" '[[ "$c" == 2 ]]'
  n_after=$(wc -l < "$RIG_LOG" | tr -d "[:space:]")
  t "rejected calls append nothing" '[[ "$n_before" == "$n_after" ]]'
  keys_check() { python3 - "$RIG_LOG" <<'KCP'
import json, sys
for l in open(sys.argv[1]):
    r = json.loads(l)
    assert all(k in r for k in ("ts", "plane", "task", "outcome")), r
KCP
}
  keys_check && echo "  PASS every row carries the required keys" || { echo "  FAIL required keys"; RL_RC=1; }
  if bash "$0" task-s-q ok "found X" 0.25 >/dev/null 2>&1; then
    row_check 3 task-s-q ok "found X" 0.25 && echo "  PASS signal append + row 3 signal/cost round-trip" || { echo "  FAIL row 3 content"; RL_RC=1; }
  else
    echo "  FAIL signal append call itself"; RL_RC=1
  fi
  c=$(rc0 task-s-rc0 ok ""); t "valid call exits 0 (rc=$c)" '[[ "$c" == 0 ]]'
  rm -f "$T"/* 2>/dev/null; rmdir "$T" 2>/dev/null || true
  [[ $RL_RC -eq 0 ]] && echo "rig-log selftest: ALL PASS" || echo "rig-log selftest: FAILURES"
  exit "$RL_RC"
fi

LOG="${RIG_LOG:-$HOME/.local/state/turbo-rig/rig-log.jsonl}"
PLANE="$(cat "$HOME/.config/rig/plane" 2>/dev/null || true)"
# the fallback is validated too: hostname -s can be empty (containers) or
# dotted — the guard must not ship junk its own remediation produced (gate r10)
if [[ ! "$PLANE" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  PLANE="$(hostname -s 2>/dev/null || true)"
  [[ "$PLANE" =~ ^[a-zA-Z0-9_-]+$ ]] || PLANE="unknown-plane"
fi

[[ $# -ge 2 ]] || die "usage: rig-log.sh <task-slug> <ok|fail> [signal] [cost-usd]"
TASK="$1"; OUTCOME="$2"; SIGNAL="${3:-}"; COST="${4:-}"
[[ "$OUTCOME" == ok || "$OUTCOME" == fail ]] || die "outcome must be exactly ok or fail"
[[ "$TASK" =~ ^[a-zA-Z0-9._-]+$ ]] || die "task slug must be [a-zA-Z0-9._-] (got: $TASK)"
[[ -z "$COST" || "$COST" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "cost must be a number (got: $COST)"

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
python3 - "$LOG" "$TASK" "$OUTCOME" "$SIGNAL" "$COST" "$PLANE" <<'PY' || die "append failed"
import json, sys, datetime, pathlib
log, task, outcome, signal, cost, plane = sys.argv[1:7]
row = {"ts": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
       "plane": plane, "task": task, "outcome": outcome,
       "signal": signal or None, "cost_usd": float(cost) if cost else None}
p = pathlib.Path(log); p.parent.mkdir(parents=True, exist_ok=True)
with p.open("a") as f: f.write(json.dumps(row) + "\n")
PY
