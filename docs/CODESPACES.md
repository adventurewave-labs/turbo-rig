# Turbo Rig in GitHub Codespaces

In the kit repository, choose **Code → Codespaces → Create codespace**.
Wait for the post-create step to finish. It installs the agent CLIs, wires the
constitution for the Codespace user, and runs the offline gate self-test. The
terminal readiness message reads `SELFTEST PASS`.

Run `claude auth login` or `codex login` for the harnesses you use. Follow
[the reviewer and first-PR steps](QUICKSTART.md#2-configure-your-reviewer), using
the path from the Codespace workspace as `rig`.

The Codespace's GitHub token is scoped to its source repository. To push to a
different repository, configure GitHub credentials with access to that
repository. Keep any tokens in Codespaces secrets or the GitHub CLI credential
store.

Codespaces are disposable. Push work on your feature branch before deleting the
Codespace. The local gate log is ephemeral. A PR receipt remains in GitHub.
