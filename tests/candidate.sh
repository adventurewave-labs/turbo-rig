#!/usr/bin/env bash
# Run against an extracted, unmodified Git archive on a disposable runner.
set -euo pipefail
cd "$(dirname "$0")/.."
src="$(pwd -P)"
temp=$(mktemp -d)
work=$(cd "$temp" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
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
for script in review handoff qa-report merge-qa remote rig-log spec-init secret; do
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
python3 - "$src" <<'PY'
import hashlib, json, os, sys, tarfile
from pathlib import Path
root = Path(os.environ['FIXTURE'])
src = Path(sys.argv[1])
pin = os.environ['PIN']
assert json.loads((src/"src/turbo-rig/devcontainer-feature.json").read_text())["options"]["version"]["default"] == pin
name = "turbo-rig-" + pin + ".tar.gz"
with tarfile.open(root/"1", "w:gz") as archive:
    archive.add(src, arcname="turbo-rig")
digest = hashlib.sha256((root/"1").read_bytes()).hexdigest()
(root/"2").write_text(digest + "  " + name + "\n")
(root/pin).write_text(json.dumps(dict(tag_name=pin, assets=[
    dict(name=name, id=1), dict(name=name+".sha256", id=2)])))
PY
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
dest=/dev/stdout
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift; dest=$1 ;;
    https://api.github.com/repos/adventurewave-labs/turbo-rig/releases/tags/"$PIN") file=$PIN ;;
    https://api.github.com/repos/adventurewave-labs/turbo-rig/releases/assets/[12]) file=$(basename "$1") ;;
  esac
  shift
done
cat "$FIXTURE/$file" > "$dest"
STUB
chmod +x "$work/bin/curl"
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
