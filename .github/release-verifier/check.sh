#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 ]]; then
  echo 'usage: check.sh <release-archive> <verifier.wasm>' >&2
  exit 2
fi

archive=$1
module=$2
archive_name=$(basename -- "$archive")
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
mapfile -t checksum_lines < "$archive.sha256"
if (( ${#checksum_lines[@]} != 1 )); then
  echo 'Release QA: expected a single SHA-256 record' >&2
  exit 2
fi
expected=${checksum_lines[0]%% *}
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "${checksum_lines[0]}" != "$expected  $archive_name" ]]; then
  echo 'Release QA: malformed SHA-256 record or wrong archive name' >&2
  exit 2
fi

# Run both checks before deciding whether the archive can be published.
native_status=0
(
  cd -- "$(dirname -- "$archive")" || exit 1
  printf '%s  %s\n' "$expected" "$archive_name" | sha256sum --check --strict
) || native_status=$?

wasm_status=0
node "$script_dir/run.mjs" "$archive" "$expected" "$module" || wasm_status=$?

if (( native_status != 0 || wasm_status != 0 )); then
  printf 'Release QA failed (sha256sum=%s, Wasm=%s)\n' "$native_status" "$wasm_status" >&2
  exit 1
fi
