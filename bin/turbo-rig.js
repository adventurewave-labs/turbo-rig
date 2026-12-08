#!/usr/bin/env node

const { spawnSync } = require('node:child_process');
const { join } = require('node:path');
const { version } = require('../package.json');

const args = process.argv.slice(2);
const command = args[0];

if (args.length === 0 || (args.length === 1 && ['--help', '-h'].includes(command))) {
  console.log(`Turbo Rig Kit v${version}
Usage: turbo-rig <command>

  --check      Check prerequisites and GitHub release availability
  install      Download, verify, and install the pinned kit
  --selftest   Run the installer checks offline
  --version   Print the npm package version

https://www.turbo-rig.com/`);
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
