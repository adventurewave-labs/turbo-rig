# Turbo Rig architecture

[Open the full-size system map](media/system-map.svg)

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
   opts into the deterministic-only lane must declare guard paths. The lane can
   approve only when the guarded files are unchanged and all declared checks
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

The remote launcher can run commands in Codespaces, Cloud Shell, or InstaBox,
and can copy selected output back. The manual DevPod/VPS path is documented
separately. Dispatcher and CI integrations are configurable extensions. The
default kit does not provision a dispatcher or require a standing server.

Keep credentials outside Git. The secrets helper uses an available OS backend
or encrypted file storage where configured, and warns before the plaintext
fallback. Execution environments can supply their own secret store. Project
memory, handoff records, QA reports, and the repo list start with templates or
stubs. They belong to your setup.

## Distribution

The v0.6.0 tag anchors the archive and Docker image. Release checks validate the
tag, run the kit self-tests, and publish the archive and checksum. The Docker
workflow checks the published image against the tag. The Dev Container Feature
tests its pinned archive as the container user and verifies its OCI package.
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
| Documentation and media | [README](../README.md), [license](../LICENSE), [README header](media/readme-header.svg), [review loop](media/review-loop.svg), [handoff diagram](media/codespaces-handoff.svg), [system map](media/system-map.svg), [two-Codespace demo](media/codespaces-demo.gif) |
