# ![Turbo Rig](docs/media/readme-header.svg)

**Holiday Edition · v0.7.0 candidate · MIT**

Turbo Rig gives AI coding agents a repeatable path from task to verified
change. Build in an isolated Git worktree, get a second model family to review
the diff, and give a human the evidence to decide when to merge. Run the
workflow from your laptop, a Codespace, or your own Linux VPS.

[Open in Codespaces](https://codespaces.new/adventurewave-labs/turbo-rig) ·
[Quickstart](docs/QUICKSTART.md) · [Watch the two-Codespace demo](#see-the-handoff-in-action) ·
[Turbo Rig website](https://www.turbo-rig.com/)

## System map

[![Turbo Rig architecture showing cockpit and Rigplane handoffs, Slack collaboration, review and human merge, post-merge QA, project memory, and backups.](docs/media/posting/turbo-rig-architecture.png)](docs/media/posting/turbo-rig-architecture.png)

## From task to verified change

[![Project rules, a team roster, and shared evidence support the specify, build, review, merge, and verify workflow.](docs/media/walkthrough-workflow.svg)](docs/media/walkthrough-workflow.svg)

Start with an outcome and acceptance checks. The repository constitution sets
the rules. The roster names the builder, reviewer, and reserve. Each change
gets its own branch and worktree, so agents can work in parallel on different
changes. After a human merges, post-merge QA records the merge, review
evidence, and any configured live checks. The next agent can pick up where
that work ended.

[Explore the architecture and full kit inventory](docs/ARCHITECTURE.md#public-kit-inventory)

## Independent review, pinned to the commit

[![The gate runs declared checks, routes eligible diffs through independent or deterministic review, and pins approval to the PR head.](docs/media/walkthrough-gate.svg)](docs/media/walkthrough-gate.svg)

The gate reads rules from the trusted base and checks the target diff. A Codex
builder can hand the diff to Claude, and a Claude builder can hand it to Codex.
A custom lane can supply another reviewer family. Failed checks, reviewer findings, and missing or ambiguous verdicts
block approval. Fix the findings and rerun on the new commit.

For narrowly scoped changes, a repository can opt into deterministic review.
Its declared guard paths must be unchanged, at least one check must run,
and all declared checks must pass. Either approval path can produce a GitHub
receipt tied to the exact PR head. A person reads the evidence and decides
whether to merge. For a Codex-built change, use
`--builder-family openai --reviewer claude`. After opening the PR, run
`review.sh --pr NUMBER` with those same options to post the head-pinned receipt.

[Configure the review gate](runbooks/cross-review.md) ·
[Run post-merge QA](runbooks/qa-handoff.md)

## Start in the cockpit. Run on Rigplane.

[![A laptop or Codespace cockpit reaches a persistent Linux Rigplane VPS through DevPod or SSH. OpenClaw sends job reports and alerts to Slack. Teams and clients can @mention AI bots to request development work and review progress in authorized threads. Both planes use a project Git remote and a separate private handoff ledger.](docs/media/walkthrough-rigplane.svg)](docs/media/walkthrough-rigplane.svg)

Use your laptop or a Codespace as the cockpit. For a persistent worker, use a
Linux VPS as Rigplane and connect through DevPod or SSH. For disposable
compute, run on Codespaces, Cloud Shell, or InstaBox.

The project repository carries branches and commits. A separate private Git
ledger carries the task context. The cockpit pushes the branch and ships a
handoff. The worker claims it, sends heartbeats while it works, and records
completion with its results. The branch goes back through the same PR and
human merge workflow.

**Keep running when the cockpit closes.** In the reference setup, the
OpenClaw Gateway on Rigplane starts scheduled scripts and agent jobs for
health checks, backups, and reports. Configured jobs send summaries or
failure alerts to Slack. In an authorized Slack thread, teams and clients can
**@mention an AI bot** to request development work, clarify requirements, and
review progress. Code review and merge decisions stay in GitHub. Configure
OpenClaw, the Slack app, job definitions, and channel access for your setup.
Allowlist the senders who can request work and scope each bot to the relevant
projects. Keep credentials out of Git.

[Connect an execution plane](runbooks/remote-execution.md) ·
[Ship and claim a handoff](runbooks/handoff.md)

## Carry context forward. Keep recovery copies.

[![Cockpit and Rigplane capture separate inbox notes, sync them through private Git, and feed one consolidator. Turbo Brain supports recall through MCP, and RuVector TypeSafe classifies review findings. Recovery uses encrypted Mac backups, local VPS archives, and a separate private offsite copy.](docs/media/walkthrough-memory.svg)](docs/media/walkthrough-memory.svg)

1. **Capture.** The cockpit and Rigplane write dated notes in separate inbox
   files. Save decisions, gotchas, and lessons with links to the relevant
   spec, PR receipt, or QA report.
2. **Sync.** Each plane pulls the latest memory and publishes its own inbox
   changes to a private Git repository. The history shows what changed.
3. **Consolidate.** One scheduled writer reads the inboxes, folds recurring
   findings into the project index, decisions, and gotchas, and commits the
   curated files.
4. **Recall.** Start the next session with the index. Open the relevant notes,
   then search again with what you learned. Follow the evidence link when you
   need the original result.

In the reference deployment, **Turbo Brain** makes project context searchable
through its vault and MCP reader. **RuVector TypeSafe** classifies review
findings for human triage. The gate log supplies evidence to both paths.

The Mac cockpit uses encrypted Time Machine backups. Rigplane keeps protected
local archives of runtime state and databases. A separate Git snapshot
excludes secrets before it goes to a private offsite mirror with a checksum
and source revision. Audit freshness, archive integrity, SHA-256, and revision.
Test restores in an isolated environment.

The public kit starts with empty state and templates. Configure the reference
integrations, consolidation, backup schedules, and storage separately.

[See how memory and recovery fit together](docs/ARCHITECTURE.md#memory-and-recovery)

## See the handoff in action

![Two Codespaces demonstrate the cockpit handing off a branch, the rigplane claiming it, and the resulting PR.](docs/media/codespaces-demo.gif)

[Open the kit in a Codespace](https://codespaces.new/adventurewave-labs/turbo-rig)
and wait for `SELFTEST PASS`. To follow the demo, open a second Codespace,
give both workspaces access to the project and your private handoff ledger,
and follow the [two-Codespace guide](docs/CODESPACES.md).

## Try it on your own project

For a local install, use macOS or Linux with Git, Bash, Python 3.9+, Node.js with
npm, curl, tar, and a SHA-256 tool. Add GitHub CLI for PR operations and bring
your own builder and reviewer accounts.

## Try the Holiday Edition from this checkout

Run these from the repository root with Git 2.28+, Bash, Python 3.9+ and Node.js.
The demo needs no login. Doctor lists any setup still needed for real work.

```bash
node bin/turbo-rig.js demo --yes
node bin/turbo-rig.js doctor
node bin/turbo-rig.js wrapped --days 7
node bin/turbo-rig.js wrapped --html > wrapped.html
node bin/turbo-rig.js loop examples/release-manifest.json --replay examples/observed.json
```

See [the command guide](docs/QUICKSTART.md#holiday-commands) for privacy, exit codes and live verification.

The shell example installs the previous stable kit. For the four new commands use this checkout until v0.7.0 ships. Use a fresh directory and keep existing state intact.

### Inspect the installer before running it

```bash
rig_installer="$(mktemp)"
curl -fsSL https://raw.githubusercontent.com/adventurewave-labs/turbo-rig/v0.6.1/install.sh -o "$rig_installer"
less "$rig_installer"
RIG_VERSION=v0.6.1 bash "$rig_installer" --check
RIG_VERSION=v0.6.1 bash "$rig_installer"
rm -f "$rig_installer"
```

The installer checks the release checksum before installing to `~/turbo-rig`.
Follow the [Quickstart](docs/QUICKSTART.md#2-configure-your-reviewer) to
authenticate a reviewer, create a worktree, and run your first gate.

### Install with npm

Once v0.7.0 is available on npm, run the pinned launcher. The GitHub release
and the shell installer can be available before npm approval.

```bash
npx --yes turbo-rig@0.7.0 --check
npx --yes turbo-rig@0.7.0 install
```

The [npm package](https://www.npmjs.com/package/turbo-rig?activeTab=versions) runs the
installer for GitHub release v0.7.0. `--check` verifies prerequisites and
release availability. `install` downloads the archive, verifies its SHA-256,
and sets up the kit in `~/turbo-rig`. Use `RIG_HOME=/path/to/rig` on the
install command to choose a fresh directory if you already have a kit.

### Previous distribution (v0.6.1)

| Channel | Public reference |
| --- | --- |
| npm | [Check the registry for the approved version](https://www.npmjs.com/package/turbo-rig?activeTab=versions) |
| Release archive | [Turbo Rig v0.6.1 and SHA-256 checksum](https://github.com/adventurewave-labs/turbo-rig/releases/tag/v0.6.1) |
| Docker image | `ghcr.io/adventurewave-labs/turbo-rig-public:0.6.1` |
| Dev Container Feature | `ghcr.io/adventurewave-labs/public-features/turbo-rig:0.2.2` |

Add this entry to the `features` property of your `devcontainer.json`. The
Feature installs the pinned v0.6.1 kit by default.

```json
{
  "features": {
    "ghcr.io/adventurewave-labs/public-features/turbo-rig:0.2.2": {}
  }
}
```

### Release verification

GitHub Actions checks the archive against its SHA-256 checksum with both GNU
`sha256sum` and a Rust WebAssembly verifier before publishing. The workflow
self-tests rejection of changed bytes and an invalid checksum record. Open the
workflow run linked from the release notes and look for `"status":"match"` in the
Wasm JSON receipt. The installers also check the published checksum on download.
See [distribution architecture](docs/ARCHITECTURE.md#distribution).

Report a public beta issue in [GitHub Issues](https://github.com/adventurewave-labs/turbo-rig/issues/new)
with a minimal example and scrubbed logs.

[Posting graphics (PNG)](docs/media/posting/) ·
[Full system map](docs/media/system-map.svg) ·
[Kit inventory](docs/ARCHITECTURE.md#public-kit-inventory) ·
[MIT license](LICENSE)
