#!/usr/bin/env node

const { spawnSync } = require('node:child_process');
const { join } = require('node:path');
const { version } = require('../package.json');

const args = process.argv.slice(2);
const command = args[0];
const scripts = new Map([
  ['doctor', 'kit-start.py'], ['demo', 'kit-start.py'],
  ['wrapped', 'kit-wrapped.py'], ['loop', 'turbo-loop.py'],
]);

if (args.length === 0 || (args.length === 1 && ['--help', '-h'].includes(command))) {
  console.log(`Turbo Rig Kit v${version}
Usage: turbo-rig <command>

  doctor       Diagnose local setup offline
  demo         Try two deterministic reviews in a disposable project
  wrapped      Summarize your gate history locally
  loop         Observe a GitHub release or replay saved evidence
  --check      Check prerequisites and GitHub release availability
  install      Download, verify, and install the pinned kit
  --selftest   Run the installer checks offline
  --version   Print the npm package version

https://www.turbo-rig.com/`);
} else if (scripts.has(command)) {
  const file = scripts.get(command);
  const parameters = file === 'kit-start.py' ? args : args.slice(1);
  const result = spawnSync('python3', ['-I', '-B', join(__dirname, '..', 'scripts', file), ...parameters],
                           { stdio: 'inherit' });
  if (result.error) console.error('[turbo-rig] Python 3.9+ is required.');
  process.exitCode = result.status ?? 1;
} else if (args.length === 1 && command === '--version') {
  console.log(version);
} else if (args.length === 1 && ['--check', 'install', '--install', '--selftest'].includes(command)) {
  const installer = join(__dirname, '..', 'install.sh');
  const result = spawnSync('bash', [installer, command], {
    env: { ...process.env, RIG_VERSION: `v${version}` },
    stdio: 'inherit',
  });
  if (result.error) {
    console.error(`[turbo-rig] Could not run the installer with Bash. ${result.error.message}`);
  }
  process.exitCode = result.status ?? 1;
} else {
  console.error('[turbo-rig] Use --help for the supported commands.');
  process.exitCode = 1;
}
