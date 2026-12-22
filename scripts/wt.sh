#!/usr/bin/env bash
# wt.sh — isolated git worktree per agent/task (Law 4: isolation or permission).
# The documented cure for the multi-agent merge tax: parallel writers in
# separate worktrees, on branches, touching disjoint files.
#
# Usage:
#   wt.sh <name> [base]        create .worktrees/<name> + branch <name>, prints path
#   wt.sh --clean <name>       remove worktree + branch (run from OUTSIDE it —
#                              cd to the repo root first; deleting the directory
#                              the shell stands in kills the session shell)
#   wt.sh --list               list turbo-rig worktrees
set -euo pipefail

MODE=create
if [[ "${1:-}" == "--clean" ]]; then MODE=clean; shift; fi
if [[ "${1:-}" == "--list" ]]; then MODE=list; shift; fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "wt.sh: not inside a git repo" >&2; exit 2; }
# Always hang .worktrees off the MAIN checkout: invoked from inside a linked
# worktree, --show-toplevel returns THAT worktree's root and every path goes
# wrong (nested creates; --clean suffix-matching the caller's own cwd — the
# 2026-10-15 spawn-ENOENT incident). The main worktree is the FIRST entry of
# `git worktree list` (metadata, correct even under --separate-git-dir, where
# the --git-common-dir parent is an object store, not a checkout — gate r3).
MAINROOT=$(git worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | sed -n '1p')
MAINROOT=$(cd -P "${MAINROOT:-}" 2>/dev/null && pwd -P) || MAINROOT=""
if [[ -d "$MAINROOT/objects" && -f "$MAINROOT/HEAD" ]]; then
  # --separate-git-dir layout: git metadata names the git STORE as the main
  # worktree; the real clone is unrecorded. Standing IN that clone
  # (git-dir == common-dir) it is still usable; from a LINKED worktree there
  # is no discoverable main checkout — fail closed rather than nest
  # .worktrees under the linked tree (gate r5).
  GITDIR=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) \
    || GITDIR=$(cd "$(git rev-parse --git-dir 2>/dev/null)" 2>/dev/null && pwd -P) || GITDIR=""
  COMMON=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    || COMMON=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P) || COMMON=""
  if [[ -n "$GITDIR" && -n "$COMMON" && "$GITDIR" == "$COMMON" ]]; then
    MAINROOT="$ROOT"
  else
    echo "wt.sh: separate-git-dir repo — no discoverable main checkout from a linked worktree; run from the main clone" >&2
    exit 2
  fi
fi
if [[ -z "$MAINROOT" ]]; then
  MAINROOT=$(cd -P "$(git rev-parse --git-common-dir 2>/dev/null)/.." && pwd -P) || MAINROOT="$ROOT"
fi
WTROOT="$MAINROOT/.worktrees"

case "$MODE" in
  list) git worktree list; exit 0;;
  clean)
    NAME=${1:?usage: wt.sh --clean <name>}
    # Canonicalize the deletion target FIRST: ./foo, foo/, foo/../foo, or an
    # absolute spelling all name the same worktree and must not bypass the
    # cwd check below (gate r1). Then resolve PHYSICALLY (gate r2): pwd -P is
    # physical, so a target spelled through a symlink (~/turbo-rig → ~/rig)
    # must resolve to the same physical path or the comparison lies. A target
    # that exists but cannot be resolved fails closed; a target that does not
    # exist has nothing to delete on disk — the tolerant branch-only cleanup
    # (worktree already gone, reclaim the branch) keeps working.
    case "$NAME" in
      /*) TARGET_RAW="$NAME" ;;
      *)  TARGET_RAW="$WTROOT/$NAME" ;;
    esac
    # Resolve PHYSICALLY first (gate r3): `cd` without -P collapses symlinks
    # and .. LEXICALLY, which picks the wrong target when a symlinked segment
    # precedes .. . cd -P makes the filesystem decide; only when the path does
    # not exist do we fall back to normpath (tolerant branch-only cleanup),
    # and a directory that exists but cannot be entered fails closed (gate r2).
    TARGET=$(cd -P "$TARGET_RAW" 2>/dev/null && pwd -P) || TARGET=""
    if [[ -z "$TARGET" ]]; then
      TARGET=$(/usr/bin/python3 -c 'import os,sys; print(os.path.normpath(sys.argv[1]))' "$TARGET_RAW" 2>/dev/null) || TARGET="$TARGET_RAW"
      if [[ -e "$TARGET" ]]; then
        # The spelled path does not physically resolve (nonexistent segment
        # before .., symlink rewrite, or an unenterable dir) but a lexical
        # rewrite of it exists: refuse to guess which one was meant — a
        # wrong guess force-removes a different worktree's uncommitted work
        # (gate r6). Fail closed.
        echo "wt.sh: '$NAME' does not physically resolve but $TARGET exists — refusing to guess; rerun with the exact worktree name" >&2
        exit 3
      fi
    fi
    BRANCH=${TARGET#"$WTROOT"/}
    [[ "$BRANCH" == "$TARGET" ]] && BRANCH="$NAME"   # out-of-WTROOT target: no guessing — raw name, best-effort
    # Refuse to delete the worktree the caller's shell stands in: harnesses
    # (ZCode et al.) respawn the shell in its last recorded cwd; removing it
    # poisons every later command with `spawn /bin/zsh ENOENT` until the
    # session restarts. A cd inside this script cannot help — the tracked cwd
    # only moves when the CALLING command's text cds out first.
    case "$(pwd -P)" in
      "$TARGET"|"$TARGET"/*)
        echo "wt.sh: refusing: your shell is standing in $TARGET — deleting it kills the session shell (spawn /bin/zsh ENOENT)." >&2
        echo "wt.sh: instead run:  cd $MAINROOT && wt.sh --clean $BRANCH" >&2
        exit 3;;
    esac
    git worktree remove --force "$TARGET" 2>/dev/null || true
    git branch -D "$BRANCH" 2>/dev/null || true
    echo "removed: $TARGET (branch $BRANCH)";;
  create)
    NAME=${1:?usage: wt.sh <name> [base]}
    BASE=${2:-main}
    git show-ref --verify --quiet "refs/heads/$BASE" || BASE=master
    if [[ -e "$WTROOT/$NAME" ]]; then echo "wt.sh: worktree exists: $WTROOT/$NAME" >&2; exit 1; fi
    git worktree add -b "$NAME" "$WTROOT/$NAME" "$BASE" >/dev/null
    echo "$WTROOT/$NAME"
    cat >&2 <<WTEOF
WT · worktree ready: .worktrees/$NAME on branch $NAME (from $BASE)
WT · build there, then when done:
WT ·   ~/turbo-rig/scripts/review.sh --base $BASE --builder-family ACTUAL_FAMILY     # gate the diff
WT ·   gh pr create                                    # human merges
WT ·   cd "$MAINROOT" && wt.sh --clean $NAME
WT ·   (cd out FIRST — never delete the dir your shell stands in)
WTEOF
    ;;
esac
