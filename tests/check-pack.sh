#!/usr/bin/env bash
set -euo pipefail
node - "$1" <<'JS'
const fs = require('node:fs');
const assert = require('node:assert/strict');
const manifest = require('./package.json');
const [pack] = JSON.parse(fs.readFileSync(process.argv[2]));
assert.equal(pack.version, manifest.version);
assert.equal('v' + pack.version, fs.readFileSync('KIT-VERSION', 'utf8').trim());
assert.deepEqual(pack.files.map(f => f.path).sort(),
  [...manifest.files, 'README.md', 'LICENSE', 'package.json'].sort());
JS
