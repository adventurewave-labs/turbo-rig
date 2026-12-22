#!/usr/bin/env bash
# Feature test — runs inside the built container as the remote user.
set -euo pipefail
RIG_HOME="${RIGHOME:-/usr/local/share/turbo-rig}"
test -x "$RIG_HOME/scripts/bootstrap.sh" || { echo "FAIL: bootstrap missing at $RIG_HOME"; exit 1; }
test -s "$HOME/.codex/AGENTS.md" || { echo "FAIL: codex spine not wired for $HOME"; exit 1; }
test -s "$HOME/.claude/CLAUDE.md" || { echo "FAIL: Claude wiring missing"; exit 1; }
for cli in node python3 claude codex; do
  command -v "$cli" >/dev/null || { echo "FAIL: $cli missing from the remote user PATH"; exit 1; }
done
bash "$RIG_HOME/scripts/roster.sh" selftest
echo "feature turbo-rig test: PASS"
