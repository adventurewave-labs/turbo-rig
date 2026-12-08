# ![Turbo Rig](docs/media/readme-header.svg)

**Public beta · v0.6.0 · MIT**

Turbo Rig is a DevOps toolkit for AI coding agents. Give each change its own Git
worktree, run your project's checks, and send the diff to a reviewer from a
different model family. The gate fails closed when a check fails or a verdict is
missing. A human reads the result and decides when to merge.

[Quickstart](docs/QUICKSTART.md) · [Open in Codespaces](https://codespaces.new/adventurewave-labs/turbo-rig) ·
[v0.6.0 release](https://github.com/adventurewave-labs/turbo-rig/releases/tag/v0.6.0) ·
[Project site](https://www.turbo-rig.com/)

![Build in a worktree, get independent review, and let a human decide whether to merge.](docs/media/review-loop.svg)

## Get started

Use GitHub Codespaces for a preconfigured Linux workspace, or install locally on
macOS or Linux with Git, Bash, Python 3, Node.js with npm, curl, tar, and a SHA-256
tool. GitHub CLI is needed for PR operations. Bring your own accounts for the
builder and the reviewer.

```bash
rig_installer="$(mktemp)"
curl -fsSL https://raw.githubusercontent.com/adventurewave-labs/turbo-rig/v0.6.0/install.sh -o "$rig_installer"
less "$rig_installer"
RIG_VERSION=v0.6.0 bash "$rig_installer" --check
RIG_VERSION=v0.6.0 bash "$rig_installer"
rm -f "$rig_installer"
```

The installer checks the release checksum before installing to `~/turbo-rig`.
Follow the [Quickstart](docs/QUICKSTART.md#2-configure-your-reviewer) to sign in
to a reviewer and run your first gate.

## Review a change

1. Create a worktree with `scripts/wt.sh` and commit your change there.
2. Run the gate. Set the builder family to the tool that made the change. For
   example, use `--builder-family openai --reviewer claude` for a Codex change.
3. Fix findings and rerun the gate on the latest commit. After approval, open a
   PR and run `review.sh --pr NUMBER` with the same family options to attach a
   receipt for the current head.
4. A human reviews and merges the PR. Run [post-merge QA](runbooks/qa-handoff.md)
   using the project's checks.

## System map

[![Turbo Rig system map covering installation, build, review, Git handoff, human merge, QA, and state.](docs/media/system-map.svg)](docs/media/system-map.svg)

[Read the architecture and complete public kit inventory](docs/ARCHITECTURE.md).

## Codespaces

[Open the kit in a Codespace](https://codespaces.new/adventurewave-labs/turbo-rig)
and wait for `SELFTEST PASS`. To work across a cockpit and a rigplane, open two
workspaces and point both at the same private handoff ledger. Push the project
branch from the cockpit, then claim its handoff and continue on the rigplane.

![A cockpit ships a Git branch and handoff, a rigplane claims it, and a human receives the resulting pull request.](docs/media/codespaces-handoff.svg)

See the [Codespaces guide](docs/CODESPACES.md), the [recorded two-Codespace demo](docs/media/codespaces-demo.gif), and the [handoff runbook](runbooks/handoff.md).
Use your own private Git repo for handoff notes and bring GitHub permissions for
the project and ledger.

## Distribution

| Channel | Public reference |
| --- | --- |
| Release archive | [Turbo Rig v0.6.0 and SHA-256 checksum](https://github.com/adventurewave-labs/turbo-rig/releases/tag/v0.6.0) |
| Docker image | `ghcr.io/adventurewave-labs/turbo-rig-public:0.6.0` |
| Dev Container Feature | `ghcr.io/adventurewave-labs/public-features/turbo-rig:0.2.1` |

Add this entry to the `features` property of your `devcontainer.json`. The
Feature installs the pinned v0.6.0 kit by default.

```json
{
  "features": {
    "ghcr.io/adventurewave-labs/public-features/turbo-rig:0.2.1": {}
  }
}
```

## Reference

- [Cross-family review](runbooks/cross-review.md) covers reviewer selection, deterministic checks, and verdicts.
- [Remote execution](runbooks/remote-execution.md) covers disposable execution environments.
- [Handoff](runbooks/handoff.md) covers shipping, claiming, and archiving tasks.
- [Post-merge QA](runbooks/qa-handoff.md) covers reports and live checks.

The kit includes scripts, documentation, and empty state templates. Keep your
credentials and private project state in your own environment. Report a public
beta issue in [GitHub Issues](https://github.com/adventurewave-labs/turbo-rig/issues/new)
with a minimal example and scrubbed logs.

[MIT license](LICENSE)
