#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo 'usage: selftest.sh <verifier.wasm>' >&2
  exit 2
fi

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
fixture_dir=$(mktemp -d)
trap 'rm -rf -- "$fixture_dir"' EXIT
archive="$fixture_dir/fixture.tar.gz"
log="$fixture_dir/check.log"

# The checksum is for "abc". The supplied fixture ends with a different byte.
printf 'abd' > "$archive"
printf '%s  fixture.tar.gz\n' \
  ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad > "$archive.sha256"

status=0
bash "$script_dir/check.sh" "$archive" "$1" > "$log" 2>&1 || status=$?
if [[ "$status" != 1 ]] ||
  ! grep -Fxq 'Release QA failed (sha256sum=1, Wasm=1)' "$log" ||
  ! grep -Fq '"status":"mismatch"' "$log"; then
  cat "$log" >&2
  echo 'Release QA self-test: both verifiers must reject changed bytes' >&2
  exit 1
fi

printf '%s\n' 'invalid checksum' > "$archive.sha256"
status=0
bash "$script_dir/check.sh" "$archive" "$1" > "$log" 2>&1 || status=$?
if [[ "$status" != 2 ]] ||
  ! grep -Fxq 'Release QA: malformed SHA-256 record or wrong archive name' "$log"; then
  cat "$log" >&2
  echo 'Release QA self-test: a malformed checksum record must be rejected' >&2
  exit 1
fi

echo 'Release QA self-test passed'
