#!/usr/bin/env bash
# post-create.sh — turn a fresh Codespace into a Rig execution plane.
# Order matters; every step is why-noted in the spec. Idempotent; fails loudly (postCreate failure surfaces in the Codespace UI).
set -uo pipefail
RIG="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
say() { printf '\033[1;34m[turbo-rig]\033[0m %s\n' "$*"; }

# 1. Encrypted secret backend: without `age`, secret.sh falls back to a LOUDLY-WARNED
#    plaintext file. Codespace secrets arrive as env vars and bypass secret.sh — age is
#    for anything you choose to store persistently on a long-lived plane.
if ! command -v age >/dev/null 2>&1; then
  sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
  sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y age >/dev/null 2>&1 || true
fi
command -v age >/dev/null 2>&1 && say "age present — secret.sh backend will be encrypted" \
  || say "WARN: age unavailable — secret.sh would warn and use plaintext; prefer env-var secrets"

# 2. bootstrap --wire only writes the Claude pointer if ~/.claude exists; in a fresh
#    Codespace it doesn't until claude runs once.
mkdir -p "$HOME/.claude"

# 3. Fresh Codespaces carry no git identity — the first commit would fail.
git config --global user.name  >/dev/null 2>&1 || git config --global user.name  "turbo-rig codespace"
git config --global user.email >/dev/null 2>&1 || git config --global user.email "codespace@turbo-rig.local"

# 4. The installer: CLIs, secrets home, git hygiene, spine wiring.
bash "$RIG/scripts/bootstrap.sh" --wire || { say "ERROR: bootstrap.sh --wire failed"; exit 1; }

# 5. Self-test — judge by EXIT CODE ONLY (0 pass / 3 fail); stderr noise is not failure.
#    --selftest contains hermetic end-to-end gate rounds (file: debug reviewer), so this
#    proves the whole pipeline with zero auth.
bash "$RIG/scripts/review.sh" --selftest
rc=$?
if [[ $rc -eq 0 ]]; then
  say "SELFTEST PASS — this Codespace is a rig plane. Next: auth, one-time (docs/CODESPACES.md)."
else
  say "ERROR: review.sh --selftest exited $rc — plane NOT verified"
  exit "$rc"
fi
