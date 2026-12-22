#!/usr/bin/env bash
# Disposable container only. Exercise the actual installer and su boundary.
set -euo pipefail
test -f /.dockerenv && test "$(id -u)" = 0 || exit 2
cd /opt/turbo-rig
test -f /tmp/kit.tgz && test -f /tmp/kit.sha256 || exit 2
unset VERSION RIGHOME GITHUB_TOKEN GH_TOKEN
export FIXTURE="$(mktemp -d)" PIN="$(cat KIT-VERSION)"
bash tests/release-fixture.sh /tmp/kit.tgz /tmp/kit.sha256
export PATH="$FIXTURE/bin:$PATH"
export _REMOTE_USER=rigfeat _REMOTE_USER_HOME=/home/rigfeat
useradd -m -s /bin/bash "$_REMOTE_USER"
target=/usr/local/share/turbo-rig
test ! -e "$target"
# A failed checksum must leave the target and the user's wiring untouched.
mv "$FIXTURE/2" "$FIXTURE/good"
echo bad > "$FIXTURE/2"
if bash src/turbo-rig/install.sh > "$FIXTURE/rejected" 2>&1; then exit 1; fi
grep -F 'SHA256 mismatch' "$FIXTURE/rejected"
test ! -e "$target"
test ! -e "$_REMOTE_USER_HOME/.claude/CLAUDE.md"
test ! -e "$_REMOTE_USER_HOME/.codex/AGENTS.md"
mv "$FIXTURE/good" "$FIXTURE/2"
bash src/turbo-rig/install.sh
test "$(cat "$target/KIT-VERSION")" = "$PIN"
mkdir "$FIXTURE/expected"
tar -xzf /tmp/kit.tgz -C "$FIXTURE/expected"
diff -qr --no-dereference "$FIXTURE/expected/turbo-rig" "$target"
for pointer in .claude/CLAUDE.md .codex/AGENTS.md; do
  test ! -e "/root/$pointer"
  test ! -L "$_REMOTE_USER_HOME/$pointer"
  test "$(stat -c '%U' "$_REMOTE_USER_HOME/$pointer")" = "$_REMOTE_USER"
  grep -Fq "$target/AGENTS.md" "$_REMOTE_USER_HOME/$pointer"
done
su -s /bin/bash "$_REMOTE_USER" -c '
  set -eu
  cd "$HOME"
  test "$(id -u)" != 0
  test "$HOME" = /home/rigfeat
  test ! -w /usr/local/share/turbo-rig/scripts/bootstrap.sh
  bash /usr/local/share/turbo-rig/src/turbo-rig/test.sh
  node /usr/local/share/turbo-rig/bin/turbo-rig.js demo --yes
'
echo "PASS: verified archive, root install, user-owned wiring and non-root demo"
