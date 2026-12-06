#!/usr/bin/env bash
# spec-init.sh — assemble a DRAFT spec (Objective Packet) from a GitHub issue.
# The Gather step: issue # in, draft bundle out — requirement from the issue,
# constraints from the repo's own AGENTS.md invariants, context pointers from
# memory/ keyword recall. The human edits, fills Verification, and signs; the
# gate (review.sh) consumes the finished spec. This tool only assembles the
# draft — it never sets Status above `draft` and never overwrites.
#
# Usage:  spec-init.sh <issue#> [-R owner/repo] [--selftest]
# Exit:   0 = draft written · 2 = error · 3 = --selftest failure
set -uo pipefail

SELFTEST=0; ISSUE=""; GH_REPO_OPT=""
needval() { [[ -n "${2:-}" ]] || { echo "spec-init: $1 needs a value" >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --selftest) SELFTEST=1; shift;;
    -R) needval "$1" "${2:-}"; GH_REPO_OPT="$2"; shift 2;;
    -*) echo "spec-init: unknown flag: $1" >&2; exit 2;;
    *) [[ -n "$ISSUE" ]] && { echo "spec-init: one issue number only (got '$ISSUE' and '$1')" >&2; exit 2; }; ISSUE="$1"; shift;;
  esac
done

# ---- pure helpers (fixture-pinned by --selftest) ------------------------------
slugify() {  # <title> -> stdout: [a-z0-9-]{1,40} slug, no leading/trailing dash
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed -e 's/^-//' -e 's/-*$//' | cut -c1-40 | sed -e 's/-$//'
}
clip() {  # <text> <max-lines> -> stdout: first N lines + explicit truncation marker when cut
  local total; total=$(printf '%s\n' "$1" | wc -l | tr -d ' ')
  if [[ "$total" -le "$2" ]]; then printf '%s' "$1"; else
    printf '%s\n' "$1" | awk -v n="$2" 'NR <= n'
    echo "… [$((total - $2)) more lines in the source — read it, do not guess]"
  fi
}
extract_invariants() {  # <agents-md-path> -> stdout: the '## Invariants' section body (may be empty)
  awk '/^## Invariants/{f=1;next} /^## /{f=0} f' "$1" 2>/dev/null
}
keywords() {  # <title> -> stdout: significant words for recall (len>=5, lowercased)
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '\n' | awk 'length($0) >= 5'
}

# ---- selftest: pure functions only, no network --------------------------------
if [[ $SELFTEST == 1 ]]; then
  [[ "$(slugify 'Gate Spec Lane — PR-declared contracts!')" == "gate-spec-lane-pr-declared-contracts" ]] \
    || { echo "selftest FAILED — slugify mangled the title"; exit 3; }
  S80=$(slugify "$(printf 'abcdefgh%.0s' {1..10})")
  [[ ${#S80} -le 40 && "$S80" != *- ]] || { echo "selftest FAILED — slug length/trailing-dash cap"; exit 3; }
  C=$(clip $'one\ntwo\nthree\nfour\nfive' 3)
  [[ "$C" == *"one"* && "$C" == *"three"* && "$C" == *"2 more lines in the source"* ]] \
    || { echo "selftest FAILED — clip lost the budget marker"; exit 3; }
  [[ "$(clip $'one\ntwo' 3)" == "one
two" ]] || { echo "selftest FAILED — clip must not mark an under-budget clip"; exit 3; }
  T=$(mktemp); printf '# p\n## Invariants\n- law one\n- law two\n## Other\n- not invariant\n' > "$T"
  IV=$(extract_invariants "$T")
  [[ "$IV" == *"law one"* && "$IV" == *"law two"* && "$IV" != *"not invariant"* ]] \
    || { echo "selftest FAILED — invariants extraction ran past its section"; rm -f "$T"; exit 3; }
  [[ -z "$(extract_invariants /nonexistent)" ]] || { echo "selftest FAILED — missing AGENTS.md must yield empty"; rm -f "$T"; exit 3; }
  rm -f "$T"
  KW=$(keywords 'Assemble Draft Specs from Issues (Gather)')
  [[ "$KW" == *assemble* && "$KW" == *draft* && "$KW" != *from* ]] \
    || { echo "selftest FAILED — keyword extraction kept stop/short words"; exit 3; }
  echo "spec-init selftest OK — slugify caps, clip budgets, invariants section, keywords"
  exit 0
fi

# ---- live path ----------------------------------------------------------------
[[ -n "$ISSUE" && "$ISSUE" =~ ^[0-9]+$ ]] || { echo "spec-init: usage: spec-init.sh <issue#> [-R owner/repo]" >&2; exit 2; }
command -v gh >/dev/null 2>&1 || { echo "spec-init: gh not available" >&2; exit 2; }

REPO_ARG=""; [[ -n "$GH_REPO_OPT" ]] && REPO_ARG="-R $GH_REPO_OPT"
ISSUE_JSON=$(gh issue view "$ISSUE" $REPO_ARG --json number,title,body,url,comments 2>&1) \
  || { echo "spec-init: issue #$ISSUE unreadable: $ISSUE_JSON" >&2; exit 2; }

# Parse once in python: title/url, clipped body, capped comments. All dynamic
# content reaches the spec FILE through this python writer — never through a
# shell heredoc (an issue body carrying $(...) or backticks must not execute;
# expansion holes in an issue-fed tool are the whole attack class it exists to
# close, not introduce).
PARSED=$(ISSUE_JSON="$ISSUE_JSON" python3 - <<'PY'
import json, os, sys
try:
    d = json.loads(os.environ["ISSUE_JSON"])
except Exception:
    sys.exit(3)
def clip(text, n):
    lines = (text or "").replace("\r\n", "\n").splitlines()
    if len(lines) <= n:
        return "\n".join(lines), 0
    return "\n".join(lines[:n]), len(lines) - n
title = (d.get("title") or "").strip()
picked = []
for c in (d.get("comments") or [])[:5]:
    who = (c.get("author") or {}).get("login", "unknown")
    when = (c.get("createdAt") or "")[:10]
    text, more = clip(c.get("body"), 30)
    suffix = f"\n… [{more} more lines]" if more else ""
    picked.append(f"- **{who}** {when}:\n\n{text}{suffix}")
sys.stdout.write(json.dumps({
    "title": title,
    "url": d.get("url") or "",
    "body": clip(d.get("body"), 80)[0],
    "body_more": clip(d.get("body"), 80)[1],
    "comments": "\n\n".join(picked),
    "n_comments": len(d.get("comments") or []),
}))
PY
) || { echo "spec-init: issue JSON parse failed" >&2; exit 2; }
get() { ISSUE_JSON="$PARSED" python3 -c "import json,os; print(json.loads(os.environ['ISSUE_JSON']).get('$1',''))"; }
TITLE=$(get title); URL=$(get url); BODY=$(get body)
NCOM=$(get n_comments); BODY_MORE=$(get body_more)
[[ -n "$TITLE" ]] || { echo "spec-init: issue #$ISSUE has no title — refusing" >&2; exit 2; }

SLUG=$(slugify "$TITLE"); [[ -n "$SLUG" ]] || SLUG="untitled"
# the draft lands in the REPO's specs/ — anchored to the toplevel like every
# other read here, not to the invocation cwd (gate round-1: invoked from a
# subdirectory, a cwd-relative target wrote scripts/specs/ while invariants
# read the root)
TOPLEVEL=$(git rev-parse --show-toplevel 2>/dev/null) || TOPLEVEL="."
mkdir -p "$TOPLEVEL/specs"
TARGET="$TOPLEVEL/specs/$(date +%F)-${SLUG}.md"
if [[ -e "$TARGET" ]]; then
  echo "spec-init: REFUSING — $TARGET already exists (specs are never overwritten; edit it or rename)" >&2
  exit 2
fi

# Constraints: the repo's own declared invariants, verbatim, provenance-marked.
INVARIANTS=$(extract_invariants "$TOPLEVEL/AGENTS.md")
INV_NOTE="— provenance: AGENTS.md ## Invariants"
[[ -n "$INVARIANTS" ]] || { INVARIANTS="_(no ## Invariants section found in AGENTS.md — add the repo's own constraints by hand)_"; INV_NOTE="(none found)"; }

# Context: keyword recall over memory/project-index.md — an APPROXIMATION.
# The two-pass recall law still applies to the agent that consumes the spec.
MEMORY_NOTE="_(no memory/project-index.md in this repo — recall manually)_"
KEYWORDS=$(keywords "$TITLE")
if [[ -f "$TOPLEVEL/memory/project-index.md" && -n "$KEYWORDS" ]]; then
  KW_RE=$(printf '%s\n' "$KEYWORDS" | sed 's/[]\/$*.^[]/\\&/g' | paste -sd'|' -)
  HITS=$(grep -iE "$KW_RE" "$TOPLEVEL/memory/project-index.md" 2>/dev/null | head -30)
  if [[ -n "$HITS" ]]; then
    MEMORY_NOTE="keyword hits in memory/project-index.md (approximate — run the two-pass recall before building):
$HITS"
  else
    MEMORY_NOTE="_(no keyword hits in memory/project-index.md — run the two-pass recall before building)_"
  fi
fi

TARGET="$TARGET" TITLE="$TITLE" ISSUE="$ISSUE" URL="$URL" BODY="$BODY" \
BODY_MORE="$BODY_MORE" NCOM="$NCOM" COMMENTS="$(get comments)" \
INVARIANTS="$INVARIANTS" INV_NOTE="$INV_NOTE" MEMORY_NOTE="$MEMORY_NOTE" \
LC=$(basename "$TOPLEVEL" 2>/dev/null) \
python3 - <<'PY'
import json, os
v = {k: os.environ[k] for k in ("TARGET","TITLE","ISSUE","URL","BODY","BODY_MORE",
                                "NCOM","COMMENTS","INVARIANTS","INV_NOTE","MEMORY_NOTE","LC")}
body_more = "\n\n… [body truncated — read issue #%s in full]" % v["ISSUE"] if v["BODY_MORE"] not in ("", "0") else ""
content = f"""# Spec: {v['TITLE']}

- **Date:** {__import__('datetime').date.today().isoformat()}
- **Status:** draft
- **Repo / path:** {v['LC']}
- **Builder:** _(fill — zcode | claude | human)_
- **Reviewer:** must be a different agent than builder (Law 1)
- **Signoff:**
  _(empty at draft — fill on the label line when approving)_
- **Source:** issue #{v['ISSUE']} — {v['URL']}

## Intent
> GATHERED DRAFT from issue #{v['ISSUE']} — edit down to one paragraph stating
> the outcome for a human (what breaks or blocks without this).
{v['BODY']}{body_more}

## Constraints
> Verbatim from AGENTS.md `## Invariants` {v['INV_NOTE']}. These are claims the gate's reviewer checks.
{v['INVARIANTS']}

## Gathered context (delete this section when absorbed into Intent/Delta)
- Issue comments: {v['NCOM']} total, first 5 shown below (each capped at 30 lines).

{v['COMMENTS'] or '_(none)_'}

- Memory recall (keyword-approximate):
{v['MEMORY_NOTE']}

## Delta — what changes (and only what changes)
- **BEHAVIOR:** [NEEDS CLARIFICATION — derive from the issue, today → after]
- **DATA:** [schema/state changes, or "none"]
- **INTERFACE:** [API/CLI/UI surface, or "none"]
- **NON-goals:** [explicitly out of scope — guards against scope creep]

## Tasks
- [ ] [NEEDS CLARIFICATION — break the delta into tasks]

## Verification (evals)
[NEEDS CLARIFICATION — exact commands and expected output, written BEFORE
implementation; machine-checkable where possible. The gate injects this
section as acceptance criteria when the PR declares `Spec: <this file>`
via a body line or a `Spec:` commit trailer.]

## Open questions
[NEEDS CLARIFICATION markers resolve before implementation starts.]
"""
with open(v["TARGET"], "w") as fh:
    fh.write(content)
PY
WROTE=$?

if [[ $WROTE -ne 0 ]]; then
  echo "spec-init: draft write failed" >&2
  exit 2
fi

echo "spec-init: draft written: ${TARGET#$TOPLEVEL/}"
echo "spec-init: next — edit Intent down to one paragraph, fill Delta/Tasks/Verification, get signoff."
echo "spec-init: declare the spec on the PR by body line or head-commit trailer:"
echo "spec-init:   Spec: ${TARGET#$TOPLEVEL/}"
exit 0
