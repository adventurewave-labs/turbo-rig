# Runbook — Remote execution (VPS + Codespaces)

The Mac is the control plane. Everything that builds, runs containers, or needs
full permissions happens remote. No local Docker — by design and by hardware.

> **Two ways work reaches the VPS — this page is only the first.**
> - **Remote execution (this page):** a *command* runs remotely because the
>   cockpit can't or shouldn't run it (Docker, big builds, full-permission
>   work). The session stays where it is.
> - **Session handoff (lid-close):** a whole session's *work* moves to the
>   plane and continues while the laptop is closed. The trigger is
>   **"handoff to the vps"** — recipe: [`runbooks/handoff.md`](handoff.md).
>   If the laptop is closing and the work must continue, you want the
>   handoff, not a remote lane.

## VPS via DevPod (SSH provider)
Install DevPod on your workstation and configure SSH access to your execution server.

```bash
# one-time: register the VPS as a provider target
devpod provider add ssh --hostname <vps-host> --user <user>

# create a workspace from the turbo-flow devcontainer
devpod up <workspace-name> --devcontainer-path .devcontainer/devcontainer.json \
  --repo https://github.com/<you>/<your-project>

# get a shell (agents can run here with loosened permissions)
devpod ssh <workspace-name>

# From inside the workspace, install the kit using the pinned archive in the
# Quickstart. Use a separate path for a second installation.
```

See the [Quickstart](../docs/QUICKSTART.md) for the install commands.

Rules inside the VPS plane:
- `--dangerously-skip-permissions` / yolo modes are ALLOWED here (isolated box) — never on the Mac.
- The gate still applies: run `~/turbo-rig/scripts/review.sh` on the VPS before PRs born there.
- Inactivity shutdown: `devpod stop <workspace>` when done; `devpod delete` for disposables.

## GitHub Codespaces (ephemeral)
```bash
gh codespace create -R <you>/<repo> -m basicLinux32gb
gh codespace ssh -c <name>
# stream files out when needed (existing workflow): rsync/scp over the codespace ssh alias
```
Use for: throwaway builds, testing the devcontainer, running scary experiments.
Codespaces have your gh auth — agents there can open PRs but must still never merge (Law 3).

## InstaBox (ephemeral, agent-native)
```bash
# one-time: install CLI + sign in (instabox login --device works headless)
npx instabox@latest            # or: instabox login --device
# then drive it like any lane — or by hand:
instabox create --name <box> --template agent-browser --timeout 2h --on-timeout kill   # free plan: agent-browser only; --auto-suspend 0s is paid (free forces 30m — a duration flag, raw seconds fail)
instabox ssh <box>
instabox rm <box>
```
Free tier: 5 sandboxes in any state (paused/stopped count — delete when done),
each 4 vCPU / 8 GB, root + Docker inside. `--on-timeout kill` self-deletes a box
even if the Mac dies mid-run, so prefer it for anything unattended.
Rules on this plane:
- Cattle, not pets: no state survives intent — sync artifacts home (`--dir/--out`).
- `--no-vault` on rig boxes: vault is third-party server-side storage; rig
  secrets live in `~/.config/rig/env` on machines we control, never there.
- `INSTABOX_NO_TELEMETRY=1` always (remote.sh sets it for you).
- Eval overflow: codespace cap (5 running) + instabox (5) = 10 parallel slots,
  zero GitHub-billing coupling — the relief valve when the fleet saturates.

## Which plane when?
| Work | Plane |
|---|---|
| Editing, specs, review, git ops, scheduled digests | Mac (control) |
| npm/cargo installs of projects, docker builds, integration tests | VPS DevPod |
| One-off experiments, "let's see if it even compiles" | Codespace or InstaBox |
| Eval-fleet overflow when codespace slots saturate | InstaBox |
| Anything with `--dangerously-skip-permissions` | Remote ONLY |

## Auto-fire: `remote.sh` (2026-09-21)

The manual recipes above, mechanized and machine-scaled:

- `remote.sh ensure <tools...> -- <cmd>` — tools present → run locally (capable
  machines); anything missing → fire the remote lane. The thin-laptop default.
- `remote.sh run -- <cmd>` — always remote, for work you want off-box even when
  the tool exists locally.
- Lanes: `--lane codespace` (default; gh-authed, throwaway box, auto-deleted,
  free monthly core-hours), `--lane cloudshell` (gcloud-authed one-time;
  free weekly quota; docker+node preinstalled) and `--lane instabox`
  (CLI-authed sandbox, root+Docker, self-kills at `INSTABOX_TIMEOUT`; env
  knobs `INSTABOX_TEMPLATE`, `INSTABOX_TIMEOUT`). All free — the point on a
  low-powered laptop.
- `--dir . --out remote-out` syncs the workdir up and the output dir back.
- `remote.sh cleanup-stale` reaps `rig-remote-*` boxes idle >24h (also run by
  the Monday hygiene pass).
- Law unchanged: no local Docker on the cockpit; secrets never travel up —
  the workdir syncs, the keychain stays home.
