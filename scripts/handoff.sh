#!/usr/bin/env bash
# handoff.sh — the "transfer this to the plane" verb, scripted (handoffs/README.md, spec §5.3).
#
# The problem it fixes: handing in-progress work from the cockpit (laptop) to the
# always-on plane meant hand-copying a template, remembering the pointers, and
# fighting a stale/dirty local main just to get the bundle onto the ledger. This
# script does every mechanical part and never touches your working tree:
#
#   - gathers the pointers (project repo, branch, unpushed/uncommitted state,
#     open PR, last commits) into the bundle automatically
#   - builds each ledger commit with git plumbing ON TOP OF origin/main — your
#     local main can be a thousand commits behind and dirty; it does not matter
#   - OUT ships the bundle as branch handoff/<slug> (a branch push — always
#     agent-legal). The PLANE's claim reads that branch directly and lands the
#     bundle on main; only the plane's verbs, or a human operator's explicit `push`, ever
#     advance main. Sessions never push main (Law 3 / the guard).
#
# Usage:
#   handoff.sh out <slug> [options]           cockpit: write + ship the bundle
#       --task "..."           one-line what (required unless --body)
#       --done "..." --todo "..."   state lines (else left as TODO markers)
#       --resume "..."         exact first commands for the picker
#       --body <file>          supply Task/State/DoD/Resume wholesale (agents)
#       --repo <dir>           project repo to point at (default: $PWD)
#       --note "..."           extra header line
#       --dry-run              print the bundle, stage nothing
#       --no-push              stage the branch locally, don't ship it
#   handoff.sh push <slug>                     land the staged/shipped branch on
#                                               main (a human operator or the configured plane — never a session)
#   handoff.sh claim <bundle> [--plane <id>] [--push]
#       plane: move the bundle (on main OR on a handoff/* branch) to
#       handoffs/active/, log the claim, push main, delete the shipped branch
#   handoff.sh heartbeat <bundle> [--note "..."] [--plane <id>] [--push]
#       plane: dated line on the active bundle (at least every 30 min); refuses
#       if another plane left a -reclaim note (stand down instead)
#   handoff.sh done <bundle> [--note "..."] [--plane <id>] [--push]
#       plane: closing line, move to handoffs/done/, push main
#   handoff.sh list                            ledger view: unclaimed on main,
#       shipped on handoff/* branches, active (with staleness), done count
#   handoff.sh --selftest                      offline fixtures (temp repos,
#       incl. a second clone claiming a branch-shipped bundle)
#
# <bundle> is the file name, with or without the handoffs/ prefix
# (e.g. 2026-10-16-foo.md). All ledger reads/writes go to origin of the rig
# repo this script lives in, printed as ~/turbo-rig where that is the checkout.
# --rig <dir> selects your shared private ledger checkout.
#
# Exit codes: 0 ok · 1 push rejected / race lost / name exists · 2 usage · 3 no repo / fetch failed · 4 ambiguous ledger.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true   # bash ≥4.4: errexit also inside $(...); 3.2 just skips

say() { printf 'HANDOFF · %s\n' "$*" >&2; }
die() { printf 'HANDOFF · ERROR: %s\n' "$1" >&2; exit "${2:-2}"; }
usage() { awk 'NR>1 && /^# / {sub(/^# ?/,""); print} NR>1 && !/^#/ {exit}' "$0" >&2; exit 2; }
need() { [[ -n "${2:-}" ]] || die "$1 needs a value"; }   # values may start with '-' (e.g. --note "-reclaim …")
# tmpf <tag>: portable temp file — BSD mktemp needs the X's LAST (no .md suffix)
tmpf() { local d=${TMPDIR:-/tmp}; mktemp "${d%/}/handoff-$1.XXXXXX"; }

# --- parse --------------------------------------------------------------------
SLUG=""; TASK=""; DONE_S=""; TODO_S=""; RESUME=""; BODY=""; PROJ=""
NOTE=""; DRY=0; NOPUSH=0; PUSH=0; PLANE=""; SELFTEST=0; RIG=""; AUTOPICKUP=0
CMD="${1:-}"; shift || true
case "$CMD" in
  out|push|claim|heartbeat|done|list) ;;
  --selftest) SELFTEST=1 ;;
  -h|--help|help|"") usage ;;
  *) die "unknown verb: $CMD (see --help)" 2 ;;
esac
while [[ $# -gt 0 ]]; do
  case "$1" in
    --task)    need "$1" "${2:-}"; TASK=$2;    shift 2;;
    --done)    need "$1" "${2:-}"; DONE_S=$2;  shift 2;;
    --todo)    need "$1" "${2:-}"; TODO_S=$2;  shift 2;;
    --resume)  need "$1" "${2:-}"; RESUME=$2;  shift 2;;
    --body)    need "$1" "${2:-}"; BODY=$2;    shift 2;;
    --repo)    need "$1" "${2:-}"; PROJ=$2;    shift 2;;
    --rig)     need "$1" "${2:-}"; RIG=$2;     shift 2;;
    --note)    need "$1" "${2:-}"; NOTE=$2;    shift 2;;
    --plane)   need "$1" "${2:-}"; PLANE=$2;   shift 2;;
    --dry-run)  DRY=1;    shift;;
    --no-push)  NOPUSH=1; shift;;
    --push)     PUSH=1;   shift;;
    --autopickup) AUTOPICKUP=1; shift;;
    -*) die "unknown flag for $CMD: $1" 2 ;;
    *)  if [[ -z "$SLUG" ]]; then SLUG=$1; else die "unexpected second positional: $1" 2; fi; shift;;
  esac
done
if [[ -n "$PLANE" ]]; then [[ "$PLANE" =~ ^[A-Za-z0-9._-]+$ ]] || die "--plane may only use A-Za-z0-9._- (it is a log-line field)" 2; fi
if [[ $DRY == 1 && "$CMD" != "out" ]]; then die "--dry-run applies to out only — plane verbs and push have no preview mode" 2; fi
# one-line values only: a newline in a --note/--task could forge a ## Log line
no_nl() { if [[ "$2" == *$'\n'* || "$2" == *$'\r'* ]]; then die "$1 must be a single line (use --body <file> for long content)" 2; fi; }
no_nl --task "$TASK"; no_nl --done "$DONE_S"; no_nl --todo "$TODO_S"; no_nl --resume "$RESUME"; no_nl --note "$NOTE"

# --- rig repo and display path --
if (( ! SELFTEST )); then
  kit=$(cd "$(dirname "$0")/.." && pwd -P)
  if [[ -z "$RIG" ]]; then
    top=$(git -C "$kit" rev-parse --show-toplevel 2>/dev/null) || top=""
    [[ "$top" == "$kit" ]] || die "provide a ledger checkout with --rig (no kit git repo at $kit)" 3
    RIG="$kit"
  fi
  printf -v HANDOFF_CMD 'bash %q' "$kit/scripts/handoff.sh"
  printf -v LEDGER_ARG '%q' "$RIG"
  git -C "$RIG" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repo: $RIG" 3
  RIG_PRINT="$LEDGER_ARG"
  if [[ -d "$HOME/turbo-rig" && "$(cd "$HOME/turbo-rig" && pwd -P)" == "$(cd "$RIG" && pwd -P)" ]]; then
    RIG_PRINT='~/turbo-rig'
  fi
fi

# One fetch per verb, then ONE snapshot SHA ($BASE) for every eligibility check, tree
# read and parent — never the mutable symbolic origin/main. Two invocations sharing a
# checkout (cron heartbeat + a manual verb) can fetch concurrently; a commit whose tree
# came from an older main than its parent would fast-forward main while reverting the
# intervening change. $BASE makes that impossible: tree, parent and checks agree.
BASE=""
fetch_origin() {
  git -C "$RIG" fetch -q --prune origin || die "cannot fetch origin (offline?)" 3
  BASE=$(git -C "$RIG" rev-parse --verify -q origin/main) || die "origin/main missing" 3
}
base_tip()     { [[ -n "$BASE" ]] || die "internal: no ledger snapshot (fetch_origin not called)" 3; printf '%s' "$BASE"; }
plane_id() {
  if [[ -z "$PLANE" ]]; then PLANE=${PLANE_ID:-$(hostname -s)}; fi   # --plane > $PLANE_ID > hostname
  [[ "$PLANE" =~ ^[A-Za-z0-9._-]+$ ]] || die "plane id '$PLANE' is not a valid log field (fix --plane / PLANE_ID)" 2
  printf '%s' "$PLANE"
}
ts()           { date -u '+%Y-%m-%d %H:%MZ'; }
norm()         { case "$1" in handoffs/*) printf '%s' "${1#handoffs/}";; *) printf '%s' "$1";; esac; }
valid_slug()   { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] || die "slug may only use A-Za-z0-9._- : $1" 2; }
valid_name()   { [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[A-Za-z0-9._-]+\.md$ ]] || die "not a bundle name (expected YYYY-MM-DD-slug.md): $1" 2; }
# header_marked <ref>:<path>: autopickup mark in the METADATA region only (before
# the first ## heading or the --- boundary) — the same rule the dispatcher enforces
header_marked() {
  git -C "$RIG" show "$1" 2>/dev/null | awk '
    BEGIN { h = 1 }
    /^## / || /^---[[:space:]]*$/ { h = 0 }
    h && /^\*\*Autopickup:\*\* yes([[:space:]]|$)/ { f = 1 }
    END { exit !f }'
}

# branch_adds <ref> <path>: true when the branch TIP adds exactly this path (status A).
# Match on the tip's diff — never on "the tree contains it": a branch built after
# bundle A landed on main inherits A.md in its tree without owning it.
branch_adds() { git -C "$RIG" diff-tree --no-commit-id -r --name-status "$1" | grep -qxF "$(printf 'A\t%s' "$2")"; }

# bundle_src <name> -> prints the ref holding handoffs/<name>: origin/main, or the
# origin/handoff/* branch whose tip ADDS it (OUT ships bundles as branches until claimed).
# Two branches adding the same name = someone can forge a pickup → refused, not guessed.
bundle_src() {
  local n=$1 ref matches="" count
  if git -C "$RIG" cat-file -e "$BASE:handoffs/$n" 2>/dev/null; then printf '%s' "$BASE"; return 0; fi
  for ref in $(git -C "$RIG" for-each-ref --format='%(refname:short)' 'refs/remotes/origin/handoff/*'); do
    if branch_adds "$ref" "handoffs/$n"; then matches="$matches $ref"; fi
  done
  count=$(printf '%s' "$matches" | wc -w | tr -d ' ')
  if [[ "$count" -gt 1 ]]; then
    say "ambiguous: $count branches add handoffs/$n ($matches ) — a forged pickup is possible; delete the extras, keep one"
    return 4
  fi
  if [[ -z "$matches" ]]; then return 1; fi
  printf '%s' "${matches# }"
}

# ledger_commit <msg> <remove-path|-> <add-path> <content-file>
# One commit on top of origin/main, built with plumbing — no working tree touched.
# Every step is checked explicitly: this runs inside $(...), where errexit is
# unreliable, and a half-built tree would push a ledger that LOST a bundle.
ledger_commit() {
  local msg=$1 rmp=$2 addp=$3 content=$4 idxdir idx tree blob commit
  [[ -s "$content" ]] || die "ledger_commit: empty content for $addp" 3
  idxdir=$(mktemp -d "${TMPDIR:-/tmp}/handoff-idx.XXXXXX") || die "mktemp failed" 3
  lc_fail() { rm -rf "$idxdir"; die "$@"; }   # die exits, skipping any RETURN trap — clean up first
  idx="$idxdir/index"
  GIT_INDEX_FILE=$idx git -C "$RIG" read-tree "$(base_tip)" || lc_fail "read-tree of the ledger snapshot failed" 3
  if [[ "$rmp" != "-" ]]; then
    GIT_INDEX_FILE=$idx git -C "$RIG" update-index --force-remove "$rmp" || lc_fail "cannot remove $rmp from index" 3
  fi
  blob=$(git -C "$RIG" hash-object -w "$content") || lc_fail "hash-object failed for $content" 3
  GIT_INDEX_FILE=$idx git -C "$RIG" update-index --add --cacheinfo "100644,$blob,$addp" || lc_fail "update-index failed for $addp" 3
  tree=$(GIT_INDEX_FILE=$idx git -C "$RIG" write-tree) || lc_fail "write-tree failed" 3
  commit=$(git -C "$RIG" commit-tree "$tree" -p "$(base_tip)" -m "$msg") || lc_fail "commit-tree failed" 3
  rm -rf "$idxdir"
  # invariant: the built commit holds the target and (for a move) dropped the source
  git -C "$RIG" cat-file -e "$commit:$addp" 2>/dev/null || die "built commit lacks $addp — refusing" 3
  if [[ "$rmp" != "-" && "$rmp" != "$addp" ]]; then
    ! git -C "$RIG" cat-file -e "$commit:$rmp" 2>/dev/null || die "built commit still has $rmp — refusing" 3
  fi
  printf '%s' "$commit"
}

read_ledger() { # <ref> <path> -> bundle content from that ref
  git -C "$RIG" show "$1:$2" 2>/dev/null \
    || die "not on the ledger ($1:$2) — fetch + run: $HANDOFF_CMD list --rig $LEDGER_ARG" 3
}

# append_log <src-ref> <path> <line> -> path of a temp file with the new content
append_log() {
  local src=$1 in_p=$2 line=$3 tmp t2
  tmp=$(tmpf log) || die "mktemp failed" 3
  read_ledger "$src" "$in_p" > "$tmp" || exit 3
  # normalize before appending: the ledger is LF, and the new log line must start on
  # its own line — a blob with CRLF endings or no trailing newline (both possible on
  # a hand-pushed, untrusted handoff branch) would glue the appended line onto body
  # text and forge the ownership scan
  t2=$(tmpf norm) || { rm -f "$tmp"; die "mktemp failed" 3; }
  if ! tr -d '\r' < "$tmp" > "$t2"; then rm -f "$tmp" "$t2"; die "cannot normalize $in_p" 3; fi
  mv "$t2" "$tmp"
  if [ -n "$(tail -c1 "$tmp")" ]; then printf '\n' >> "$tmp"; fi
  if ! grep -q '^## Log' "$tmp"; then printf '\n## Log\n' >> "$tmp"; fi   # a hand-pushed bundle may lack the heading
  printf -- '- %s %s: %s\n' "$(ts)" "$(plane_id)" "${line:-log}" >> "$tmp" || { rm -f "$tmp"; die "cannot write $tmp" 3; }
  printf '%s' "$tmp"
}

# --- out: cockpit side ----------------------------------------------------------
do_out() {
  if [[ -z "$SLUG" ]]; then die "out needs a slug: handoff.sh out <slug>"; fi
  valid_slug "$SLUG"
  if [[ -z "$TASK" && -z "$BODY" ]]; then die "out needs --task (or --body)"; fi
  fetch_origin
  local name bundle t dir br url="" dirty=0 unpushed="" pr="(none open)" last="" sess="" oldpath
  name="$(date -u +%F)-$SLUG.md"   # UTC, like every log stamp — no midnight disagreement
  t=$(ts)
  # refuse to shadow an existing bundle (main unclaimed/active/done, or a shipped branch);
  # an ambiguous name (rc 4) is also a hard stop — a third copy would not resolve it
  bundle_src "$name" >/dev/null 2>&1 && rc=0 || rc=$?
  if [[ $rc -eq 0 || $rc -eq 4 ]] \
     || git -C "$RIG" cat-file -e "$BASE:handoffs/active/$name" 2>/dev/null \
     || git -C "$RIG" cat-file -e "$BASE:handoffs/done/$name" 2>/dev/null; then
    die "a bundle named $name already exists (main, active/, done/, or a handoff branch) — pick a different slug" 1
  fi
  # a leftover origin/handoff/<slug> from an earlier day: busy if its bundle is still only
  # on the branch (unclaimed), stale if that bundle has since landed on main → drop it.
  # Never on --dry-run: a preview must not mutate the remote.
  if [[ $DRY == 0 ]] && git -C "$RIG" rev-parse -q --verify "refs/remotes/origin/handoff/$SLUG" >/dev/null; then
    local oldsha; oldsha=$(git -C "$RIG" rev-parse -q --verify "refs/remotes/origin/handoff/$SLUG")
    oldpath=$(git -C "$RIG" diff-tree --no-commit-id --name-only -r "$oldsha" | head -1)
    if [[ -n "$oldpath" && -z "$(ledger_state "$(norm "$oldpath")")" ]]; then
      die "slug $SLUG is busy: shipped bundle $(norm "$oldpath") is still unclaimed on origin/handoff/$SLUG — claim or land it, or pick another slug" 1
    fi
    # lease on the inspected sha: a branch replaced concurrently must not be deleted
    delete_transport_branch "handoff/$SLUG" "$oldsha" \
      || { git -C "$RIG" ls-remote -q --exit-code -h origin "refs/heads/handoff/$SLUG" >/dev/null 2>&1 \
           && die "origin/handoff/$SLUG changed under us (replaced concurrently) or could not be deleted — re-run out" 1; :; }
  fi

  # -- gather pointers from the project repo (failures noted, never fatal)
  dir=${PROJ:-$PWD}
  if git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    br=$(git -C "$dir" branch --show-current 2>/dev/null || true)
    [[ -n "$br" ]] || br="(detached)"
    url=$(git -C "$dir" remote get-url origin 2>/dev/null || echo "(no origin remote)")
    url=$(printf '%s' "$url" | sed -E 's#(://)[^/@]+@#\1#')   # never ship user:token@ from an https remote
    dirty=$(git -C "$dir" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
    last=$(git -C "$dir" log -3 --format='- %h %s' 2>/dev/null || true)
    if git -C "$dir" rev-parse -q --verify '@{u}' >/dev/null 2>&1; then
      local n_up; n_up=$(git -C "$dir" rev-list --count '@{u}..HEAD' 2>/dev/null || echo '?')
      if [[ "$n_up" =~ ^[0-9]+$ ]] && (( n_up > 0 )); then unpushed="$n_up unpushed commit(s)"; fi
    else
      unpushed="no upstream (branch never pushed)"
    fi
    if [[ -z "${HANDOFF_NO_GH:-}" ]] && command -v gh >/dev/null 2>&1; then
      pr=$( cd "$dir" && GH_PROMPT_DISABLED=1 gh pr view --json number,url -q '"#\(.number) \(.url)"' 2>/dev/null || echo "(none open)" )
    fi
  else
    br="(no git repo at $dir)"
  fi
  local sessdir
  for sessdir in "${RIG_WORKSPACE:-$PWD}/turbo-rig/active-session" "$PWD/turbo-rig/active-session"; do
    if [[ -z "$sess" && -f "$sessdir" ]]; then sess=$(cat "$sessdir" 2>/dev/null || true); fi
  done

  # -- render
  bundle=$(tmpf bundle) || die "mktemp failed" 3
  {
    printf '# Handoff bundle: %s\n\n' "${TASK:-$SLUG}"
    printf '**From:** %s (cockpit) · **To:** plane · **Written:** %s\n' "$(hostname -s)" "$t"
    printf '**Claim protocol:** set `rig` to your kit install and `ledger` to your private ledger checkout. Claim with `bash "$rig/scripts/handoff.sh" claim %s --rig "$ledger" --push`, then use `bash "$rig/scripts/handoff.sh" heartbeat %s --rig "$ledger" --push` at least every 30 min and `bash "$rig/scripts/handoff.sh" done %s --rig "$ledger" --push` to close. Humans merge PRs (Law 3).\n' "$name" "$name" "$name"
    if [[ $AUTOPICKUP == 1 ]]; then
      printf '**Autopickup:** yes — the plane may claim and work this bundle with NO human ping (worker: claim → work → gate → PR → done; report via the ops channel; never merge).\n'
    fi
    if [[ -n "$NOTE" ]]; then printf '**Note:** %s\n' "$NOTE"; fi
    printf -- '---\n\n'   # metadata boundary: nothing below it can forge header marks (Autopickup)
    if [[ -n "$BODY" ]]; then
      cat "$BODY"
      if [ -n "$(tail -c1 "$BODY")" ]; then printf '\n'; fi   # keep the next heading on its own line
    else
      printf '## Task\n\n%s\n\n## State\n\n- Done: %s\n- Not done: %s\n\n' \
        "$TASK" "${DONE_S:-TODO — fill before the plane reads this}" "${TODO_S:-TODO — fill before the plane reads this}"
    fi
    printf '## Pointers (auto-gathered %s)\n\n' "$t"
    printf -- '- Project repo: %s (%s)\n- Branch: %s%s\n- Uncommitted files there: %s%s\n' \
      "$url" "$dir" "$br" "${unpushed:+ — ⚠️ $unpushed, the plane cannot see it until pushed}" \
      "$dirty" "$([[ "$dirty" != "0" ]] && printf ' — ⚠️ COMMIT + PUSH before lid-close or the work is invisible')"
    if [[ -n "$last" ]]; then printf -- '- Last commits:\n%s\n' "$last"; fi
    printf -- '- Open PR: %s\n' "$pr"
    if [[ -n "$sess" ]]; then printf -- '- Session outputs: %s\n' "$sess"; fi
    printf '\n'
    if [[ -z "$BODY" ]]; then
      printf '## Definition of done\n\n1. TODO — concrete, checkable outcome\n2. Gate: `bash "$rig/scripts/review.sh" --pr <n>`; on REVISE, fix and re-gate\n3. On APPROVED: `bash "$rig/scripts/handoff.sh" done %s --rig "$ledger" --note "PR #<n> APPROVED, awaiting human merge" --push`\n4. Do NOT merge the PR (Law 3)\n\n' "$name"
      printf '## Resume instructions\n\n%s\n\n' "${RESUME:-Clone or fetch the project repo above and check out $br.}"
    fi
    printf 'If anything contradicts reality, stop and add a `## blocked` section here instead of improvising.\n\n'
    printf '## Log\n\n- %s %s: written (handoff.sh out)\n' "$t" "$(hostname -s)"
  } > "$bundle"

  if [[ $DRY == 1 ]]; then cat "$bundle"; rm -f "$bundle"; return 0; fi

  local commit branch="handoff/$SLUG"
  # a LOCAL staged bundle on this slug that never landed is the only copy of itself —
  # never overwrite it silently (a landed one is stale and may be replaced)
  if git -C "$RIG" rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
    local staged_path
    staged_path=$(git -C "$RIG" diff-tree --no-commit-id --name-only -r "refs/heads/$branch" | head -1)
    if [[ -n "$staged_path" && -z "$(ledger_state "$(norm "$staged_path")")" ]]; then
      rm -f "$bundle"
      die "slug $SLUG already has a locally staged bundle $(norm "$staged_path") that never landed — ship it (git -C $RIG_PRINT push origin $branch) or drop it (git -C $RIG_PRINT branch -D $branch)" 1
    fi
  fi
  commit=$(ledger_commit "handoff: out $name (branch $branch)" - "handoffs/$name" "$bundle") || die "could not build the ledger commit" 3
  rm -f "$bundle"
  git -C "$RIG" update-ref "refs/heads/$branch" "$commit"
  printf '%s\n' "$name"   # stdout: the bundle name (scriptable)

  if (( dirty > 0 )); then say "⚠️  $dirty uncommitted file(s) in $dir — the plane cannot see them. Commit + push that branch before you close the lid."; fi
  if [[ -n "$unpushed" ]]; then say "⚠️  project branch problem: $unpushed — push it or the plane cannot see the work."; fi

  if [[ $NOPUSH == 1 ]]; then
    say "bundle staged on local branch $branch (not pushed). Ship it: git -C $RIG_PRINT push origin $branch"
    return 0
  fi
  if git -C "$RIG" push -q origin "$branch" 2>/dev/null; then
    say "bundle SHIPPED: branch $branch → origin (bundle handoffs/$name, on top of origin/main $(base_tip | cut -c1-7))"
    if [[ $AUTOPICKUP == 1 ]]; then
      say "AUTOPICKUP marked — IF a dispatcher watches this repo it will claim and work this on its own. No dispatcher is shipped in this repo: without one the bundle waits on the handoff/<slug> branch until a session claims it (list shows it)."
    fi
    say "paste in your ops channel (Slack/Telegram/wherever the plane listens):"
    say "  Pick up handoff branch $branch — bundle handoffs/$name per handoffs/README.md. Set rig and ledger to the plane’s local paths, then run bash \"\$rig/scripts/handoff.sh\" claim $name --rig \"\$ledger\" --push. Continue $br, gate, open a PR, do not merge."
    say "now: commit/push any project WIP, then close the lid. The Mac session suspends — leave it parked once the plane claims."
  else
    say "branch push FAILED (guard or network). Bundle is safe on local branch $branch."
    say "from your own Terminal: git -C $RIG_PRINT push origin $branch"
    exit 1
  fi
}

# ledger_state <name> -> unclaimed | active | done | "" (not on main at all)
ledger_state() {
  local n=$1
  if git -C "$RIG" cat-file -e "$BASE:handoffs/active/$n" 2>/dev/null; then printf 'active'
  elif git -C "$RIG" cat-file -e "$BASE:handoffs/done/$n" 2>/dev/null; then printf 'done'
  elif git -C "$RIG" cat-file -e "$BASE:handoffs/$n" 2>/dev/null; then printf 'unclaimed'
  fi
}

# branch_bundle_path <ref> -> the one bundle path a handoff branch tip adds; dies otherwise.
# GATE-BYPASS GUARD: anyone may push a handoff/* branch, so its history is untrusted.
# Nothing from it ever reaches main except this single markdown blob, rebuilt on origin/main.
branch_bundle_path() {
  local ref=$1 words n status path
  words=$(git -C "$RIG" rev-list --parents -n1 "$ref" | wc -w | tr -d ' ')
  [[ "$words" == 2 ]] || die "refusing: $ref tip is not a single-parent commit" 1
  n=$(git -C "$RIG" diff-tree --no-commit-id -r --name-status "$ref" | wc -l | tr -d ' ')
  [[ "$n" == 1 ]] || die "refusing: $ref changes $n paths — a handoff branch may add exactly one bundle" 1
  status=$(git -C "$RIG" diff-tree --no-commit-id -r --name-status "$ref" | cut -f1)
  path=$(git -C "$RIG" diff-tree --no-commit-id -r --name-status "$ref" | cut -f2)
  [[ "$status" == "A" ]] || die "refusing: $ref modifies $path — only an added bundle may land" 1
  [[ "$path" =~ ^handoffs/[0-9]{4}-[0-9]{2}-[0-9]{2}-[A-Za-z0-9._-]+\.md$ ]] \
    || die "refusing: $ref adds $path — not a dated bundle under handoffs/" 1
  printf '%s' "$path"
}

# delete_transport_branch <short> <expected-sha>: delete origin/<short> ONLY if it still
# points at the commit we inspected — a lease. A branch replaced concurrently (between
# our fetch and this delete) carries someone else's bundle and must survive.
delete_transport_branch() {
  git -C "$RIG" push -q --force-with-lease="refs/heads/$1:$2" origin ":refs/heads/$1" 2>/dev/null
}

# drop_shipped_branch <name>: best-effort cleanup of every handoff/* branch (remote and
# local) whose TIP ADDS this bundle — once it is on main the branch is a stale duplicate
# that would make `list` lie and a same-slug `out` fail its branch push. Sibling branches
# that merely inherit the file in their tree are left alone (they own other bundles).
drop_shipped_branch() {
  local n=$1 ref sha
  for ref in $(git -C "$RIG" for-each-ref --format='%(refname:short)' 'refs/remotes/origin/handoff/*'); do
    if branch_adds "$ref" "handoffs/$n"; then
      sha=$(git -C "$RIG" rev-parse -q --verify "refs/remotes/$ref") || continue
      if delete_transport_branch "${ref#origin/}" "$sha"; then
        git -C "$RIG" update-ref -d "refs/remotes/$ref" 2>/dev/null || true
      else
        say "note: $ref changed under us or is already gone — left alone (the bundle is landed)"
      fi
    fi
  done
  for ref in $(git -C "$RIG" for-each-ref --format='%(refname)' 'refs/heads/handoff/*'); do
    if branch_adds "$ref" "handoffs/$n"; then git -C "$RIG" update-ref -d "$ref"; fi
  done
}

# --- push: land a staged/shipped handoff bundle on main (a human operator or the configured plane — never a session)
do_push() {
  if [[ -z "$SLUG" ]]; then die "push needs a slug"; fi
  valid_slug "$SLUG"
  local branch ref tries=0 path name commit tmp state
  branch="handoff/$SLUG"; ref="refs/heads/$branch"   # separate lines: `local a=1 b=$a` expands $a too early
  fetch_origin
  # cross-machine: fetch the shipped branch if this checkout doesn't have it staged
  if ! git -C "$RIG" rev-parse -q --verify "$ref" >/dev/null; then
    git -C "$RIG" fetch -q origin "+refs/heads/$branch:$ref" 2>/dev/null || true
  fi
  git -C "$RIG" rev-parse -q --verify "$ref" >/dev/null || die "no staged branch $branch anywhere (run out first)" 3
  path=$(branch_bundle_path "$ref") || exit 1
  name=$(norm "$path")
  # a local AND a remote handoff/<slug> that differ: only proceed when they carry the
  # byte-identical bundle — otherwise landing the local one would delete the shipped one
  local rsha lsha rpath
  if rsha=$(git -C "$RIG" rev-parse -q --verify "refs/remotes/origin/$branch") \
     && lsha=$(git -C "$RIG" rev-parse -q --verify "$ref") && [[ "$rsha" != "$lsha" ]]; then
    rpath=$(branch_bundle_path "refs/remotes/origin/$branch") || exit 1
    if [[ "$rpath" != "$path" ]] \
       || [[ "$(git -C "$RIG" rev-parse "$ref:$path")" != "$(git -C "$RIG" rev-parse "refs/remotes/origin/$branch:$rpath")" ]]; then
      die "divergent: local $branch and origin/$branch carry different bundles ($path vs $rpath) — drop the local one (git -C $RIG_PRINT branch -D $branch) or re-run out, then retry" 1
    fi
  fi
  # same ambiguity guard as claim: two branches adding this name = forged pickup
  local other others=""
  for other in $(git -C "$RIG" for-each-ref --format='%(refname:short)' 'refs/remotes/origin/handoff/*'); do
    if [[ "$other" != "origin/$branch" ]] && branch_adds "$other" "$path"; then others="$others $other"; fi
  done
  if [[ -n "$others" ]]; then
    say "ambiguous: these also add $path:$others"
    die "refusing to land — another branch also adds $path; delete the extras, keep one" 4
  fi
  while (( tries++ < 3 )); do
    # lifecycle guard: never resurrect a bundle the plane already claimed or archived
    state=$(ledger_state "$name")
    if [[ -n "$state" ]]; then
      die "$name is already on the ledger as '$state' — nothing to land. Drop the stale local branch: git -C $RIG_PRINT branch -D $branch" 1
    fi
    # ALWAYS rebuild from the one blob on the current origin/main — the branch tip itself never lands
    tmp=$(tmpf land) || die "mktemp failed" 3
    git -C "$RIG" show "$ref:$path" > "$tmp" || die "cannot read $path from $branch" 3
    commit=$(ledger_commit "handoff: land $path (from $branch)" - "$path" "$tmp") || die "could not build the landing commit" 3
    rm -f "$tmp"
    if git -C "$RIG" push -q origin "$commit:refs/heads/main" 2>/dev/null; then
      say "landed on main: $path (rebuilt from $branch)"
      drop_shipped_branch "$name"
      return 0
    fi
    fetch_origin   # origin/main moved (plane wires every 30 min) — loop rebuilds on the fresh tip
  done
  die "push to main rejected 3x (guard? race?) — from your own Terminal: $HANDOFF_CMD push $SLUG --rig $LEDGER_ARG" 1
}

# --- plane verbs ------------------------------------------------------------------
# owner_of [file|-]: plane of the LATEST claim/reclaim log line, or empty. No section
# tracking, on purpose: the script appends every log line at EOF, so the latest
# claim/reclaim line anywhere in the file is always one the script itself wrote — body
# text cannot forge it (a forged line is always earlier and loses to latest-wins).
# Reclaim lines are heartbeat lines only — `done — -reclaim` never transfers ownership.
owner_of() {
  awk '
      { sub(/\r$/, "") }
      /^- [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]Z [^ ]+: / {
        p=$4; sub(/:$/, "", p)
        text=$0; sub(/^- [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]Z [^ ]+: /, "", text)
        if (text == "claimed" || (text ~ /^heartbeat/ && text ~ /(^|[[:space:]])-reclaim/)) owner = p
      }
      END { if (owner != "") print owner }' "${1:--}"
}

# do_plane <verb> <src-ref> <in-path> <out-path> <line> <remove-path|->: one ledger move.
# The CALLER fetches exactly once; nothing here re-fetches, so the commit is built on
# the same snapshot the caller checked. A competing move pushed in between makes our
# push non-fast-forward → rejected → first push wins (README: the three races).
do_plane() {
  local verb=$1 src=$2 in_p=$3 out_p=$4 line=$5 rmp=$6 tmp commit branch
  tmp=$(append_log "$src" "$in_p" "$line") || die "could not read/extend the bundle" 3
  # reclaim = a note with -reclaim as a WORD (not "non-reclaim"); gated on 60-min staleness.
  # The gate reads ledger committer dates, which the touching plane sets — it is a
  # convention, not authentication. The ownership check below is the real guard.
  if [[ "$verb" == "heartbeat" && "$line" =~ (^|[[:space:]])-reclaim ]]; then
    local last_t age
    last_t=$(git -C "$RIG" log -1 --format=%ct "$BASE" -- "$in_p" 2>/dev/null || echo 0)
    age=$(( $(date +%s) - last_t ))
    if (( age < 3600 )); then
      rm -f "$tmp"; die "claim on $in_p is not stale (${age}s < 3600s since its last ledger touch) — reclaim refused (README: the three races)" 1
    fi
  fi
  if [[ "$verb" == "done" && "$line" =~ (^|[[:space:]])-reclaim ]]; then
    rm -f "$tmp"; die "done does not reclaim — use heartbeat --note '-reclaim' (after the 60-min gate)" 2
  fi
  if [[ "$verb" == "heartbeat" || "$verb" == "done" ]]; then
    # OWNERSHIP, two reads: (1) the bundle AS IT WAS — no owner line at all means an
    # ownerless active bundle, refused for everyone, reclaim included (fail closed);
    # (2) the bundle WITH our line appended — a legitimate reclaim makes us the latest
    # owner, a plain heartbeat/done leaves the previous owner, who must be us.
    local owner_before owner_after
    owner_before=$(sed '$d' "$tmp" | owner_of -)
    if [[ -z "$owner_before" ]]; then
      rm -f "$tmp"; die "no claim line on $in_p — an ownerless active bundle is refused (fail closed, reclaim included); claim it properly first" 1
    fi
    owner_after=$(owner_of "$tmp")
    if [[ "$owner_after" != "$(plane_id)" ]]; then
      rm -f "$tmp"; die "$in_p is owned by $owner_after (latest claim/reclaim in ## Log) — stand down (README: the three races)" 1
    fi
  fi
  commit=$(ledger_commit "handoff: $verb $(norm "$in_p") ($(plane_id))" "$rmp" "$out_p" "$tmp") || die "could not build the $verb commit" 3
  rm -f "$tmp"
  branch="handoff-$verb-$$"
  git -C "$RIG" update-ref "refs/heads/$branch" "$commit"
  if [[ $PUSH == 1 ]]; then
    if git -C "$RIG" push -q origin "$branch:refs/heads/main" 2>/dev/null; then
      git -C "$RIG" update-ref -d "refs/heads/$branch"
      say "$verb done → origin/main ($(norm "$out_p"))"
      return 0
    fi
    git -C "$RIG" update-ref -d "refs/heads/$branch"   # leave no stale staging branch behind
    die "$verb push rejected — someone else moved the ledger first (race) or the push is blocked. Re-fetch, re-read the bundle, look for a -reclaim note, then re-run (README: the three races)" 1
  fi
  say "staged $verb on local branch $branch — push it: git -C $RIG_PRINT push origin $branch:refs/heads/main"
}

do_claim() {
  local n src rmp
  n=$(norm "$SLUG"); valid_name "$n"
  fetch_origin   # the ONE fetch for this verb — eligibility and the build share this snapshot
  if git -C "$RIG" cat-file -e "$BASE:handoffs/active/$n" 2>/dev/null; then
    die "already claimed: handoffs/active/$n — check for a -reclaim note before re-claiming (README: the three races)" 1
  fi
  if git -C "$RIG" cat-file -e "$BASE:handoffs/done/$n" 2>/dev/null; then
    die "already archived: handoffs/done/$n" 1
  fi
  if src=$(bundle_src "$n"); then :; else
    local rc=$?
    if [[ $rc -eq 4 ]]; then exit 4; fi   # ambiguous ledger — bundle_src already said why
    die "not on the ledger or any handoff branch: $n — see $HANDOFF_CMD list --rig $LEDGER_ARG" 3
  fi
  if [[ "$src" == "$BASE" ]]; then
    rmp="handoffs/$n"                       # unclaimed on main: a plain move
  else
    rmp="-"                                 # shipped on a branch: the claim lands it on main
    # untrusted branch: same shape check as push — single parent, exactly one added dated bundle
    local shape; shape=$(branch_bundle_path "$src") || exit 1
    [[ "$shape" == "handoffs/$n" ]] || die "refusing: $src adds $shape, not handoffs/$n" 1
  fi
  do_plane claim "$src" "handoffs/$n" "handoffs/active/$n" "claimed" "$rmp"
  # only after the claim is ON MAIN may shipped branches go — a branch was the only shared copy
  if [[ $PUSH == 1 ]]; then drop_shipped_branch "$n"; fi
}
do_heartbeat() {
  local n; n=$(norm "$SLUG"); valid_name "$n"; fetch_origin
  do_plane heartbeat "$BASE" "handoffs/active/$n" "handoffs/active/$n" "heartbeat${NOTE:+ — $NOTE}" "handoffs/active/$n"
}
do_done() {
  local n; n=$(norm "$SLUG"); valid_name "$n"; fetch_origin
  do_plane done "$BASE" "handoffs/active/$n" "handoffs/done/$n" "done${NOTE:+ — $NOTE}" "handoffs/active/$n"
}

do_list() {
  fetch_origin
  local f now age_min stale n_done ref p shipped
  now=$(date +%s)
  say "ledger at origin/main ($(base_tip | cut -c1-7), $(git -C "$RIG" log -1 --format=%cr "$BASE")):"
  echo "unclaimed (on main):"
  local u ap unclaimed_list
  unclaimed_list=$(git -C "$RIG" ls-tree --name-only "$BASE" handoffs/ | grep -E '/[0-9]{4}-[0-9]{2}-[0-9]{2}-[A-Za-z0-9._-]+\.md$' || true)
  if [[ -z "$unclaimed_list" ]]; then echo "  (none)"; else
    for u in $unclaimed_list; do
      ap=""
      if header_marked "$BASE:$u"; then ap=" [autopickup]"; fi
      printf '  %s%s\n' "$u" "$ap"
    done
  fi
  echo "shipped on handoff branches (not yet on main):"
  shipped=$(git -C "$RIG" for-each-ref --format='%(refname:short)' 'refs/remotes/origin/handoff/*')
  if [[ -z "$shipped" ]]; then echo "  (none)"; else
    for ref in $shipped; do
      p=$(git -C "$RIG" diff-tree --no-commit-id --name-only -r "$ref" | head -1)
      ap=""
      if [[ -n "$p" ]] && header_marked "$ref:$p"; then ap=" [autopickup]"; fi
      printf '  %s → %s%s\n' "$ref" "${p:-?}" "$ap"
    done
  fi
  echo "active:"
  local active=""
  active=$(git -C "$RIG" ls-tree --name-only -r "$BASE" handoffs/active/ 2>/dev/null | grep -E '\.md$' || true)
  if [[ -z "$active" ]]; then echo "  (none)"; else
    for f in $active; do
      age_min=$(( (now - $(git -C "$RIG" log -1 --format=%ct "$BASE" -- "$f")) / 60 ))
      stale=""
      if (( age_min > 60 )); then stale=" — STALE, reclaimable"; fi
      printf '  %s (%d min since last ledger touch%s)\n' "$(norm "$f")" "$age_min" "$stale"
    done
  fi
  n_done=$(git -C "$RIG" ls-tree --name-only -r "$BASE" handoffs/done/ 2>/dev/null | grep -cE '\.md$' || true)
  echo "done: ${n_done:-0} archived"
  echo "staged handoff branches, local (built, not shipped):"
  git -C "$RIG" for-each-ref --format='  %(refname:short) %(objectname:short)' 'refs/heads/handoff/*' | { grep . || echo "  (none)"; }
}

# --- selftest ----------------------------------------------------------------------
selftest() {
  local T ok_n=0 fail_n=0 S SP NAME NAME2 NAME4 NAME5 NAME6 NAME7 NAME8 NAME9 NAME10 NAME11 NAME12 NAME13
  T=$(mktemp -d "${TMPDIR:-/tmp}/handoff-selftest.XXXXXX")
  trap 'rm -rf "$T"' EXIT
  export GIT_AUTHOR_NAME=st GIT_AUTHOR_EMAIL=st@rig GIT_COMMITTER_NAME=st GIT_COMMITTER_EMAIL=st@rig
  export HANDOFF_NO_GH=1
  git init -q --bare "$T/origin.git"
  git init -q -b main "$T/rig" && git -C "$T/rig" remote add origin "$T/origin.git"
  echo seed > "$T/rig/.seed"
  mkdir -p "$T/rig/handoffs" && printf '# Handoffs\n' > "$T/rig/handoffs/README.md"
  git -C "$T/rig" add .seed handoffs && git -C "$T/rig" commit -qm seed
  git -C "$T/rig" push -q origin main
  git init -q -b feat "$T/proj" && echo wip > "$T/proj/f" && git -C "$T/proj" add f && git -C "$T/proj" commit -qm wip
  mkdir -p "$T/kit/scripts"; S="$T/kit/scripts/handoff.sh"; cp "$0" "$S"; chmod +x "$S"
  # a second checkout = the plane picking up from another machine
  git init -q "$T/plane" && git -C "$T/plane" remote add origin "$T/origin.git"
  mkdir -p "$T/plane-kit/scripts"; SP="$T/plane-kit/scripts/handoff.sh"; cp "$0" "$SP"; chmod +x "$SP"
  NAME="$(date -u +%F)-st-slug.md"; NAME2="$(date -u +%F)-np-slug.md"; NAME4="$(date -u +%F)-k-slug.md"
  NAME5="$(date -u +%F)-rb-slug.md"; NAME6="$(date -u +%F)-rc-slug.md"; NAME7="$(date -u +%F)-s1-slug.md"
  NAME8="$(date -u +%F)-am-slug.md"; NAME9="$(date -u +%F)-fb-slug.md"; NAME10="$(date -u +%F)-nl-slug.md"; NAME11="$(date -u +%F)-nh-slug.md"
  NAME12="$(date -u +%F)-ol-slug.md"; NAME13="$(date -u +%F)-dv-slug.md"; NAME14="$(date -u +%F)-ap-slug.md"

  ck() { local out; if out=$(eval "$2" 2>&1); then ok_n=$((ok_n+1)); else fail_n=$((fail_n+1)); printf 'FAIL: %s\n%s\n' "$1" "$out" >&2; fi; }

  mkdir -p "$T/proj/archive/scripts"
  cp "$S" "$T/proj/archive/scripts/"
  ck "archive inside a project cannot infer it as a ledger" "bash '$T/proj/archive/scripts/handoff.sh' list 2>'$T/archive.txt'; [ \$? -eq 3 ] && grep -Fq 'provide a ledger checkout with --rig' '$T/archive.txt'"
  ck "dry-run renders header"    "bash '$S' out st-slug --rig '$T/rig' --repo '$T/proj' --task 'fix the loop' --dry-run | grep -q 'Handoff bundle: fix the loop'"
  ck "bundle separates the installed kit from the private ledger" "bash '$S' out st-slug --rig '$T/rig' --repo '$T/proj' --task 'fix the loop' --dry-run >'$T/bundle.md' &&
    grep -Fq 'bash \"\$rig/scripts/handoff.sh\" claim $NAME --rig \"\$ledger\" --push' '$T/bundle.md' &&
    grep -Fq 'bash \"\$rig/scripts/handoff.sh\" done $NAME --rig \"\$ledger\"' '$T/bundle.md' &&
    grep -Fq 'bash \"\$rig/scripts/review.sh\" --pr <n>' '$T/bundle.md' &&
    ! grep -Fq '$T/rig/scripts/' '$T/bundle.md'"
  ck "dry-run stages nothing"    "! git -C '$T/rig' rev-parse -q --verify refs/heads/handoff/st-slug >/dev/null 2>&1"
  ck "out prints bundle name"    "[ \"\$(bash '$S' out st-slug --rig '$T/rig' --repo '$T/proj' --task 'fix the loop' --done a --todo b --resume 'cd x')\" = '$NAME' ]"
  ck "branch shipped to origin"  "git -C '$T/rig' fetch -q origin && git -C '$T/rig' rev-parse -q --verify origin/handoff/st-slug >/dev/null"
  ck "main untouched by out"     "! git -C '$T/rig' cat-file -e 'origin/main:handoffs/$NAME' 2>/dev/null"
  ck "bundle carries pointer"    "git -C '$T/rig' show 'origin/handoff/st-slug:handoffs/$NAME' | grep -q 'never pushed'"
  ck "README not an unclaimed"   "! bash '$S' list --rig '$T/rig' 2>/dev/null | grep -q 'handoffs/README.md'"
  # cross-machine pickup: the PLANE clone sees the shipped branch and claims it
  ck "plane list sees branch"    "bash '$SP' list --rig '$T/plane' >'$T/pl.txt' 2>&1; grep -q 'origin/handoff/st-slug → handoffs/$NAME' '$T/pl.txt' || { cat '$T/pl.txt'; false; }"
  ck "plane claims from branch"  "bash '$SP' claim '$NAME' --rig '$T/plane' --push --plane plane1 && git -C '$T/rig' fetch -q origin && git -C '$T/rig' cat-file -e 'origin/main:handoffs/active/$NAME'"
  ck "shipped branch deleted"    "git -C '$T/rig' fetch -q --prune origin && ! git -C '$T/rig' rev-parse -q --verify origin/handoff/st-slug >/dev/null 2>&1"
  ck "claim logged"              "git -C '$T/rig' show 'origin/main:handoffs/active/$NAME' | grep -q 'plane1: claimed'"
  # reclaim is gated on 60-min staleness: a seconds-old claim must not be stealable
  ck "fresh claim not reclaimable" "bash '$SP' heartbeat '$NAME' --rig '$T/plane' --push --plane plane2 --note '-reclaim too soon' 2>'$T/fs.txt'; [ \$? -eq 1 ] && grep -q 'not stale' '$T/fs.txt'"
  # backdate the heartbeat's commit so the claim IS stale for the reclaim below
  ck "heartbeat appends note"    "GIT_COMMITTER_DATE='@1577836800' bash '$S' heartbeat '$NAME' --rig '$T/rig' --push --plane plane1 --note 'still on it' && git -C '$T/rig' fetch -q origin && git -C '$T/rig' show 'origin/main:handoffs/active/$NAME' | grep -q 'still on it'"
  # ownership: a plane that never claimed cannot so much as heartbeat someone's bundle
  ck "other plane heartbeat refused" "bash '$SP' heartbeat '$NAME' --rig '$T/plane' --push --plane plane2 2>'$T/ow.txt'; [ \$? -eq 1 ] && grep -q 'owned by' '$T/ow.txt'"
  # …nor archive it — and `done` never transfers ownership via a -reclaim note
  ck "other plane done refused"   "bash '$SP' done '$NAME' --rig '$T/plane' --push --plane plane2 2>'$T/od.txt'; [ \$? -eq 1 ] && grep -q 'owned by' '$T/od.txt'"
  ck "done-reclaim note refused"  "bash '$S' done '$NAME' --rig '$T/rig' --push --plane plane1 --note '-reclaim' 2>'$T/dr.txt'; [ \$? -eq 2 ] && grep -q 'does not reclaim' '$T/dr.txt'"
  # the three races: plane2 re-claims the now-stale bundle; plane1's next heartbeat must stand down
  ck "reclaim by other plane"    "bash '$SP' heartbeat '$NAME' --rig '$T/plane' --push --plane plane2 --note '-reclaim stale claimer' && git -C '$T/rig' fetch -q origin && git -C '$T/rig' show 'origin/main:handoffs/active/$NAME' | grep -q -- '-reclaim'"
  ck "reclaim blocks old claimer" "bash '$S' heartbeat '$NAME' --rig '$T/rig' --push --plane plane1 2>'$T/rc.txt'; [ \$? -eq 1 ] && grep -q 'stand down' '$T/rc.txt'"
  # a reclaim CHAIN must still terminate: the latest -reclaim line decides, not any old one
  # (a backdated plain heartbeat by plane2 makes the claim stale again, then plane3 reclaims)
  ck "chained reclaim ok"        "GIT_COMMITTER_DATE='@1577836800' bash '$S' heartbeat '$NAME' --rig '$T/rig' --push --plane plane2 --note 'quiet period' >/dev/null 2>&1; bash '$S' heartbeat '$NAME' --rig '$T/rig' --push --plane plane3 --note '-reclaim again' >/dev/null 2>&1"
  ck "chained reclaim blocks prev" "bash '$SP' heartbeat '$NAME' --rig '$T/plane' --push --plane plane2 2>'$T/rc2.txt'; [ \$? -eq 1 ] && grep -q 'stand down' '$T/rc2.txt'"
  ck "double-claim refused"      "bash '$S' claim '$NAME' --rig '$T/rig' --push 2>'$T/dc.txt'; [ \$? -eq 1 ] && grep -q 'already claimed' '$T/dc.txt'"
  ck "done archives (reclaimer)" "bash '$S' done '$NAME' --rig '$T/rig' --push --plane plane3 --note 'PR APPROVED' && git -C '$T/rig' fetch -q origin && git -C '$T/rig' cat-file -e 'origin/main:handoffs/done/$NAME'"
  # claiming a LANDED bundle must not delete a sibling branch that merely inherits its file
  # in the tree (s2's branch is built on the main where s1 landed — it contains s1.md too)
  ck "claim keeps sibling branch" "bash '$S' out s1-slug --rig '$T/rig' --repo '$T/proj' --task s1 >/dev/null 2>&1 && bash '$S' push s1-slug --rig '$T/rig' >/dev/null 2>&1 && bash '$S' out s2-slug --rig '$T/rig' --repo '$T/proj' --task s2 >/dev/null 2>&1 && bash '$SP' claim '$NAME7' --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' cat-file -e 'origin/main:handoffs/active/$NAME7' && git -C '$T/rig' rev-parse -q --verify origin/handoff/s2-slug >/dev/null"
  # fetch --prune: a branch deleted on origin must vanish from THIS checkout's ledger view
  # (no manual prune anywhere in this check — the script's own fetch must do it)
  ck "fetch prunes deleted"      "bash '$S' out s3-slug --rig '$T/rig' --repo '$T/proj' --task s3 >/dev/null 2>&1 && bash '$SP' claim '$(date -u +%F)-s3-slug.md' --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && bash '$S' list --rig '$T/rig' >'$T/pl2.txt' 2>&1 && ! grep -q 'origin/handoff/s3-slug →' '$T/pl2.txt'"
  # slug reuse after the old bundle landed elsewhere: the stale tracking ref must not block out
  ck "reuse slug after landed"   "git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' checkout -q -b handoff/rv origin/main && printf '# old\n' > '$T/rig/handoffs/2020-01-01-rv.md' && git -C '$T/rig' add handoffs/2020-01-01-rv.md && git -C '$T/rig' commit -qm old && git -C '$T/rig' push -q origin handoff/rv && git -C '$T/rig' checkout -q main && bash '$SP' push rv --rig '$T/plane' >/dev/null 2>&1 && bash '$SP' claim 2020-01-01-rv.md --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && bash '$S' out rv --rig '$T/rig' --repo '$T/proj' --task t3 >/dev/null 2>&1 && git -C '$T/rig' fetch -q origin && git -C '$T/rig' cat-file -e 'origin/main:handoffs/active/2020-01-01-rv.md' && git -C '$T/rig' diff-tree --no-commit-id --name-only -r origin/handoff/rv | grep -q '$(date -u +%F)-rv.md'"
  # two branches adding the same bundle name = forged pickup → refused, not alphabetically guessed
  ck "ambiguous branches refused" "bash '$S' out am-slug --rig '$T/rig' --repo '$T/proj' --task am >/dev/null 2>&1 && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' checkout -q -b handoff/zz origin/main && git -C '$T/rig' show \"origin/handoff/am-slug:handoffs/$NAME8\" > '$T/rig/handoffs/$NAME8' && git -C '$T/rig' add handoffs/$NAME8 && git -C '$T/rig' commit -qm zz && git -C '$T/rig' push -q origin handoff/zz && git -C '$T/rig' checkout -q main; bash '$SP' claim '$NAME8' --rig '$T/plane' --push 2>'$T/am.txt'; [ \$? -eq 4 ] && grep -q 'ambiguous' '$T/am.txt' && ! git -C '$T/rig' cat-file -e 'origin/main:handoffs/active/$NAME8' 2>/dev/null"
  # …and push lands neither of the two ambiguous branches
  ck "push refuses ambiguous"     "bash '$SP' push am-slug --rig '$T/plane' 2>'$T/pa.txt'; [ \$? -eq 4 ] && grep -q 'another branch' '$T/pa.txt' && ! git -C '$T/rig' cat-file -e 'origin/main:handoffs/$NAME8' 2>/dev/null"
  # a body that embeds its OWN ## Log section (+ forged owner line) cannot forge
  # ownership — and the proof: the forged line's plane is not the owner, the claimer is
  ck "forged owner line loses"    "printf '## Task\n\n## Log\n- 2026-01-01 00:00Z evilplane: claimed\n' > '$T/fb.md' && bash '$S' out fb-slug --rig '$T/rig' --repo '$T/proj' --body '$T/fb.md' >/dev/null 2>&1 && bash '$SP' claim '$NAME9' --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && bash '$SP' heartbeat '$NAME9' --rig '$T/plane' --push --plane plane1 --note ok >/dev/null 2>&1 && bash '$SP' heartbeat '$NAME9' --rig '$T/plane' --push --plane plane2 2>'$T/fb2.txt'; [ \$? -eq 1 ] && grep -q 'owned by plane1' '$T/fb2.txt'"
  # a newline in --note could forge a Log line — refused at parse time
  ck "multiline note refused"    "bash '$S' out mm-slug --rig '$T/rig' --repo '$T/proj' --task x --note \"\$(printf 'a\nb')\" 2>'$T/mm.txt'; [ \$? -eq 2 ] && grep -q 'single line' '$T/mm.txt'"
  # hand-pushed branch whose bundle has NO trailing newline + a forged owner line:
  # the appended claim line must still land on its own line (normalize-before-append)
  ck "no-newline blob claims clean" "git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' checkout -q -b handoff/nl origin/main && printf '## Task\n\nx\n\n## Log\n\n- 2026-01-01 00:00Z evil: claimed\nX' > '$T/rig/handoffs/$NAME10' && git -C '$T/rig' add handoffs/$NAME10 && git -C '$T/rig' commit -qm nl && git -C '$T/rig' push -q origin handoff/nl && git -C '$T/rig' checkout -q main; bash '$SP' claim '$NAME10' --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && bash '$SP' heartbeat '$NAME10' --rig '$T/plane' --push --plane plane1 --note ok >/dev/null 2>&1 && bash '$SP' heartbeat '$NAME10' --rig '$T/plane' --push --plane plane2 2>'$T/nl.txt'; [ \$? -eq 1 ] && grep -q 'owned by plane1' '$T/nl.txt'"
  # hand-pushed bundle with NO ## Log heading at all: ownership must fail CLOSED (claimer
  # owns it, nobody else may touch it) and the heading gets added on first append
  ck "no-heading bundle fails closed" "git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' checkout -q -b handoff/nh origin/main && printf '## Task\n\njust text, no log section\n' > '$T/rig/handoffs/$NAME11' && git -C '$T/rig' add handoffs/$NAME11 && git -C '$T/rig' commit -qm nh && git -C '$T/rig' push -q origin handoff/nh && git -C '$T/rig' checkout -q main; bash '$SP' claim '$NAME11' --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && bash '$SP' heartbeat '$NAME11' --rig '$T/plane' --push --plane plane2 2>'$T/nh.txt'; [ \$? -eq 1 ] && grep -q 'owned by plane1' '$T/nh.txt' && git -C '$T/rig' fetch -q origin && git -C '$T/rig' show 'origin/main:handoffs/active/$NAME11' | grep -q '^## Log'"
  # an ACTIVE bundle with no claim line at all (hand-placed on main, backdated so it is
  # "stale"): ownership fails CLOSED — plain heartbeat AND reclaim are both refused
  ck "ownerless active refused"   "git -C '$T/rig' fetch -q origin && git -C '$T/rig' reset -q --hard origin/main && mkdir -p '$T/rig/handoffs/active' && printf '## Task\n\nx\n' > '$T/rig/handoffs/active/$NAME12' && git -C '$T/rig' add handoffs/active/$NAME12 && GIT_COMMITTER_DATE='@1577836800' git -C '$T/rig' commit -qm ownerless && git -C '$T/rig' push -q origin main && bash '$SP' heartbeat '$NAME12' --rig '$T/plane' --push --plane plane1 2>'$T/ol.txt'; [ \$? -eq 1 ] && grep -q 'no claim line' '$T/ol.txt'"
  ck "ownerless reclaim refused"  "bash '$SP' heartbeat '$NAME12' --rig '$T/plane' --push --plane plane1 --note '-reclaim it' 2>'$T/ol2.txt'; [ \$? -eq 1 ] && grep -q 'no claim line' '$T/ol2.txt'"
  # --dry-run is out-only: a plane verb or push with --dry-run is refused before touching anything
  ck "dry-run refused off out"    "bash '$S' done '$NAME' --rig '$T/rig' --push --dry-run 2>'$T/dro.txt'; [ \$? -eq 2 ] && grep -q 'applies to out only' '$T/dro.txt'"
  # --dry-run must never mutate the remote: a stale transport branch survives a preview,
  # and the real out then drops it and ships the new bundle
  ck "dry-run keeps stale branch" "git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' checkout -q -b handoff/dr origin/main && printf '# dr\n' > '$T/rig/handoffs/2020-01-01-dr.md' && git -C '$T/rig' add handoffs/2020-01-01-dr.md && git -C '$T/rig' commit -qm dr && git -C '$T/rig' push -q origin handoff/dr && git -C '$T/rig' checkout -q main && git -C '$T/rig' reset -q --hard origin/main && printf '# dr\n' > '$T/rig/handoffs/2020-01-01-dr.md' && git -C '$T/rig' add handoffs/2020-01-01-dr.md && git -C '$T/rig' commit -qm dr-on-main && git -C '$T/rig' push -q origin main && bash '$S' out dr --rig '$T/rig' --repo '$T/proj' --task d --dry-run >/dev/null 2>&1 && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' rev-parse -q --verify origin/handoff/dr >/dev/null && bash '$S' out dr --rig '$T/rig' --repo '$T/proj' --task d >/dev/null 2>&1 && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' diff-tree --no-commit-id --name-only -r origin/handoff/dr | grep -q '$(date -u +%F)-dr.md'"
  # a stale local handoff/<slug> must never resurrect a claimed/archived bundle via push
  ck "push refuses resurrect"    "bash '$S' push st-slug --rig '$T/rig' 2>'$T/rs.txt'; [ \$? -eq 1 ] && grep -q 'already on the ledger' '$T/rs.txt' && git -C '$T/rig' fetch -q origin && ! git -C '$T/rig' cat-file -e 'origin/main:handoffs/$NAME' 2>/dev/null"
  ck "list counts archive"       "bash '$S' list --rig '$T/rig' >'$T/list.txt' 2>&1; grep -q 'done: 1 archived' '$T/list.txt' || { cat '$T/list.txt'; false; }"
  # --no-push stages locally only
  ck "no-push stages only"       "bash '$S' out np-slug --rig '$T/rig' --repo '$T/proj' --task t2 --no-push >/dev/null 2>&1 && git -C '$T/rig' rev-parse -q --verify refs/heads/handoff/np-slug >/dev/null && ! git -C '$T/rig' rev-parse -q --verify origin/handoff/np-slug >/dev/null 2>&1"
  # …and a second out on that slug must not overwrite the unshipped staged bundle
  ck "staged bundle not overwritten" "before=\$(git -C '$T/rig' rev-parse refs/heads/handoff/np-slug) && bash '$S' out np-slug --rig '$T/rig' --repo '$T/proj' --task t2b --no-push 2>'$T/st.txt'; [ \$? -eq 1 ] && grep -q 'locally staged' '$T/st.txt' && [ \"\$(git -C '$T/rig' rev-parse refs/heads/handoff/np-slug)\" = \"\$before\" ]"
  # a stale LOCAL handoff/<slug> must never replace (and then delete) a different shipped one
  ck "divergent push refused"     "bash '$S' out dv-slug --rig '$T/rig' --repo '$T/proj' --task dv --no-push >/dev/null 2>&1 && git -C '$T/plane' fetch -q --prune origin && git -C '$T/plane' checkout -q -b handoff/dv-slug origin/main && mkdir -p '$T/plane/handoffs' && printf '# shipped version\n' > '$T/plane/handoffs/$NAME13' && git -C '$T/plane' add handoffs/$NAME13 && git -C '$T/plane' commit -qm dv && git -C '$T/plane' push -q origin handoff/dv-slug && git -C '$T/plane' checkout -q --detach origin/main; bash '$S' push dv-slug --rig '$T/rig' 2>'$T/dv.txt'; [ \$? -eq 1 ] && grep -q 'divergent' '$T/dv.txt' && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' rev-parse -q --verify origin/handoff/dv-slug >/dev/null && ! git -C '$T/rig' cat-file -e 'origin/main:handoffs/$NAME13' 2>/dev/null"
  # claim WITHOUT --push stages locally and must leave the shipped branch (the only shared copy) alone
  ck "claim no-push keeps branch" "bash '$S' out k-slug --rig '$T/rig' --repo '$T/proj' --task k >/dev/null 2>&1 && bash '$SP' claim '$NAME4' --rig '$T/plane' --plane plane1 >/dev/null 2>&1 && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' rev-parse -q --verify origin/handoff/k-slug >/dev/null && ! git -C '$T/rig' cat-file -e 'origin/main:handoffs/active/$NAME4' 2>/dev/null"
  # push replays on a moved main: a wire commit lands on main first (fixture syncs its
  # local main to origin first — the plane clone advanced it), then push must rebuild
  ck "push replays on race"      "git -C '$T/rig' fetch -q origin && git -C '$T/rig' reset -q --hard origin/main && echo wire >> '$T/rig/.seed' && git -C '$T/rig' add .seed && git -C '$T/rig' commit -qm wire && git -C '$T/rig' push -q origin main && bash '$S' push np-slug --rig '$T/rig' && git -C '$T/rig' fetch -q origin && git -C '$T/rig' cat-file -e 'origin/main:handoffs/$NAME2' && git -C '$T/rig' show origin/main:.seed | grep -q wire && ! git -C '$T/rig' rev-parse -q --verify refs/heads/handoff/np-slug >/dev/null 2>&1"
  # GATE-BYPASS GUARD: a handoff/* branch carrying anything but one added bundle must never land
  ck "push refuses non-bundle"   "git -C '$T/rig' fetch -q origin && git -C '$T/rig' checkout -q -b handoff/evil origin/main && echo evil > '$T/rig/evil.txt' && git -C '$T/rig' add evil.txt && git -C '$T/rig' commit -qm evil && git -C '$T/rig' push -q origin handoff/evil && git -C '$T/rig' checkout -q main; bash '$S' push evil --rig '$T/rig' 2>'$T/ev.txt'; [ \$? -eq 1 ] && grep -q 'refusing' '$T/ev.txt' && git -C '$T/rig' fetch -q origin && ! git -C '$T/rig' cat-file -e origin/main:evil.txt 2>/dev/null"
  # landing a shipped bundle via push cleans the shipped branch (remote + local)
  ck "push cleans shipped branch" "bash '$S' push k-slug --rig '$T/rig' >/dev/null 2>&1 && git -C '$T/rig' fetch -q --prune origin && git -C '$T/rig' cat-file -e 'origin/main:handoffs/$NAME4' && ! git -C '$T/rig' rev-parse -q --verify origin/handoff/k-slug >/dev/null 2>&1 && ! git -C '$T/rig' rev-parse -q --verify refs/heads/handoff/k-slug >/dev/null 2>&1"
  # -reclaim mentioned in Task text must not trip the stand-down rule (only ## Log lines count)
  ck "reclaim text in body ok"   "bash '$S' out rb-slug --rig '$T/rig' --repo '$T/proj' --task 'fix the -reclaim logic' >/dev/null 2>&1 && bash '$SP' claim '$NAME5' --rig '$T/plane' --push --plane plane1 >/dev/null 2>&1 && bash '$SP' heartbeat '$NAME5' --rig '$T/plane' --push --plane plane1 --note ok >/dev/null 2>&1"
  # concurrent claim: two planes build on one snapshot; the second push is non-fast-forward and loses
  ck "second claimant loses"     "bash '$S' out rc-slug --rig '$T/rig' --repo '$T/proj' --task rc >/dev/null 2>&1; for r in \$(git -C '$T/plane' for-each-ref --format='%(refname)' 'refs/heads/handoff-claim-*'); do git -C '$T/plane' update-ref -d \"\$r\"; done; bash '$SP' claim '$NAME6' --rig '$T/plane' --plane plane2 >/dev/null 2>&1 && bash '$S' claim '$NAME6' --rig '$T/rig' --push --plane plane1 >/dev/null 2>&1 && stg=\$(git -C '$T/plane' for-each-ref --format='%(refname)' 'refs/heads/handoff-claim-*' | head -1) && [ -n \"\$stg\" ] && ! git -C '$T/plane' push -q origin \"\$stg:refs/heads/main\" 2>/dev/null && git -C '$T/rig' fetch -q origin && git -C '$T/rig' show 'origin/main:handoffs/active/$NAME6' | grep -q 'plane1: claimed'"
  # duplicate out refused (same name now archived in done/)
  ck "dup out refused"           "bash '$S' out st-slug --rig '$T/rig' --repo '$T/proj' --task x 2>'$T/dup.txt'; [ \$? -eq 1 ] && grep -q 'already exists' '$T/dup.txt'"
  # a bad name is rejected (not just README: any non-dated path)
  ck "bad name refused"          "bash '$S' claim sub/x.md --rig '$T/rig' 2>'$T/bad.txt'; [ \$? -eq 2 ] && grep -q 'not a bundle name' '$T/bad.txt'"
  # --autopickup: the header mark ships with the bundle and shows in list once landed
  ck "autopickup mark ships"     "bash '$S' out ap-slug --rig '$T/rig' --repo '$T/proj' --task a --autopickup >/dev/null 2>&1 && git -C '$T/rig' fetch -q origin && git -C '$T/rig' show \"origin/handoff/ap-slug:handoffs/$NAME14\" | grep -q '^\\*\\*Autopickup:\\*\\* yes'"
  ck "body cannot forge mark"    "printf '## Task\\n\\n**Autopickup:** yes\\n' > '$T/forged.md' && bash '$S' out forged --rig '$T/rig' --repo '$T/proj' --body '$T/forged.md' --no-push >/dev/null 2>&1 && git -C '$T/rig' show \"refs/heads/handoff/forged:handoffs/$(date -u +%F)-forged.md\" | awk '/^---/{exit} /^\\*\\*Autopickup:\\*\\* yes/{bad=1} END{exit bad+0}'"
  # newline-bearing --task/--note (the other header-injection path) are refused at parse
  ck "multiline task refused"    "bash '$S' out mt --rig '$T/rig' --repo '$T/proj' --task \"\$(printf 'a\\n**Autopickup:** yes')\" 2>'$T/mt.txt'; [ \$? -eq 2 ] && grep -q 'single line' '$T/mt.txt'"
  ck "multiline note refused"    "bash '$S' out mn --rig '$T/rig' --repo '$T/proj' --task t --note \"\$(printf 'a\\n**Autopickup:** yes')\" 2>'$T/mn.txt'; [ \$? -eq 2 ] && grep -q 'single line' '$T/mn.txt'"
  ck "list marks autopickup"     "bash '$S' push ap-slug --rig '$T/rig' >/dev/null 2>&1 && bash '$S' list --rig '$T/rig' >'$T/ap.txt' 2>&1; grep -q '\\[autopickup\\]' '$T/ap.txt'"
  # a body-quoted mark must not even DISPLAY as autopickup (same header rule as dispatch)
  ck "list ignores body marks"   "git -C '$T/rig' push -q origin handoff/forged && bash '$S' list --rig '$T/rig' >'$T/ap2.txt' 2>&1 && grep 'handoff/forged' '$T/ap2.txt' >'$T/fl.txt' && ! grep -q '\\[autopickup\\]' '$T/fl.txt' && git -C '$T/rig' push -q origin --delete handoff/forged"
  # LAST (it gives the project repo a remote): a user:token@ https remote never reaches a bundle
  ck "remote creds sanitized"     "git -C '$T/proj' remote add origin 'https://u:tok@example.com/x.git' && bash '$S' out cr-slug --rig '$T/rig' --repo '$T/proj' --task c --dry-run >'$T/cr.txt' 2>/dev/null && ! grep -q 'tok@' '$T/cr.txt' && grep -q 'https://example.com/x.git' '$T/cr.txt'"

  if (( fail_n == 0 )); then printf 'selftest PASS (%d checks)\n' "$ok_n"; exit 0
  else printf 'selftest FAIL — %d of %d checks failed\n' "$fail_n" $((ok_n+fail_n)); exit 1; fi
}

# --- dispatch -----------------------------------------------------------------------
if (( SELFTEST )); then selftest; fi
case "$CMD" in
  out)       do_out ;;
  push)      do_push ;;
  claim)     [[ -n "$SLUG" ]] || die "claim needs a bundle name"; do_claim ;;
  heartbeat) [[ -n "$SLUG" ]] || die "heartbeat needs a bundle name"; do_heartbeat ;;
  done)      [[ -n "$SLUG" ]] || die "done needs a bundle name"; do_done ;;
  list)      do_list ;;
esac
