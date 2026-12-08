#!/usr/bin/env bash
#-----------------------------------------------------------------------------
# turbo-rig devcontainer feature — install.sh (runs as ROOT at image build).
# Installs a pinned release to a system path, then wires the CONTAINER
# USER's spine (not root's) via bootstrap --wire, per the feature contract
# (_REMOTE_USER / _REMOTE_USER_HOME provided by the spec).
#
# Public release assets work anonymously. Private release verification can
# supply GITHUB_TOKEN at build time.
#-----------------------------------------------------------------------------
set -euo pipefail

RIG_HOME="${RIGHOME:-/usr/local/share/turbo-rig}"
# normalize trailing slashes (same reasoning as the root installer: the
# staging/replace logic must never resolve inside the target)
while [[ "$RIG_HOME" == */ && "$RIG_HOME" != "/" ]]; do RIG_HOME="${RIG_HOME%/}"; done
REPO="adventurewave-labs/turbo-rig"
REMOTE_USER="${_REMOTE_USER:-}"
REMOTE_HOME="${_REMOTE_USER_HOME:-}"

fail() { echo "feature turbo-rig: $*" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || fail "curl required"
command -v tar  >/dev/null 2>&1 || fail "tar required"
command -v python3 >/dev/null 2>&1 || fail "python3 required"
command -v node >/dev/null 2>&1 || fail "node required"
command -v npm >/dev/null 2>&1 || fail "npm required"
if [[ -z "${VERSION:-}" ]]; then
  metadata="$(dirname "${BASH_SOURCE[0]}")/devcontainer-feature.json"
  VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["options"]["version"]["default"])' "$metadata")" \
    || fail "could not read the default version from Feature metadata"
fi
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+-][a-zA-Z0-9.-]+)*$ ]] || fail "version must be a v-prefixed release tag"
if   command -v sha256sum >/dev/null 2>&1; then CK="sha256sum"
elif command -v shasum    >/dev/null 2>&1; then CK="shasum -a 256"
else fail "sha256sum or shasum required"; fi

[[ -n "$REMOTE_USER" && -n "$REMOTE_HOME" ]] || fail "feature spec vars missing (_REMOTE_USER/_REMOTE_USER_HOME)"

# rigHome is an option and this script runs as ROOT. Create its parent first
# (a custom rigHome like /opt/tools/turbo-rig must work even when /opt/tools
# does not exist yet), then resolve a canonical spelling for the CHECKS
# (trailing slashes and relative spellings resolve away); the option variable
# itself is never mutated.
mkdir -p "$(dirname "$RIG_HOME")" || fail "cannot create parent dir for rigHome: $(dirname "$RIG_HOME")"
RIG_RESOLVED="$(cd -P "$(dirname "$RIG_HOME")" 2>/dev/null && pwd -P)/$(basename "$RIG_HOME")"
case "$RIG_RESOLVED" in
  /|/usr|/usr/local|/etc|/var|/opt|/bin|/sbin|/lib|/lib64|/home|/root|/Users|/boot|/dev|/proc)
    fail "refusing system path as rigHome: $RIG_RESOLVED" ;;
esac
[[ "${RIG_RESOLVED#/}" == */* ]] || fail "refusing top-level rigHome: $RIG_RESOLVED"
# an existing NON-DIRECTORY target (a file — think /etc/passwd) is never a
# valid install destination; refuse it here, before any network work and
# before the unconditional replace below
[[ ! -e "$RIG_HOME" || -d "$RIG_HOME" ]] || fail "refusing to replace $RIG_HOME — exists and is not a directory"

# auth header via a 0600 curl config — token never in argv
CF="$(mktemp)"; chmod 600 "$CF"; trap 'rm -f "$CF"' EXIT
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  # heredoc, not printf: the token must never ride a child process's argv
  cat >"$CF" <<EOF
header = "Authorization: Bearer $GITHUB_TOKEN"
EOF
else : > "$CF"; fi

# resolve the release by tag and find the two assets (private-beta token path;
# anonymous works the same once public)
REL="$(mktemp)"; trap 'rm -f "$CF" "$REL"' EXIT
curl -fsSL -K "$CF" "https://api.github.com/repos/$REPO/releases/tags/$VERSION" -o "$REL" \
  || fail "release $VERSION unreachable (private beta: set GITHUB_TOKEN as a build secret)"
read -r TAR_ID SHA_ID <<<"$(python3 - "$REL" <<'PY'
import json, sys
rel = json.load(open(sys.argv[1]))
def aid(name):
    return next((a["id"] for a in rel.get("assets", []) if a.get("name") == name), "")
tar = "turbo-rig-%s.tar.gz" % rel["tag_name"]
print(aid(tar), aid(tar + ".sha256"))
PY
)"
[[ -n "$TAR_ID" && -n "$SHA_ID" ]] || fail "release assets missing on $VERSION"

T="$(mktemp -d)"; trap 'rm -f "$CF" "$REL"; rm -rf "$T"' EXIT
for pair in "$TAR_ID tarball" "$SHA_ID checksum"; do
  set -- $pair
  curl -fsSL -K "$CF" -H "Accept: application/octet-stream" -L \
    "https://api.github.com/repos/$REPO/releases/assets/$1" -o "$T/$( [[ $2 == tarball ]] && echo rig.tgz || echo rig.tgz.sha256 )" \
    || fail "$2 download failed"
done
want="$(awk '{print $1}' "$T/rig.tgz.sha256")"
got="$($CK "$T/rig.tgz" | awk '{print $1}')"
[[ "$got" == "$want" ]] || fail "SHA256 mismatch — refusing to install"

mkdir -p "$T/x"
tar -xzf "$T/rig.tgz" -C "$T/x"
[[ -f "$T/x/turbo-rig/scripts/bootstrap.sh" ]] || fail "unexpected archive layout"
if [[ -d "$RIG_HOME" ]]; then
  [[ -z "$(ls -A "$RIG_HOME" 2>/dev/null)" || -f "$RIG_HOME/scripts/bootstrap.sh" ]] \
    || fail "refusing to replace $RIG_HOME — not empty and not a turbo-rig install (no scripts/bootstrap.sh marker)"
fi
unset GITHUB_TOKEN
# Install into the global npm prefix as root before wiring the user's spine.
command -v claude >/dev/null 2>&1 || npm install -g @anthropic-ai/claude-code
command -v codex >/dev/null 2>&1 || npm install -g @openai/codex
rm -rf "$RIG_HOME"
mv "$T/x/turbo-rig" "$RIG_HOME"

# wire the CONTAINER USER's spine — features run as root, the rig does not
# live in root's home. The paths travel as EXPORTED ENV VARS (su -m preserves
# the environment), never interpolated into the -c string — a quote in any
# install path can then not smuggle commands into the remote user's shell.
export RIG_WIRE_SCRIPT="$RIG_HOME/scripts/bootstrap.sh"
export RIG_WIRE_HOME="$REMOTE_HOME"
# Keep the Feature dependency paths if su or PAM resets PATH for the remote user.
export RIG_WIRE_PATH="$PATH"
su -s /bin/bash -m "$REMOTE_USER" -c '
  export HOME="$RIG_WIRE_HOME" PATH="$RIG_WIRE_PATH"
  cd -- "$HOME" && bash "$RIG_WIRE_SCRIPT" --wire
' \
  || fail "bootstrap --wire failed for $REMOTE_USER"

echo "feature turbo-rig: $VERSION → $RIG_HOME (sha256 verified), spine wired for $REMOTE_USER"
