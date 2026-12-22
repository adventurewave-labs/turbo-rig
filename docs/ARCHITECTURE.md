# Turbo Rig architecture

[Open the full-size system map](media/system-map.svg) ·
[Return to the visual walkthrough](../README.md#from-task-to-verified-change)

Turbo Rig connects a repository constitution, isolated Git worktrees, an
independent review gate, and a human merge decision. The public kit provides the
scripts, defaults, templates, and examples. You supply the project repositories,
credentials, execution environment, and operational state.

## How a change moves through the rig

1. **Specify.** Write the intended outcome and fill an acceptance or UAT
   template when the change needs one. The project constitution supplies the
   rules and optional default checks. Use the roster to name the builder,
   reviewer, and available reserve. Declare the builder family that did the work.
2. **Build.** Create a separate Git branch and worktree. The builder edits, tests,
   and commits. The optional Git hook reports staged deletions.
3. **Gate.** The gate reads the target diff and trusted base configuration.
   Deterministic checks run first and can block the change. The standard lane
   uses an authenticated reviewer from a different model family. Supported native
   lanes are Claude Code and Codex, with a custom reviewer option. A project that
   opts into the deterministic-only lane must declare guard paths. The gate
   always guards `AGENTS.md`. The lane can approve only when the guarded files are unchanged and all declared checks
   ran and passed, with at least one passing check. Failed checks,
   missing verdicts, and ambiguous verdicts fail closed. Fix the findings and
   rerun the gate on the changed head.
4. **Open a PR.** Push the approved branch. The PR gate can record the verdict
   and checks on GitHub against the current head. A change to the head needs a
   fresh receipt. A human checks the result and decides whether to merge.
5. **Verify and remember.** Post-merge QA joins GitHub merge records with
   available gate receipts and configured live checks. QA reports and local
   JSONL gate and outcome records are evidence. Save reusable facts in your own
   project memory and use them on the next change.

## Cockpit, execution plane, and Git

The cockpit can be a laptop or a Codespace. Keep the kit available on both
machines. The project Git remote carries commits and branches. A separate
private Git ledger carries handoff notes. The cockpit ships a handoff with
`out`. The execution plane claims it, sends heartbeats while working, and marks
it done after attaching its results. The ledger writes have their own ownership
checks. The project code still goes through a PR and a human merge.

**Rigplane** is the role of a persistent Linux execution plane. Connect your
cockpit to a VPS through DevPod with its SSH provider or use a shell over SSH.
Commands can run on that plane while the session stays in the cockpit. A
handoff moves the work itself, including its branch and a resumable task note.
For temporary work, the remote launcher supports Codespaces, Cloud Shell, and
InstaBox, including retrieval of selected outputs.

The kit documents optional extensions for projects that need more automation.
A dispatcher can pick up handoffs explicitly marked for automatic pickup. A
PR or CI integration can run checks and post advisory evidence. These
integrations require operator setup. A standing server is optional.

See the [remote execution runbook](../runbooks/remote-execution.md), the
[handoff protocol](../runbooks/handoff.md), and the
[two-Codespace guide](CODESPACES.md).

### Always-on automation and Slack

In the reference deployment, Rigplane hosts the OpenClaw Gateway and its
scheduler. A scheduled job starts a script or an agent run. The VPS records
the run and can keep local output such as audit reports or backups. When
delivery is configured, OpenClaw sends a summary or a failure alert through
the connected Slack app to the designated channel. Check execution and
delivery separately when troubleshooting a missing message. Teams and clients
can @mention an AI bot in an authorized Slack thread to request code changes,
clarify requirements, or review progress. OpenClaw routes the mention to the
configured agent. The PR and gate receipt stay in GitHub for code review
and the human merge decision.

Install and configure OpenClaw, the Slack app, destinations, job schedules,
and permissions in your own environment. Allowlist senders and channels that
can request development work. Treat Slack messages as untrusted task input
and scope each agent’s permissions to the project. Keep credentials outside
Git.
See the [OpenClaw automation guide](https://docs.openclaw.ai/automation/cron-jobs)
and [delivery settings](https://docs.openclaw.ai/automation/cron-jobs/delivery).
See [Slack threads and sessions](https://docs.openclaw.ai/channels/slack/threads-and-sessions)
for mention and threading behavior.

## Memory and recovery

**Working evidence.** The branch and spec carry the proposed change and
acceptance criteria. The gate records verdicts and check output. The
handoff ledger carries task ownership and progress. The QA report records
what merged and which live checks ran. Use these records as pointers when
you capture a lesson in memory.

**Cross-session memory.** Use a private Git repository for working memory.
In the reference setup, both planes pull before working and capture their
lessons in distinct dated inbox files. The sync job publishes memory-only
changes. One scheduled job consolidates both inboxes into the project index,
decision notes, and gotchas. Keeping one writer for those curated files
prevents the cockpit and Rigplane from rewriting each other's work. If sync
finds a conflict, record it and stop for reconciliation. On the next task,
read the index, open the relevant notes, and search again using what you
found. For example, a remote run might discover that a fixture needs an
explicit path. Capture the lesson and a link to the QA report. The next
session can look up that fixture in the index and read the evidence before it
plans its checks. Review what you share before recording customer or project
data.

**Search and triage.** In the reference deployment, one consumer turns gate
findings into Markdown intake for Turbo Brain’s searchable vault and MCP
reader. A separate consumer uses RuVector TypeSafe to classify review
findings for human triage. The review gate owns the verdict.

**Recovery.** Git preserves published code, ledger, and memory revisions.
In the reference setup, encrypted Time Machine covers the Mac cockpit. On
Rigplane, a protected local archive captures runtime state and databases
on a schedule. A separate Git snapshot excludes credentials and other
secrets before it goes to a private offsite mirror with its SHA-256 checksum
and source revision. Check the exclusions, freshness, and archive integrity.
Verify the checksum and match the embedded revision to the expected capture.
Run an isolated restore drill to confirm you can recover the state your work
needs. Restrict access to the archives and set retention for both locations.

**What you configure.** The kit provides empty state templates, handoff and
QA commands, and a secrets helper. OpenClaw, Slack, Turbo Brain, RuVector
TypeSafe, and backup storage are reference deployment components. Supply the
integration settings, credentials, and scheduled jobs for your environment.
The secrets helper uses an available OS backend or encrypted
file storage where configured. It refuses new writes when no encrypted store is available. Legacy file entries can still be read and removed with the file backend.
Execution environments can supply their own secrets store.

## Distribution

Each kit release tag anchors the archive and Docker image. The [release workflow](../.github/workflows/release.yml)
validates the tag, runs kit self-tests, and builds the Rust verifier from the
locked Cargo dependencies. Release QA requires both `sha256sum` and the Wasm
verifier to match the archive against its checksum. The Wasm program streams
the archive via standard input and logs a JSON result. The workflow exercises
the rejection paths for changed bytes and invalid checksum data before
checking the release archive. The release notes link to the run with the
verification receipt. The installed kit uses its shell checksum check.

The Docker workflow checks the published image against the tag. The Dev
Container Feature tests its pinned archive as the container user and verifies
its OCI package.
The repository also has a Codespaces configuration that bootstraps the kit and
runs the offline gate self-test.

## Public kit inventory

| Area | Files |
| --- | --- |
| Rules and reviewer prompt | [AGENTS.md](../AGENTS.md), [CLAUDE.md](../CLAUDE.md), [reviewer prompt](../configs/reviewer-prompt.md) |
| Installation and wiring | [install.sh](../install.sh), [bootstrap.sh](../scripts/bootstrap.sh), [release version](../KIT-VERSION), [Quickstart](QUICKSTART.md) |
| Builder setup | [roster.sh](../scripts/roster.sh), [spec-init.sh](../scripts/spec-init.sh), [spec template](../specs/templates/spec-template.md), [UAT template](../specs/templates/uat.md), [wt.sh](../scripts/wt.sh), [deletion hook](../scripts/git-hooks/pre-commit), [roster runbook](../runbooks/swap-roster.md) |
| Review and GitHub receipt | [review.sh](../scripts/review.sh), [cross-review runbook](../runbooks/cross-review.md) |
| QA and outcome evidence | [merge-qa.sh](../scripts/merge-qa.sh), [qa-report.sh](../scripts/qa-report.sh), [rig-log.sh](../scripts/rig-log.sh), [QA stub](../qa/README.md), [QA runbook](../runbooks/qa-handoff.md) |
| Execution and handoff | [remote.sh](../scripts/remote.sh), [handoff.sh](../scripts/handoff.sh), [handoff ledger notes](../handoffs/README.md), [remote runbook](../runbooks/remote-execution.md), [handoff runbook](../runbooks/handoff.md), [Codespaces guide](CODESPACES.md) |
| Distributed state | [secret.sh](../scripts/secret.sh), [memory stub](../memory/README.md), [repo list stub](../repos.txt), [Git ignore rules](../.gitignore) |
| Release and packaging | [archive workflow](../.github/workflows/release.yml), [Docker workflow](../.github/workflows/docker.yml), [Dockerfile](../Dockerfile), [Docker exclusions](../.dockerignore), [Feature workflow](../.github/workflows/feature.yml), [Feature metadata](../src/turbo-rig/devcontainer-feature.json), [Feature installer](../src/turbo-rig/install.sh), [Feature test](../src/turbo-rig/test.sh), [Codespaces configuration](../.devcontainer/devcontainer.json), [Codespaces post-create](../.devcontainer/post-create.sh) |
| Documentation and media | [README](../README.md), [license](../LICENSE), [README header](media/readme-header.svg), [review loop](media/review-loop.svg), [handoff diagram](media/codespaces-handoff.svg), [system map](media/system-map.svg), [workflow](media/walkthrough-workflow.svg), [gate](media/walkthrough-gate.svg), [Rigplane](media/walkthrough-rigplane.svg), [memory and recovery](media/walkthrough-memory.svg), [two-Codespace demo](media/codespaces-demo.gif) |
