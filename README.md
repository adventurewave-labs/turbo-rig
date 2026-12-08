# Turbo Rig Kit

Turbo Rig gives coding agents a shared constitution, isolated Git worktrees, and
an independent review gate. A reviewer from a different model family checks each
proposed change. Missing verdicts fail closed, and a human makes the merge decision.

**Public beta · v0.6.0 · MIT**

- [Quickstart](docs/QUICKSTART.md) walks through the pinned release archive and your first PR.
- [Codespaces](docs/CODESPACES.md) sets up a disposable Linux workspace.
- [Cross-model review](runbooks/cross-review.md) explains reviewer selection and verdicts.
- [Post-merge QA](runbooks/qa-handoff.md) covers QA reports and repository-specific checks.
- [Remote execution](runbooks/remote-execution.md) covers work on an execution plane.
- [Handoffs](runbooks/handoff.md) use a shared private ledger checkout you control.

Use your own GitHub account and reviewer credentials. The kit starts with blank
user state. Keep your project's state and credentials on your own machine or
execution plane.
