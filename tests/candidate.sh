#!/usr/bin/env bash
# Run against an extracted, unmodified Git archive on a disposable runner.
set -euo pipefail
cd "$(dirname "$0")/.."
src="$(pwd -P)"
temp=$(mktemp -d)
work=$(cd "$temp" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
runner_home=$HOME
runner_tmp=${TMPDIR:-/tmp}
export HOME="$work/home" TMPDIR="$work/tmp" GIT_CONFIG_NOSYSTEM=1
export npm_config_prefix="$work/npm" npm_config_update_notifier=false
export PATH="$npm_config_prefix/bin:$PATH"
unset RIG_HOME RIG_STATE_DIR GITHUB_TOKEN GH_TOKEN RIG_INSTALL_FORCE RIG_VERSION GIT_CONFIG_GLOBAL
mkdir "$HOME" "$TMPDIR" "$work/customer" "$work/bin"
mkdir -p "$HOME/.config"/rig
git config --global user.name "Kit tester"
git config --global user.email "kit@example.invalid"
for file in install.sh scripts/*.sh tests/*.sh src/turbo-rig/*.sh; do /bin/bash -n "$file"; done
python3 -IB -m unittest discover -s tests
bash install.sh --selftest
bash scripts/roster.sh selftest
test_storage() (
  echo "Testing storage in $1"
  if [[ "$(uname)" != Darwin ]]; then
    /bin/bash "$1" --selftest
    exit
  fi
  # security reads user-domain preferences. Use the same disposable runner
  # account that selected the fixture, never a developer's login Keychain.
  [[ "${GITHUB_ACTIONS:-}" == true && -n "${KIT_TEST_KEYCHAIN:-}" ]] || exit 1
  export HOME="$runner_home" TMPDIR="$runner_tmp"
  for setting in default-keychain list-keychains; do
    actual=$(security "$setting" -d user)
    [[ "$actual" == *"\"$KIT_TEST_KEYCHAIN\"" && "$actual" != *$'\n'* ]] || {
      echo "Expected only the disposable Keychain in $setting" >&2
      exit 1
    }
  done
  test "$(/bin/bash "$1" backend)" = keychain
  mkdir -p "$HOME/.config"/rig
  python3 - "$1" <<'WATCH'
import os, signal, subprocess, sys
test = subprocess.Popen(["/bin/bash", sys.argv[1], "--selftest"], start_new_session=True)
try:
    sys.exit(test.wait(timeout=90))
except subprocess.TimeoutExpired:
    os.killpg(test.pid, signal.SIGKILL)
    test.wait()
    sys.exit("Native Keychain test timed out after 90 seconds")
WATCH
)
test_storage "$src/scripts/secret.sh"
for script in qa-report review handoff merge-qa remote rig-log spec-init; do
  echo "Testing $script"
  /bin/bash "scripts/$script.sh" --selftest
done
# Test the refusal path even when the execution plane has encrypted storage.
mkdir "$work/min"
for tool in bash uname mktemp ls rmdir dirname cat; do
  ln -s "$(command -v "$tool")" "$work/min/$tool"
done
PATH="$work/min" /bin/bash scripts/secret.sh --selftest

npm pack --ignore-scripts --pack-destination "$work" --json > "$work/pack.json"
bash tests/check-pack.sh "$work/pack.json"
export FIXTURE="$work" PIN="$(cat KIT-VERSION)"
bash tests/release-fixture.sh
cd "$work/customer"
printf '%s\n' '{"private":true}' > package.json
npm install --offline --ignore-scripts --no-audit --no-fund "$work"/turbo-rig-*.tgz
cli="$PWD/node_modules/.bin/turbo-rig"
test "v$("$cli" --version)" = "$PIN"
"$cli" --selftest
"$cli" demo --yes
"$cli" loop "$src/examples/release-manifest.json" --replay "$src/examples/observed.json"
export PATH="$work/bin:$PATH"
"$cli" --check
export RIG_HOME="$HOME/fresh kit"
mv "$work/2" "$work/good"
echo bad > "$work/2"
if "$cli" install > "$work/failure" 2>&1; then exit 1; fi
grep -i mismatch "$work/failure"
test ! -e "$RIG_HOME"
mv "$work/good" "$work/2"
# install.sh invokes bootstrap.sh, which installs missing Claude and Codex CLIs
# globally under the isolated npm prefix exported above. Test that contract.
"$cli" install
diff -qr "$src" "$RIG_HOME"
if [[ "$(uname)" == Darwin ]]; then
  test_storage "$RIG_HOME/scripts/secret.sh"
fi
for tool in claude codex; do
  command -v "$tool" || { echo "Bootstrap did not install $tool" >&2; exit 1; }
  "$tool" --version
done
for pass in 1 2; do
  bash "$RIG_HOME/scripts/bootstrap.sh" --wire
done
bash "$RIG_HOME/scripts/roster.sh" set --workhorse Codex --frontier "Claude Code" --reserve "Gemini CLI"
"$cli" doctor --json > "$work/doctor.json"
python3 - "$work/doctor.json" <<'PY'
import json, sys
checks = {v['check']: v['status'] for v in json.load(open(sys.argv[1]))['checks']}
assert checks['claude wiring'] == checks['codex wiring'] == 'ok', checks
PY
printf 'keep original\n' > "$HOME/.claude/CLAUDE.md"
bash "$RIG_HOME/scripts/bootstrap.sh" --wire
grep -qx 'keep original' "$HOME"/.claude/CLAUDE.md.pre-rig.*
git init -q -b main
git commit --allow-empty -qm 'Unrelated project'
bash "$RIG_HOME/scripts/review.sh" --selftest
echo "PASS: archive, package, checksum refusal, fresh install, repeat wiring, Doctor and installed review"
