#!/usr/bin/env bash
# roster.sh — stamp and verify the roster table in the rig constitution.
# Roles are fixed; harnesses are a roster choice (AGENTS.md, "The rig").
# The inviolable rule enforced here: at least two model families, and the
# reviewer lane (frontier) is never the builder lane's (workhorse) family.
#
# Usage:
#   roster.sh show
#   roster.sh set --workhorse "ZCode (GLM-5.3)" --frontier "Claude Code (Max)" --reserve "Codex"
#   roster.sh ensure     interactive fill when unset (tty only); one-line hint otherwise
#   roster.sh selftest
#
# Roster cells live in the LAST column of the constitution's roster table:
#   unset:   _(roster:<slot> unset)_
#   filled:  <!-- roster:<slot> -->**Harness** (model — tier)
# The HTML comment anchor is invisible when rendered and makes re-set stable.
# Override the family rule (not recommended): RIG_FORCE_ROSTER=1
# Target a different constitution: RIG_CONSTITUTION=/path/to/AGENTS.md
set -uo pipefail

RIG="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AG="${RIG_CONSTITUTION:-$RIG/AGENTS.md}"
SLOTS="workhorse frontier reserve"

say() { printf '\033[1;34m[turbo-rig]\033[0m %s\n' "$*"; }

families_in() {  # every family the name matches (a name can match several — that's ambiguity)
  local f out=""
  f=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$f" in *claude*|*opus*|*sonnet*|*haiku*) out="$out anthropic";; esac
  case "$f" in *codex*|*gpt*|*openai*|*chatgpt*|*o3*|*o4*) out="$out openai";; esac
  case "$f" in *glm*|*zai*|*zcode*)     out="$out zai";; esac
  case "$f" in *gemini*|*google*)       out="$out google";; esac
  case "$f" in *grok*|*xai*)            out="$out xai";; esac
  case "$f" in *kimi*|*moonshot*)       out="$out moonshot";; esac
  case "$f" in *deepseek*)              out="$out deepseek";; esac
  case "$f" in *qwen*)                  out="$out alibaba";; esac
  case "$f" in *mistral*)               out="$out mistral";; esac
  # uniform leading space per match, one strip at the end — no "leading-space
  # makes a single match look ambiguous" class of bug (selftest 3e regression)
  out="${out# }"
  [[ -n "$out" ]] || out="unknown"
  printf '%s' "$out"
}

stamp_all() {  # WORKHORSE FRONTIER RESERVE → atomic all-three stamp (tmp file + mv)
  /usr/bin/python3 - "$AG" "$WORKHORSE" "$FRONTIER" "$RESERVE" <<'PY'
import re, sys
path, values = sys.argv[1], sys.argv[2:5]
lines = open(path).readlines()
new_lines, ok = [], True
for slot, value in zip(("workhorse", "frontier", "reserve"), values):
    # fail closed on values that would corrupt the table cell/row
    if any(c in value for c in "|\n\r"):
        sys.stderr.write("roster.sh: value for %s contains | or newline — refused\n" % slot)
        ok = False
        continue
    anchor = "roster:%s" % slot
    filled = re.compile(r"<!-- %s -->[^|]*" % re.escape(anchor))
    unset = "_(%s unset)_" % anchor
    hit = 0
    out = []
    for line in lines:
        if anchor in line and line.rstrip().endswith("|"):
            if filled.search(line):
                # callable replacement: value is LITERAL, never a re template
                line = filled.sub(lambda m: "<!-- %s -->%s" % (anchor, value), line, count=1)
            elif unset in line:
                line = line.replace(unset, "<!-- %s -->%s" % (anchor, value))
            else:
                sys.stderr.write("roster.sh: roster row for %s has neither placeholder nor anchor — nothing written\n" % anchor)
                ok = False
            hit += 1
        out.append(line)
    if hit != 1:
        sys.stderr.write("roster.sh: expected exactly 1 row for %s, found %d — nothing written\n" % (anchor, hit))
        ok = False
    lines = out
if not ok:
    sys.exit(4)
open(path + ".rigtmp", "w").writelines(lines)
PY
  local rc=$?
  [[ $rc -ne 0 ]] && return $rc
  mv "${AG}.rigtmp" "$AG"
}

do_show() {
  [[ -f "$AG" ]] || { say "no constitution at $AG"; exit 2; }
  grep -n 'roster:' "$AG" | while IFS= read -r l; do
    printf '%s\n' "$l" | sed -E 's/\|?\s*<!-- roster:[a-z]+ -->//; s/_\(roster:[a-z]+ unset\)_/(unset)/'
  done
}

do_set() {  # WORKHORSE FRONTIER RESERVE set by caller
  [[ -f "$AG" ]] || { say "no constitution at $AG"; exit 2; }
  local wl fl rl fw ff fr n
  wl=$(families_in "$WORKHORSE"); fl=$(families_in "$FRONTIER"); rl=$(families_in "$RESERVE")
  fw=${wl%% *}; ff=${fl%% *}; fr=${rl%% *}
  # Family rule — refuse same-family builder+reviewer; WARN (never silent)
  # when a lane is unrecognized OR ambiguous (name matches several families —
  # first-match would hide the true model): an unverified rule is not a passed rule.
  for n in "$wl" "$fl"; do
    if [[ "$n" == unknown || "$n" == *" "* ]]; then
      say "WARNING: a builder/reviewer harness maps to [$n] — unrecognized or ambiguous."
      say "The never-same-family rule could NOT be verified. Confirm yourself that the reviewer is a different family."
      break
    fi
  done
  [[ "$wl" == unknown || "$wl" == *" "* ]] && fw=unverified
  [[ "$fl" == unknown || "$fl" == *" "* ]] && ff=unverified
  [[ "$rl" == unknown || "$rl" == *" "* ]] && fr=unverified
  if [[ "$fw" != unverified && "$ff" != unverified && "$fw" == "$ff" ]]; then
    if [[ "${RIG_FORCE_ROSTER:-}" == "1" ]]; then
      say "WARNING: workhorse and frontier/reviewer are the SAME family ($fw) — forced via RIG_FORCE_ROSTER=1. This deletes the cross-review effect; the gate becomes self-review."
    else
      say "REFUSED: workhorse and frontier/reviewer are the SAME family ($fw)."
      say "The reviewer is never the builder's family (constitution, roster rule). Pick a different family for one lane, or set RIG_FORCE_ROSTER=1 to override knowingly."
      exit 3
    fi
  fi
  if [[ "$fr" != unverified && "$fw" != unverified && "$fr" == "$fw" ]]; then
    if [[ "${RIG_FORCE_ROSTER:-}" == "1" ]]; then
      say "WARNING: reserve is the SAME family as the builder ($fr) — forced via RIG_FORCE_ROSTER=1. The gate's fallback reviewer would self-review."
    else
      say "REFUSED: reserve is the SAME family as the builder ($fr)."
      say "The gate auto-uses the reserve as a reviewer when auth exists — that fallback would be self-review. Pick a different family, or set RIG_FORCE_ROSTER=1 to override knowingly."
      exit 3
    fi
  fi
  # Atomic stamp: all three cells or none — a partial write could leave an
  # unchecked same-family pair on disk (old cell + new cell).
  stamp_all || { say "ABORTED: nothing written — constitution unchanged"; exit 4; }
  [[ "$fr" == unknown || "$fr" == *" "* ]] && say "note: reserve harness family unrecognized/ambiguous — family rule not verified for that lane"
  say "roster stamped ($AG):"
  say "  workhorse: $WORKHORSE  [$fw]"
  say "  frontier/reviewer: $FRONTIER  [$ff]"
  say "  reserve: $RESERVE  [$fr]"
}

do_ensure() {
  if ! grep -q '_(roster:.*unset)_' "$AG" 2>/dev/null; then
    say "roster already set (roster.sh show to view, set to change)"
    return 0
  fi
  if [[ -t 0 ]]; then
    say "constitution roster is unset — three prompts (Enter keeps the placeholder):"
    local w="" f="" r=""
    read -r -p "  workhorse / builder   (e.g. 'ZCode (GLM-5.3)'): " w
    read -r -p "  frontier + reviewer   (e.g. 'Claude Code (Max)'): " f
    read -r -p "  reserve / third lane  (e.g. 'Codex'): " r
    if [[ -n "$w" && -n "$f" && -n "$r" ]]; then
      WORKHORSE="$w"; FRONTIER="$f"; RESERVE="$r"; do_set
    else
      say "left unset — fill later: scripts/roster.sh set --workhorse ... --frontier ... --reserve ..."
    fi
  else
    say "constitution roster is unset — non-interactive shell, skipping prompts."
    say "fill it: scripts/roster.sh set --workhorse \"...\" --frontier \"...\" --reserve \"...\""
  fi
}

do_selftest() {
  local T rc=0
  T=$(mktemp -d) || exit 2
  cp "$AG" "$T/A"
  local A="$T/A"
  # Normalize to the SHIPPED (unset) state first — the interesting path is
  # placeholder→stamp, and the repo's own constitution may be stamped locally.
  /usr/bin/python3 - "$A" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
for slot in ("workhorse", "frontier", "reserve"):
    s = re.sub(r"<!-- roster:%s -->[^|]*" % slot, "_(roster:%s unset)_" % slot, s)
open(p, "w").write(s)
PY
  # 1. set stamps all three cells
  RIG_CONSTITUTION="$A" "$0" set --workhorse "ZCode (GLM-5.3)" --frontier "Claude Code (Max)" --reserve "Codex" >/dev/null 2>&1 \
    && grep -q 'roster:workhorse -->ZCode' "$A" && grep -q 'roster:frontier -->Claude' "$A" && grep -q 'roster:reserve -->Codex' "$A" \
    || { echo "FAIL: set did not stamp all three cells"; rc=1; }
  # 2. re-set replaces (idempotent change)
  RIG_CONSTITUTION="$A" "$0" set --workhorse "Aider CLI" --frontier "Codex (ChatGPT)" --reserve "Gemini CLI" >/dev/null 2>&1 \
    && grep -q 'roster:workhorse -->Aider CLI' "$A" || { echo "FAIL: re-set did not replace"; rc=1; }
  # 3. same-family builder+reviewer refused (fail closed)
  RIG_CONSTITUTION="$A" "$0" set --workhorse "Claude Code (Max)" --frontier "Claude Sonnet CLI" --reserve "Codex" >/dev/null 2>&1
  [[ $? -eq 3 ]] || { echo "FAIL: same-family roster was not refused"; rc=1; }
  # 3b. unknown family is allowed but loudly warned (never silent)
  local out3b
  out3b=$(RIG_CONSTITUTION="$A" "$0" set --workhorse "SomeNewCLI" --frontier "AnotherNewCLI" --reserve "Codex" 2>&1)
  [[ $? -eq 0 ]] && grep -q 'could NOT be verified' <<<"$out3b" \
    || { echo "FAIL: unknown family was silent or refused"; rc=1; }
  # 3c. ambiguous name (matches 2 families) warned as unverified
  local out3c
  out3c=$(RIG_CONSTITUTION="$A" "$0" set --workhorse "Claude Code (GLM)" --frontier "Codex" --reserve "Gemini CLI" 2>&1)
  [[ $? -eq 0 ]] && grep -q 'could NOT be verified' <<<"$out3c" \
    || { echo "FAIL: ambiguous family was silent or refused"; rc=1; }
  RIG_CONSTITUTION="$A" "$0" set --workhorse "Aider CLI" --frontier "Codex (ChatGPT)" --reserve "Gemini CLI" >/dev/null 2>&1
  # 3d. stamping is all-or-nothing: corrupt the frontier row → rc 4, workhorse untouched
  #     (normalize this copy too — the repo's own constitution may be stamped)
  local A2
  A2="$T/B"; cp "$AG" "$A2"
  /usr/bin/python3 - "$A2" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
for slot in ("workhorse", "frontier", "reserve"):
    s = re.sub(r"<!-- roster:%s -->[^|]*" % slot, "_(roster:%s unset)_" % slot, s)
open(p, "w").write(s)
PY
  /usr/bin/python3 - "$A2" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
open(p, "w").write(s.replace("_(roster:frontier unset)_", "row broken — no cell"))
PY
  RIG_CONSTITUTION="$A2" "$0" set --workhorse "ZCode (GLM)" --frontier "Claude Code" --reserve "Codex" >/dev/null 2>&1
  if [[ $? -eq 4 ]] && grep -q '_(roster:workhorse unset)_' "$A2"; then
    :
  else
    echo "FAIL: partial stamp was possible (not all-or-nothing)"; rc=1
  fi
  # 3e. reserve == builder family refused too (gate fallback reviewer = self-review)
  RIG_CONSTITUTION="$A" "$0" set --workhorse "ZCode (GLM)" --frontier "Claude Code" --reserve "GLM CLI" >/dev/null 2>&1
  [[ $? -eq 3 ]] || { echo "FAIL: same-family builder+reserve was not refused"; rc=1; }

  # 4. show strips the anchor and prints the roster rows
  #     (no grep -q here: -q closes the pipe early, show takes SIGPIPE, pipefail fails the test)
  RIG_CONSTITUTION="$A" "$0" show | grep 'Aider CLI' >/dev/null \
    && RIG_CONSTITUTION="$A" "$0" show | grep 'Gemini CLI' >/dev/null \
    && ! RIG_CONSTITUTION="$A" "$0" show | grep 'roster:' >/dev/null \
    || { echo "FAIL: show output"; rc=1; }
  rm -rf "$T"
  [[ $rc -eq 0 ]] && echo "roster.sh selftest: PASS"
  return $rc
}

case "${1:-}" in
  show)    do_show ;;
  set)
    WORKHORSE=""; FRONTIER=""; RESERVE=""
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --workhorse) [[ $# -ge 2 ]] || { echo "flag needs a value: $1" >&2; exit 2; }; WORKHORSE="$2"; shift 2 ;;
        --frontier)  [[ $# -ge 2 ]] || { echo "flag needs a value: $1" >&2; exit 2; }; FRONTIER="$2";  shift 2 ;;
        --reserve)   [[ $# -ge 2 ]] || { echo "flag needs a value: $1" >&2; exit 2; }; RESERVE="$2";   shift 2 ;;
        *) echo "unknown arg: $1 (try --workhorse/--frontier/--reserve)" >&2; exit 2 ;;
      esac
    done
    [[ -n "$WORKHORSE" && -n "$FRONTIER" && -n "$RESERVE" ]] \
      || { echo "usage: roster.sh set --workhorse \"...\" --frontier \"...\" --reserve \"...\" (all three)" >&2; exit 2; }
    do_set ;;
  ensure)  do_ensure ;;
  selftest) do_selftest ;;
  *) sed -n '2,17p' "$0"; exit 0 ;;
esac
