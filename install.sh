#!/usr/bin/env bash
# install.sh — one-command install of turbo-rig from a GitHub release.
#
#   RIG_VERSION=v0.7.0 bash install.sh           install the pinned release
#   RIG_VERSION=v0.7.0 bash install.sh --check   check release and prerequisites
#   bash install.sh --selftest                   run offline fixture checks
#
# Defaults: RIG_VERSION=latest, RIG_HOME=~/turbo-rig.
# Set GITHUB_TOKEN only when an authenticated API request is needed.
# Set RIG_INSTALL_FORCE=1 to replace an existing Turbo Rig install.
# Git, Bash, Python 3, Node.js (with npm), curl, tar and a SHA-256 tool are required.
set -uo pipefail

REPO="adventurewave-labs/turbo-rig"
RIG_HOME="${RIG_HOME:-$HOME/turbo-rig}"
# normalize: strip trailing slashes — with one, "staging beside the target"
# can resolve inside the target and a later force-delete removes the old
# install and the staged replacement together (dirname implementations
# differ across platforms; make it explicit here, not theirs)
while [[ "$RIG_HOME" == */ && "$RIG_HOME" != "/" ]]; do RIG_HOME="${RIG_HOME%/}"; done
RIG_VERSION="${RIG_VERSION:-latest}"
say() { printf '\033[1;34m[turbo-rig]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[turbo-rig]\033[0m %s\n' "$*" >&2; exit 1; }

MODE="install"
case "${1:-}" in
  ""|install|--install) MODE="install" ;;
  --check)              MODE="check" ;;
  --selftest)           MODE="selftest" ;;
  -h|--help)            sed -n '2,11p' "$0"; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac


[[ $EUID -ne 0 ]] || die "refusing to run as root — install as your user"
command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar  >/dev/null 2>&1 || die "tar is required"
if command -v shasum >/dev/null 2>&1; then CK="shasum -a 256"
elif command -v sha256sum >/dev/null 2>&1; then CK="sha256sum"
else die "need shasum or sha256sum"; fi

# Explicit authentication travels in a 0600 curl config.
TOKEN="${GITHUB_TOKEN:-}"
CF="$(mktemp)" || die "mktemp failed"
chmod 600 "$CF"
# RIG_TMP is THIS invocation's own scratch dir, initialized EMPTY and filled
# only by our own mktemp — cleanup must never rm -rf an inherited TMP/TMPDIR
# (an early exit with an inherited TMP used to do exactly that).
RIG_TMP=""
trap 'rm -f "$CF"; [[ -z "$RIG_TMP" ]] || rm -rf "$RIG_TMP"' EXIT
if [[ -n "$TOKEN" ]]; then
  # heredoc, not printf: the token must never ride a child process's argv
  cat >"$CF" <<EOF
header = "Authorization: Bearer $TOKEN"
EOF
else : > "$CF"; fi

api() {
  [[ "${RIG_SELFTEST_CHILD:-}" != "1" ]] || die "selftest child: network refused"
  curl -fsSL -K "$CF" "https://api.github.com$1"
}

if [[ "$MODE" == "selftest" ]]; then
  # No network ever: child invocations carry RIG_SELFTEST_CHILD=1, which api()
  # refuses — so fixtures assert guard logic deterministically, before and
  # after go-public. A 2-level target must PASS the guard and die at the
  # network refusal instead of at the path checks.
  T="$(mktemp -d)"; rc=0; SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  mkdir -p "$T/rig/home" ; touch "$T/rig/home/occupied"
  export RIG_SELFTEST_CHILD=1
  out="$(env RIG_HOME="$T/rig/home" bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *"set RIG_INSTALL_FORCE=1"* ]] || { echo "FAIL: non-empty no-force not refused"; rc=1; }
  out="$(env RIG_HOME="$T/rig/home/occupied" bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *"not a directory"* ]] || { echo "FAIL: existing file target not refused"; rc=1; }
  out="$(env RIG_HOME="$T/rig/home" HOME="$(cd -P "$T/rig/home" && pwd -P)" RIG_INSTALL_FORCE=1 bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *pathological* ]] || { echo "FAIL: RIG_HOME==HOME-with-force not refused"; rc=1; }
  # the UGLY spelling: trailing-slash HOME must still be refused (guard canonicalizes both sides)
  out="$(env RIG_HOME="$T/rig/home" HOME="$(cd -P "$T/rig/home" && pwd -P)/" RIG_INSTALL_FORCE=1 bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *pathological* ]] || { echo "FAIL: trailing-slash HOME not canonicalized — would delete home"; rc=1; }
  # an ancestor of HOME (its parent) is refused even though it is 2+ levels deep
  out="$(env RIG_HOME="$T/rig" HOME="$T/rig/home" RIG_INSTALL_FORCE=1 bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *ancestor* ]] || { echo "FAIL: ancestor-of-HOME not refused"; rc=1; }
  out="$(env RIG_HOME="$T/rig" HOME="$T/h" RIG_INSTALL_FORCE=1 bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *"existing Turbo Rig install"* ]] || { echo "FAIL: forced replacement of unrelated directory was accepted"; rc=1; }
  mkdir -p "$T/rig/scripts" "$T/rig2/scripts"
  touch "$T/rig/scripts/bootstrap.sh" "$T/rig2/scripts/bootstrap.sh"
  out="$(env RIG_HOME="$T/rig" HOME="$T/h" RIG_INSTALL_FORCE=1 bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *"network refused"* ]] || { echo "FAIL: 2-level force target did not pass the guard (got: $out)"; rc=1; }
  # trailing-slash spelling of the same force target must normalize cleanly
  # and reach the same network refusal — never stage inside the target
  out="$(env RIG_HOME="$T/rig2/" HOME="$T/h" RIG_INSTALL_FORCE=1 bash "$SELF" 2>&1)"; [[ $? -eq 1 && "$out" == *"network refused"* ]] || { echo "FAIL: trailing-slash force target did not pass the guard cleanly (got: $out)"; rc=1; }
  unset RIG_SELFTEST_CHILD
  [[ $rc -eq 0 ]] && echo "install.sh selftest: PASS"
  exit $rc
fi

for tool in git python3 node npm; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required before installing Turbo Rig"
done

# guards apply to INSTALLS only — --check must work on a machine that
# already has a rig (and selftest children drive them explicitly)
if [[ "$MODE" == "install" ]]; then

# refuse to clobber — the DECISION happens now, the DELETION happens only
# after the new release is downloaded, verified, and extracted (never destroy
# the only copy on a failed download)
FORCE_DELETE=0
# an existing NON-DIRECTORY target (a file — think /etc/passwd) is never a
# valid install destination; refuse it now, before any network work
[[ ! -e "$RIG_HOME" || -d "$RIG_HOME" ]] || die "$RIG_HOME exists and is not a directory — pick a dedicated directory"
if [[ -d "$RIG_HOME" ]] && [[ -n "$(ls -A "$RIG_HOME" 2>/dev/null)" ]]; then
  if [[ "${RIG_INSTALL_FORCE:-}" != "1" ]]; then
    die "$RIG_HOME exists and is not empty — set RIG_INSTALL_FORCE=1 to replace it, or RIG_HOME=<dir> to install elsewhere"
  fi
  # canonicalized guard — BOTH sides resolve first: a symlinked or
  # trailing-slash HOME must still string-equal its own target
  RIG_PHYS="$(cd -P "$RIG_HOME" 2>/dev/null && pwd -P)" || RIG_PHYS=""
  HOME_PHYS="$(cd -P "$HOME" 2>/dev/null && pwd -P)" || HOME_PHYS="$HOME"
  case "$RIG_PHYS" in
    ""|"/"|"$HOME_PHYS") die "refusing to replace a pathological RIG_HOME (resolved: ${RIG_PHYS:-unresolvable}) — pick an explicit child directory" ;;
  esac
  # an ANCESTOR of HOME contains HOME — force-replacing it destroys home
  [[ "$HOME_PHYS" != "$RIG_PHYS"/* ]] || die "refusing to replace an ancestor of HOME: $RIG_PHYS"
  # depth check (glob-free): a replaceable target sits ≥2 levels under /
  [[ "${RIG_PHYS#/}" == */* ]] || die "refusing top-level path: $RIG_PHYS — pick a dedicated child directory"
  [[ -f "$RIG_PHYS/scripts/bootstrap.sh" ]] || die "refusing to replace $RIG_HOME without an existing Turbo Rig install"
  FORCE_DELETE=1
  say "RIG_INSTALL_FORCE=1 — $RIG_PHYS will be replaced AFTER the new release verifies"
fi

fi  # install-mode guards

# Use the asset API for both authenticated and anonymous downloads.
TMP="$(mktemp -d)" || die "mktemp failed"
RIG_TMP="$TMP"
REL="$TMP/rel.json"
if [[ "$RIG_VERSION" == "latest" ]]; then
  api "/repos/$REPO/releases/latest" > "$REL" || die "could not reach GitHub API (check network access and release availability)"
else
  api "/repos/$REPO/releases/tags/$RIG_VERSION" > "$REL" || die "no release $RIG_VERSION (check the tag and release availability)"
fi
read -r TAG ASSET_ID SHA_ID <<<"$(python3 - "$REL" "$REPO" <<'PY'
import json, sys
rel = json.load(open(sys.argv[1])); repo = sys.argv[2]
def aid(name):
    for a in rel.get("assets", []):
        if a.get("name") == name:
            return a["id"]
    return ""
tar = "turbo-rig-%s.tar.gz" % rel["tag_name"]
print(rel["tag_name"], aid(tar), aid(tar + ".sha256"))
PY
)"
[[ -n "${TAG:-}" && -n "${ASSET_ID:-}" && -n "${SHA_ID:-}" ]] \
  || die "release assets not found for $TAG (expected tarball + .sha256 on the release)"
ASSET="turbo-rig-$TAG.tar.gz"

if [[ "$MODE" == "check" ]]; then
  say "environment OK (curl, tar, $CK, python3, token: $([[ -s $CF ]] && echo yes || echo NO — public-only until set))"
  say "release resolved: $TAG — both assets present (tarball + .sha256)"
  say "--check passed — a real install would proceed"
  exit 0
fi

# download via the asset API (octet-stream → signed redirect), verify, atomic
say "downloading $TAG …"
fetch_asset() { curl -fsSL -K "$CF" -H "Accept: application/octet-stream" -L -o "$2" "https://api.github.com/repos/$REPO/releases/assets/$1"; }
fetch_asset "$ASSET_ID" "$TMP/$ASSET" || die "tarball download failed"
fetch_asset "$SHA_ID" "$TMP/$ASSET.sha256" || die "checksum download failed"
want="$(awk '{print $1}' "$TMP/$ASSET.sha256")"
got="$($CK "$TMP/$ASSET" | awk '{print $1}')"
[[ "$got" == "$want" ]] || die "SHA256 mismatch — want $want, got $got. Refusing to install."

# stage the extract BESIDE the target (same filesystem) so the final move is
# a rename — atomic — not a cross-filesystem copy that can leave a partial rig.
# mktemp -d, not a $$-derived name: an unpredictable, exclusively-created,
# 0700 directory — another user on a shared parent cannot pre-create it or
# slip a symlink in its place. The parent is created first, so a custom
# RIG_HOME under a not-yet-existing parent works.
mkdir -p "$(dirname "$RIG_HOME")" || die "cannot create parent dir for $RIG_HOME"
XDIR="$(mktemp -d "$(dirname "$RIG_HOME")/.rig-install-XXXXXX")" || die "could not stage beside $RIG_HOME"
mkdir -p "$XDIR/x" || die "could not stage beside $RIG_HOME"
trap 'rm -f "$CF"; [[ -z "$RIG_TMP" ]] || rm -rf "$RIG_TMP"; [[ -z "$XDIR" ]] || rm -rf "$XDIR"' EXIT
tar -xzf "$TMP/$ASSET" -C "$XDIR/x" || { rm -rf "$XDIR"; die "extract failed"; }
[[ -f "$XDIR/x/turbo-rig/scripts/bootstrap.sh" ]] || { rm -rf "$XDIR"; die "archive layout unexpected — no scripts/bootstrap.sh in tarball"; }
# everything verified — NOW the destructive step, as late as possible,
# failing LOUDLY: a silent rm failure would nest the new install inside the old
if [[ $FORCE_DELETE -eq 1 ]]; then
  rm -rf "$RIG_HOME" || { rm -rf "$XDIR"; die "force-delete of $RIG_HOME failed — old install left in place, new install aborted"; }
fi
rmdir "$RIG_HOME" 2>/dev/null || true
[[ ! -e "$RIG_HOME" ]] || { rm -rf "$XDIR"; die "target $RIG_HOME still exists after cleanup — refusing to nest"; }
mv "$XDIR/x/turbo-rig" "$RIG_HOME" || { rm -rf "$XDIR"; die "could not move into place at $RIG_HOME"; }
rm -rf "$XDIR"

say "installed $TAG → $RIG_HOME (SHA256 verified)"
say "bootstrapping missing Claude and Codex CLIs (run --wire separately when ready)…"
bash "$RIG_HOME/scripts/bootstrap.sh" || die "bootstrap failed — see output above"
say "done. next: $RIG_HOME/scripts/roster.sh set --workhorse … --frontier … --reserve …"
