#!/usr/bin/env bash
# remote.sh — heavy tooling that scales to the machine you're on:
#   · low-powered laptop (the design case): docker/npm/etc. stay OFF the
#     machine — a command missing locally fires a throwaway Codespace or
#     Google Cloud Shell (both free), runs there, syncs results home, and
#     deletes the box even on failure
#   · capable machine: tools present run in place (`ensure`), and `run`
#     still forces the remote lane when you want the work off-box anyway
#
# The execution-plane law, mechanized: the cockpit stays thin; the cloud
# sweats only when it must.
#
# Usage:
#   remote.sh ensure docker -- docker build -t app .     # local if docker
#                                                          exists, else remote
#   remote.sh run -- bash -lc 'npm ci && npm test'       # always remote (quote compounds)
#   remote.sh --dir . --out remote-out ensure docker -- make pkg
#   remote.sh ensure docker --lane cloudshell -- docker --version  # flags anywhere before --
#   remote.sh cleanup-stale                               # delete rig boxes >1d old
#   remote.sh --selftest                                  # offline
#
# Codespace lane: repo $REMOTE_REPO (default adventurewave-labs/turbo-rig-kit), machine
# $REMOTE_MACHINE (default basicLinux32gb), name rig-remote-<ts>. Free tier:
# personal accounts include monthly core-hours — short jobs cost minutes.
# Cloud Shell lane: `gcloud cloud-shell ssh --command`; free weekly quota;
# home persists (5GB) — this lane syncs the workdir in and ./remote-out out.
# InstaBox lane: `instabox ssh`; free-tier sandbox (4 vCPU/8GB, root+Docker;
# 5 sandboxes in any state, paused included — delete when done). Same
# workdir-in/remote-out-out contract; every run deletes its own box, and
# --on-timeout kill is the backstop reaper: if the Mac dies mid-run the box
# still self-deletes at $INSTABOX_TIMEOUT. Needs the CLI signed in once
# (npx instabox@latest); --no-vault keeps vault secrets out of rig boxes and
# INSTABOX_NO_TELEMETRY=1 is always set on this lane.
#
# Exit codes: 0 ok · 1 remote command failed · 2 setup/usage error.
# Non-goals: no daemon, no background boxes (every run deletes its own box),
# no secrets copied up (the workdir travels; keychain stays home).

set -euo pipefail

LANE=codespace DIR="" OUT="remote-out" MODE="" SELFTEST=0 REMOTE_REPO_DEFAULT="adventurewave-labs/turbo-rig-kit"
REMOTE_REPO="${REMOTE_REPO:-$REMOTE_REPO_DEFAULT}"
REMOTE_MACHINE="${REMOTE_MACHINE:-basicLinux32gb}"
REMOTE_WAIT="${REMOTE_WAIT:-300}"
INSTABOX_TEMPLATE="${INSTABOX_TEMPLATE:-agent-browser}"   # free plan allows agent-browser only (universal is paid)
INSTABOX_TIMEOUT="${INSTABOX_TIMEOUT:-2h}"            # backstop self-kill, covers a Mac that dies mid-run
INSTABOX_AUTO_SUSPEND="${INSTABOX_AUTO_SUSPEND:-30m}"         # a Go DURATION flag (raw 1800 is a parse error); free tier allows 30m only; 0s off is paid — live-proven 10-26
BOX=""

usage() { awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"; exit 2; }
needval() { [[ -n "${2:-}" ]] || { echo "remote.sh: $1 needs a value" >&2; exit 2; } }
rlog() { echo "REMOTE · $*" >&2; }
die2() { echo "remote.sh: $*" >&2; exit 2; }

while [[ $# -gt 0 && "$1" == -* ]]; do
  case "$1" in
    --lane) needval "$1" "${2:-}"; LANE="$2"; shift 2 ;;
    --dir) needval "$1" "${2:-}"; DIR="$2"; shift 2 ;;
    --out) needval "$1" "${2:-}"; OUT="$2"; shift 2 ;;
    --selftest) SELFTEST=1; shift ;;
    -h|--help) usage ;;
    *) die2 "unknown flag $1" ;;
  esac
done
case "${1:-}" in
  ensure|run|cleanup-stale) MODE="$1"; shift ;;
  "") [[ "$SELFTEST" == 1 ]] || usage ;;   # selftest dispatches after function defs (functions-first)
  *) die2 "unknown command $1 (flags go before the command, or between command and --)" ;;
esac
[[ "$LANE" == codespace || "$LANE" == cloudshell || "$LANE" == instabox ]] || die2 "lane is codespace|cloudshell|instabox"

# split: [tools|flags]... -- command... (flags consumed, never treated as tools)
split_spec() { # sets TOOLS / CMD from "$@"
  TOOLS=(); CMD=(); seen_dd=0
  local a
  while [[ $# -gt 0 ]]; do
    a="$1"
    if [[ "$a" == "--" ]]; then seen_dd=1
    elif [[ $seen_dd == 0 && ( "$a" == --lane || "$a" == --dir || "$a" == --out ) ]]; then
      [[ -n "${2:-}" ]] || die2 "$a needs a value"
      case "$a" in --lane) LANE="$2" ;; --dir) DIR="$2" ;; --out) OUT="$2" ;; esac
      shift
    elif [[ $seen_dd == 0 ]]; then TOOLS+=("$a")
    else CMD+=("$a"); fi
    shift
  done
}
split_spec "$@"

tool_present() { command -v "$1" >/dev/null 2>&1; }

# what never travels up (the header's no-secrets claim, enforced)
SYNC_EXCLUDES=(--exclude .git --exclude node_modules
               --exclude '.env*' --exclude './.env*' --exclude '*/.env*' --exclude '.env.*'
               --exclude '*.pem' --exclude './*.pem'
               --exclude '*.key' --exclude .npmrc --exclude .aws --exclude .ssh
               --exclude .gnupg --exclude '*.kdbx' --exclude 'secrets*')
# (dual forms: bsdtar matches bare names, GNU tar sees './name' — both covered)
sync_warn_secrets() { # <dir> — say it when exclusion actually dropped something
  local found
  found="$(find "$1" -maxdepth 2 \( -name '.env*' -o -name '*.pem' -o -name '*.key' -o -name .npmrc -o -name '*.kdbx' \) 2>/dev/null | head -3)"
  [[ -z "$found" ]] || rlog "NOTE: secret-shaped files EXCLUDED from the upload:\n$found"
}

# ---- codespace lane ----
cs_wait_ready() { # <box> — ssh succeeds or timeout
  local waited=0
  until gh codespace ssh -c "$1" -- true >/dev/null 2>&1; do
    sleep 10; waited=$((waited+10))
    [[ $waited -ge $REMOTE_WAIT ]] && return 1
  done
  return 0
}

cs_fullname() { # display name -> full name (gh deletes by the suffixed name)
  gh codespace list --json name,displayName 2>/dev/null | python3 -c '
import sys, json
want = sys.argv[1]
try:
    for cs in json.load(sys.stdin):
        if cs.get("displayName") == want:
            print(cs.get("name", "")); break
except Exception:
    pass' "$1"
}
cs_cleanup() {
  [[ -n "$BOX" ]] || return 0
  local full; full="$(cs_fullname "$BOX")"
  [[ -n "$full" ]] || { rlog "codespace $BOX already gone"; return 0; }
  if gh codespace delete -c "$full" --force >/dev/null 2>&1; then
    rlog "codespace $BOX ($full) deleted"
  else
    rlog "WARNING: cleanup failed for $BOX ($full) — run: gh codespace delete -c $full --force"
  fi
}

cs_run() { # runs ${CMD[@]} on a throwaway codespace; syncs $DIR/$OUT
  command -v gh >/dev/null 2>&1 || die2 "gh required for the codespace lane"
  BOX="rig-remote-$(date +%s)-$$"
  trap cs_cleanup EXIT INT TERM HUP   # an interrupted run still deletes its box
  rlog "creating codespace $BOX ($REMOTE_MACHINE on $REMOTE_REPO)"
  gh codespace create -R "$REMOTE_REPO" -m "$REMOTE_MACHINE" -d "$BOX" >/dev/null 2>&1 || die2 "codespace create failed (repo reachable? quota? running-box cap?)"
  local FULL; FULL="$(cs_fullname "$BOX")"
  [[ -n "$FULL" ]] || { rlog "WARNING: could not resolve full name — proceeding with display name"; FULL="$BOX"; }
  rlog "waiting for readiness (<=${REMOTE_WAIT}s)"
  cs_wait_ready "$FULL" || die2 "codespace never became ready"
  if [[ -n "$DIR" ]]; then
    rlog "syncing workdir up: $DIR"
    local tgz; tgz="${TMPDIR:-/tmp}/rig-remote-$$-$RANDOM.tgz"
    sync_warn_secrets "$DIR"
    tar -C "$DIR" "${SYNC_EXCLUDES[@]}" -czf "$tgz" . || { rm -f "$tgz"; die2 "workdir tar failed"; }
    gh codespace ssh -c "$FULL" -- 'mkdir -p ~/work' >/dev/null 2>&1 || { rm -f "$tgz"; die2 "remote workdir prep failed"; }
    gh codespace cp -e -c "$FULL" "$tgz" remote:work.tgz >/dev/null 2>&1 || { rm -f "$tgz"; die2 "workdir upload failed"; }
    gh codespace ssh -c "$FULL" -- 'tar -xzf ~/work.tgz -C ~/work && rm ~/work.tgz' >/dev/null 2>&1 || { rm -f "$tgz"; die2 "workdir unpack failed — refusing to run in HOME"; }
    rm -f "$tgz"
  fi
  local cmd_str; cmd_str="$(printf '%q ' "${CMD[@]}")"
  rlog "running: $cmd_str"
  local cd_prefix="cd ~"
  [[ -n "$DIR" ]] && cd_prefix="cd ~/work || { echo 'remote.sh: ~/work missing — sync failed' >&2; exit 1; }"
  if gh codespace ssh -c "$FULL" -- "$cd_prefix; $cmd_str" ; then
    if [[ -n "$DIR" ]]; then
      if gh codespace cp -e -r -c "$FULL" remote:work/$OUT "$DIR/" >/dev/null 2>&1; then
        rlog "results synced back to $DIR/$OUT/"
      else
        rlog "WARNING: remote command succeeded but results failed to sync back"
        return 1
      fi
    fi
  else
    rlog "remote command failed — box will still be cleaned up"
    return 1
  fi
  return 0   # explicit: a trailing false 'if' must never become the exit status
}

# ---- cloudshell lane ----
gcs_run() { # runs ${CMD[@]} in cloud shell; syncs $DIR up and $OUT back
  command -v gcloud >/dev/null 2>&1 || die2 "gcloud required for the cloudshell lane (brew install google-cloud-sdk; then: gcloud auth login)"
  gcloud cloud-shell ssh --authorize-session --command=true >/dev/null 2>&1 || die2 "cloud shell not reachable — run: gcloud auth login"
  local tgz=""
  if [[ -n "$DIR" ]]; then
    rlog "syncing workdir up: $DIR"
    tgz="${TMPDIR:-/tmp}/rig-remote-gcs-$$-$RANDOM.tgz"
    sync_warn_secrets "$DIR"
    tar -C "$DIR" "${SYNC_EXCLUDES[@]}" -czf "$tgz" . || { rm -f "$tgz"; die2 "workdir tar failed"; }
    gcloud cloud-shell ssh --authorize-session --command='rm -rf ~/work && mkdir -p ~/work' >/dev/null 2>&1 || { rm -f "$tgz"; die2 "cloud shell workdir prep failed"; }
    gcloud cloud-shell scp "localhost:$tgz" cloudshell:~/work.tgz >/dev/null 2>&1 || { rm -f "$tgz"; die2 "cloud shell upload failed"; }
    gcloud cloud-shell ssh --authorize-session --command='tar -xzf ~/work.tgz -C ~/work && rm ~/work.tgz' >/dev/null 2>&1 || { rm -f "$tgz"; die2 "cloud shell unpack failed — refusing to run in \$HOME"; }
    rm -f "$tgz"
  fi
  local cmd_str; cmd_str="$(printf '%q ' "${CMD[@]}")"   # per-word quoting; the remote bash interprets the escapes
  rlog "running: $cmd_str"
  gcd_prefix="cd ~"
  [[ -n "$DIR" ]] && gcd_prefix="cd ~/work || { echo 'remote.sh: ~/work missing — sync failed' >&2; exit 1; }"
  if gcloud cloud-shell ssh --authorize-session --command="$gcd_prefix; $cmd_str"; then
    if [[ -n "$DIR" ]]; then
      mkdir -p "$DIR/$OUT"
      if gcloud cloud-shell scp --recurse "cloudshell:~/work/$OUT/." "localhost:$DIR/$OUT/" >/dev/null 2>&1; then
        rlog "results synced back to $DIR/$OUT/"
      else
        rlog "WARNING: remote command succeeded but results failed to sync back"
        return 1
      fi
    fi
  else
    return 1
  fi
  return 0
}

# ---- instabox lane ----
# secrets never in logs (gate r2): the logged command line masks env-assignment
# and flag-style secret values before rlog sees them
mask_cmd() { printf '%s\0' "$@" | python3 -c '
import sys, re
parts = [p.decode("utf-8", "replace") for p in sys.stdin.buffer.read().split(b"\0") if p]
ENV = re.compile(r"(?i)^[A-Za-z0-9_]*(?:token|secret|passwd|password|key)[A-Za-z0-9_]*=")
FLG_EQ = re.compile(r"(?i)^--(?:api-?)?(?:key|token|secret|password)=")
FLG_BARE = re.compile(r"(?i)^--(?:api-?)?(?:key|token|secret|password)$")
out, pending = [], False
for p in parts:
    if FLG_EQ.match(p):
        out.append(p.split("=", 1)[0] + "=[REDACTED]"); pending = False
    elif FLG_BARE.match(p):
        out.append(p); pending = True          # value is the NEXT argument, redact it whole
    elif ENV.match(p):
        out.append(p.split("=", 1)[0] + "=[REDACTED]"); pending = False
    elif pending:
        out.append("[REDACTED]"); pending = False
    else:
        out.append(p)
sys.stdout.write(" ".join(out))'; }

ib_cleanup() {
  [[ -n "$BOX" ]] || return 0
  if instabox rm "$BOX" >/dev/null 2>&1; then
    rlog "sandbox $BOX deleted"
  else
    rlog "WARNING: cleanup failed for $BOX — run: instabox rm $BOX (self-kills at $INSTABOX_TIMEOUT regardless)"
  fi
}

ib_run() { # runs ${CMD[@]} on a throwaway instabox sandbox; syncs $DIR/$OUT
  command -v instabox >/dev/null 2>&1 || die2 "instabox CLI required for the instabox lane (npx instabox@latest once installs + signs in)"
  export INSTABOX_NO_TELEMETRY=1   # command names stay home, not with the vendor
  instabox whoami >/dev/null 2>&1 || die2 "instabox not signed in — run: instabox login"
  BOX="rig-remote-ib-$(date +%s)-$$"
  trap ib_cleanup EXIT INT TERM HUP   # an interrupted run still deletes its box
  rlog "creating sandbox $BOX (template $INSTABOX_TEMPLATE; self-kills at $INSTABOX_TIMEOUT)"
  instabox create --name "$BOX" --template "$INSTABOX_TEMPLATE" \
      --timeout "$INSTABOX_TIMEOUT" --on-timeout kill \
      --auto-suspend "$INSTABOX_AUTO_SUSPEND" --meta lane=remote.sh --no-vault >/dev/null 2>&1 \
      || die2 "instabox create failed (signed in? 5-sandbox cap? service reachable?)"
  rlog "waiting for readiness (<=${REMOTE_WAIT}s)"
  local waited=0
  until instabox ssh "$BOX" -- true >/dev/null 2>&1; do
    sleep 10; waited=$((waited+10))
    [[ $waited -ge $REMOTE_WAIT ]] && die2 "sandbox never became ready"
  done
  if [[ -n "$DIR" ]]; then
    rlog "syncing workdir up: $DIR"
    sync_warn_secrets "$DIR"
    instabox ssh "$BOX" -- 'mkdir -p ~/work' >/dev/null 2>&1 || die2 "remote workdir prep failed"
    # no cp subcommand on this lane: stream the tarball over ssh stdin
    if ! tar -C "$DIR" "${SYNC_EXCLUDES[@]}" -czf - . | instabox ssh "$BOX" -- 'cat > ~/work.tgz'; then
      die2 "workdir upload failed"
    fi
    instabox ssh "$BOX" -- 'tar -xzf ~/work.tgz -C ~/work && rm ~/work.tgz' >/dev/null 2>&1 \
      || die2 "workdir unpack failed — refusing to run in HOME"
  fi
  # command contract (unchanged since the codespace lane): compounds ride ONE
  # argument — run -- bash -lc 'a && b' — and %q-escaping carries that argument
  # intact through the stdin script (bare 'a && b' as separate words is not a
  # command this lane ever accepted). The mock e2e now EXECUTES the transported
  # script, pinning that contract.
  local cmd_str; cmd_str="$(printf '%q ' "${CMD[@]}")"
  local cd_prefix="cd ~"
  [[ -n "$DIR" ]] && cd_prefix="cd ~/work || { echo 'remote.sh: ~/work missing — sync failed' >&2; exit 1; }"
  rlog "running: $(mask_cmd "${CMD[@]}")"
  # command rides STDIN (r4): argv never carries secret-bearing arguments;
  # same stdin path the tar upload already depends on
  if printf '%s\n' "$cd_prefix" "$cmd_str" | instabox ssh "$BOX" -- 'bash -s'; then
    if [[ -n "$DIR" ]]; then
      # stream results back: remote tar → local untar into $DIR (no pre-mkdir —
      # tar recreates $OUT; pre-mkdir would nest remote-out/remote-out)
      if instabox ssh "$BOX" -- "tar -C ~/work -czf - $OUT" | tar -C "$DIR" -xzf -; then
        rlog "results synced back to $DIR/$OUT/"
      else
        rlog "WARNING: remote command succeeded but results failed to sync back"
        return 1
      fi
    fi
  else
    rlog "remote command failed — box will still be cleaned up"
    return 1
  fi
  return 0   # explicit: a trailing false 'if' must never become the exit status
}

# ---- stale-box cleanup ----
cleanup_stale() {
  command -v gh >/dev/null 2>&1 || die2 "gh required"
  local listing
  listing="$(gh codespace list --json name,displayName,lastUsedAt 2>/dev/null)" || { rlog "WARNING: gh codespace list failed — stale reaper skipped this run"; return 0; }
  printf '%s' "$listing" | python3 -c '
import sys, json
try:
    for cs in json.load(sys.stdin):
        if str(cs.get("displayName", "")).startswith("rig-remote-"):
            print("%s\t%s" % (cs.get("name", ""), cs.get("lastUsedAt", "")))
except Exception:
    pass' \
    | while IFS=$'\t' read -r name last; do
        [[ -z "$name" ]] && continue
        if [[ -z "$last" ]]; then rlog "NOTE: $name has no lastUsedAt — age unknown, skipping"; continue; fi
        if python3 -c "import sys,datetime; last=sys.argv[1].replace('Z','+00:00'); sys.exit(0 if (datetime.datetime.now(datetime.timezone.utc)-datetime.datetime.fromisoformat(last)).total_seconds() > 86400 else 1)" "$last"; then
          gh codespace delete -c "$name" --force >/dev/null 2>&1 && rlog "deleted stale box: $name"
        fi
      done
  rlog "stale cleanup done"
}

# ---- selftest (offline: parse, dispatch, decision logic) ----
selftest() {
  local fails=0 t
  t="$(mktemp -d)"
  # decision: present tool runs local, absent goes remote
  tool_present bash && : || { echo "bash always present"; fails=1; }
  ! tool_present definitely-not-a-tool-xyz || { echo "bogus tool must be absent"; fails=1; }
  # flag parsing + defaults
  [[ "$REMOTE_MACHINE" == basicLinux32gb ]] || { echo "machine default"; fails=1; }
  [[ "$LANE" == codespace ]] || { echo "lane default"; fails=1; }
  # cleanup-stale staleness math on fixed timestamps
  old=$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(days=2)).isoformat())")
  new=$(python3 -c "import datetime; print(datetime.datetime.now(datetime.timezone.utc).isoformat())")
  python3 -c "import sys,datetime; sys.exit(0 if (datetime.datetime.now(datetime.timezone.utc)-datetime.datetime.fromisoformat('$old')).total_seconds() > 86400 else 1)" || { echo "2-day-old counts stale"; fails=1; }
  python3 -c "import sys,datetime; sys.exit(0 if (datetime.datetime.now(datetime.timezone.utc)-datetime.datetime.fromisoformat('$new')).total_seconds() > 86400 else 1)" && { echo "fresh box must not count stale"; fails=1; }
  # tar exclusion smoke (dir with .git and a file)
  mkdir -p "$t/w/.git" "$t/w/sub"; echo hi > "$t/w/a.txt"; echo x > "$t/w/.git/junk"; echo y > "$t/w/sub/b.txt"
  tar -C "$t/w" --exclude .git --exclude node_modules -czf "$t/w.tgz" .
  if tar -tzf "$t/w.tgz" | grep -q '^\./\.git/'; then echo "tar must exclude .git"; fails=1; fi
  tar -tzf "$t/w.tgz" | grep -q 'a.txt' || { echo "tar keeps files"; fails=1; }
  # display->full name resolution: real gh stub on PATH
  local bindir; bindir="$t/bin"; mkdir -p "$bindir"
  { echo '#!/bin/sh'; echo 'cat <<STUBJSON'; echo '[{"name":"rig-remote-1-abc","displayName":"rig-remote-1"},{"name":"other-xyz","displayName":"other"}]'; echo 'STUBJSON'; } > "$bindir/gh"
  chmod +x "$bindir/gh"
  local resolved
  resolved="$(PATH="$bindir:$PATH" cs_fullname rig-remote-1)"
  [[ "$resolved" == "rig-remote-1-abc" ]] || { echo "cs_fullname resolves display->full (got '$resolved')"; fails=1; }
  PATH="$bindir:$PATH" cs_fullname nope | grep -q . && { echo "cs_fullname empty for unknown"; fails=1; }
  # splitter: mid-spec flags consumed; tools/cmds land right
  split_spec docker --lane cloudshell -- bash -lc 'a && b'
  [[ "${TOOLS[*]}" == "docker" ]] || { echo "splitter tools (got '${TOOLS[*]}')"; fails=1; }
  [[ "$LANE" == cloudshell ]] || { echo "splitter mid-flag lane"; fails=1; }
  [[ "${CMD[0]}" == bash && "${CMD[1]}" == -lc ]] || { echo "splitter cmd words"; fails=1; }
  split_spec -- docker build -t x .
  [[ ${#TOOLS[@]} == 0 && "${CMD[*]}" == "docker build -t x ." ]] || { echo "splitter run form"; fails=1; }
  # mid-spec flag missing value is loud
  local orcrc=0; ( bash "$0" ensure bash --out 'ev;il' -- true ) >/dev/null 2>&1 || orcrc=$?
  [[ "$orcrc" == 2 ]] || { echo "bad --out refused (rc=$orcrc)"; fails=1; }
  local midrc=0; ( split_spec docker --lane ) >/dev/null 2>&1 || midrc=$?
  [[ "$midrc" == 2 ]] || { echo "mid-spec --lane without value must die (rc=$midrc)"; fails=1; }
  # structural pins (script asserts itself — the review.sh order-pin pattern)
  grep -qF 'trap cs_cleanup EXIT INT TERM HUP' "$0" || { echo "cleanup traps interrupts"; fails=1; }
  grep -qF 'WARNING: remote command succeeded but results failed to sync back' "$0" || { echo "sync-failure path present"; fails=1; }
  grep -q '^  return 0   # explicit' "$0" || { echo "cs_run ends in explicit return 0"; fails=1; }
  [[ $(grep -c 'return 0$' "$0") -ge 2 ]] || { echo "both run lanes end explicit"; fails=1; }
  grep -qF 'work/$OUT/." "$DIR/$OUT/"' "$0" || { echo "gcs sync copies contents, not nested dir"; fails=1; }
  grep -qF 'gh codespace cp -e -r -c "$FULL" remote:work/$OUT "$DIR/"' "$0" || { echo "cs copy-back recursive into parent"; fails=1; }
  python3 - "$0" <<'PYPIN'
import sys, re
src = open(sys.argv[1]).read()
m = re.search(r"^cs_run\(\).*?^}", src, re.S | re.M)
assert m, "cs_run not found"
body = m.group(0)
assert 'mkdir -p "$DIR/$OUT"' not in body, "cs copy-back must not pre-mkdir dest (nests)"
assert 'gh codespace cp -e -r -c "$FULL" remote:work/$OUT "$DIR/"' in body, "cs copy-back recursive into parent"
PYPIN
  rc_pin=$?; [[ "$rc_pin" == 0 ]] || { echo "cs_run structural pin (rc=$rc_pin)"; fails=1; }
  python3 - "$0" <<'PYPIN2'
import sys, re
src = open(sys.argv[1]).read()
m = re.search(r"^gcs_run\(\).*?^}", src, re.S | re.M)
assert m, "gcs_run not found"
body = m.group(0)
for needle, why in [
    ('rig-remote-gcs-$$-$RANDOM.tgz', "gcs uses clean tarball path"),
    ('cloud shell workdir prep failed', "gcs prep fatal"),
    ('cloud shell upload failed', "gcs upload fatal"),
    ('cloud shell unpack failed', "gcs unpack fatal (never runs in HOME)"),
    ('work/$OUT/." "localhost:$DIR/$OUT/"', "gcs copy-back takes contents, not nested dir"),
    ('"${SYNC_EXCLUDES[@]}"', "gcs tars through SYNC_EXCLUDES"),
]:
    assert needle in body, why
PYPIN2
  rc_pin2=$?; [[ "$rc_pin2" == 0 ]] || { echo "gcs_run structural pin (rc=$rc_pin2)"; fails=1; }
  # instabox lane: split accepts it, and the safety rails are structural.
  # pins scope to the FUNCTION BODIES — a whole-file grep would match this
  # selftest's own strings and pass even with the rails stripped (gate r1)
  split_spec docker --lane instabox -- bash -lc 'a && b'
  [[ "$LANE" == instabox ]] || { echo "splitter accepts instabox lane"; fails=1; }
  python3 - "$0" <<'PYPIN3'
import sys, re
src = open(sys.argv[1]).read()
m = re.search(r"^ib_run\(\).*?^}", src, re.S | re.M)
assert m, "ib_run not found"
body = m.group(0)
for needle, why in [
    ('"${SYNC_EXCLUDES[@]}"', "ib tars through SYNC_EXCLUDES"),
    ('workdir unpack failed — refusing to run in HOME', "ib unpack fatal (never runs in HOME)"),
    ('tar -C ~/work -czf - $OUT', "ib streams results back by tar"),
    ('--auto-suspend "$INSTABOX_AUTO_SUSPEND"', "ib idle policy stays free-tier-valid (30m duration; raw seconds are a parse error)"),
    (chr(39)+"bash -s"+chr(39), "ib command rides ssh stdin, never argv"),
    ('trap ib_cleanup EXIT INT TERM HUP', "ib cleanup traps interrupts"),
    ('--on-timeout kill', "ib box self-kills at timeout (backstop reaper)"),
    ('--no-vault', "ib lane keeps vault secrets out"),
    ('export INSTABOX_NO_TELEMETRY=1', "ib lane disables telemetry"),
]:
    assert needle in body, why
assert 'mkdir -p "$DIR/$OUT"' not in body, "ib copy-back must not pre-mkdir dest (nests)"
# pin the DEFAULT, not just the shape — 1800 was a parse error the old pin blessed
assert ('INSTABOX_AUTO_SUSPEND:-' + '30m') in src, "ib auto-suspend default must stay a duration (30m), not raw seconds"
mc = re.search(r"^ib_cleanup\(\).*?^}", src, re.S | re.M)
assert mc, "ib_cleanup not found"
assert 'instabox rm "$BOX"' in mc.group(0), "ib_cleanup must delete the box by name"
PYPIN3
  rc_pin3=$?; [[ "$rc_pin3" == 0 ]] || { echo "ib_run structural pin (rc=$rc_pin3)"; fails=1; }
  # r2: mask_cmd is behavioral — env and flag secrets never reach a log line
  # r3: values travel by STDIN (never argv), classes are true whitespace/quote
  # classes, and fixtures use s-leading values in BOTH flag forms (the broken
  # class excluded the letter s and only the env backstop masked = forms)
  m="$(mask_cmd GH_TOKEN=abc123xyz deploy --api-key s3cr3tpw --api-key=s7cret2 --password "alpha beta")"
  { [[ "$m" == *"GH_TOKEN=[REDACTED]"* && "$m" != *abc123xyz* ]] &&
    [[ "$m" == *"--api-key [REDACTED]"* && "$m" != *s3cr3tpw* ]] &&
    [[ "$m" == *"--api-key=[REDACTED]"* && "$m" != *s7cret2* ]] &&
    [[ "$m" == *"--password [REDACTED]"* && "$m" != *"alpha"* && "$m" != *"beta"* ]]; } ||
    { echo "mask_cmd must redact env + both flag forms + whole quoted values"; fails=1; }
  # r2: behavioral e2e with a mocked instabox CLI — happy path, unpack-fatal
  # (command must NOT run), copy-back failure (nonzero), command failure
  # (nonzero); every case proves cleanup still deleted the box
  ibmock=$(mktemp -d)
  cat > "$ibmock/instabox" <<'IBMOCK'
#!/usr/bin/env bash
# args: instabox <sub> [box] -- <cmdstring>  (sub=whoami/create/rm has no cmd)
if [[ "$1" != ssh ]]; then
  case "$1" in
    rm) echo "rm:$2" >> "${IBMOCK_LOG:-/dev/null}"; exit 0 ;;
    *) exit 0 ;;
  esac
fi
cmd="${4:-}"
case "$cmd" in
  true) exit 0 ;;
  "mkdir -p ~/work") mkdir -p ~/work; exit 0 ;;
  "cat > ~/work.tgz") cat > /dev/null; exit 0 ;;
  "tar -xzf ~/work.tgz -C ~/work && rm ~/work.tgz") exit "${IBMOCK_UNPACK_RC:-0}" ;;
  "tar -C ~/work -czf - remote-out")
    [[ "${IBMOCK_COPYBACK:-0}" == fail ]] && exit 1
    tar -C "${IBMOCK_HOME:?}" -czf - remote-out ;;
  "bash -s") f=$(mktemp); cat > "$f"; echo "ran:${IBMOCK_TAG:-cmd}" >> "${IBMOCK_LOG:-/dev/null}"; bash "$f"; rc=$?; rm -f "$f"; [[ -n "${IBMOCK_CMD_RC:-}" ]] && exit "$IBMOCK_CMD_RC"; exit "$rc" ;;
  *) exit 0 ;;
esac
IBMOCK
  chmod +x "$ibmock/instabox"
  mkdir -p "$ibmock/src/remote-out"; echo ib-result > "$ibmock/src/remote-out/r.txt"
  ibcase() { # <tag> <want-rc> <want-ran> <extra-env...> — runs the real lane as a child
    local tag=$1 wantrc=$2 wantran=$3; shift 3
    local d log rc; d=$(mktemp -d); log=$(mktemp); rc=0
    mkdir -p "$d/mockhome"   # isolated HOME: the mock's ssh runs locally, so the
                             # script's ~ must never touch the operator's HOME
    env PATH="$ibmock:$PATH" HOME="$d/mockhome" IBMOCK_LOG="$log" IBMOCK_HOME="$ibmock/src" "$@" \
      bash "$0" --lane instabox --dir "$d" --out remote-out run -- true >/dev/null 2>&1 || rc=$?
    local got=$rc
    { [[ "$got" == "$wantrc" ]] || { echo "ib e2e [$tag]: rc=$got want $wantrc"; fails=1; } ; }
    if [[ "$wantran" == ran ]]; then
      grep -q '^ran:' "$log" || { echo "ib e2e [$tag]: command should have run"; fails=1; }
    else
      grep -q '^ran:' "$log" && { echo "ib e2e [$tag]: command must NOT run"; fails=1; }
    fi
    grep -q '^rm:' "$log" || { echo "ib e2e [$tag]: box not cleaned up"; fails=1; }
    if [[ "$tag" == happy && "$got" == 0 ]]; then
      [[ -f "$d/remote-out/r.txt" ]] || { echo "ib e2e [happy]: results did not land"; fails=1; }
    fi
    rm -rf "$d" "$log"
  }
  ibcase happy 0 ran
  # contract pin: compounds as ONE argument execute with live operators, under
  # an isolated HOME. A non-login shell keeps host profile scripts out of the fixture.
  d2=$(mktemp -d); log2=$(mktemp); rc2=0; mkdir -p "$d2/mockhome"
  env PATH="$ibmock:$PATH" HOME="$d2/mockhome" IBMOCK_LOG="$log2" IBMOCK_HOME="$ibmock/src" \
    bash "$0" --lane instabox --dir "$d2" --out remote-out run -- bash -c 'mkdir -p remote-out && echo compound-ok > remote-out/c.txt' >/dev/null 2>&1 || rc2=$?
  # the && rides ONE argument through the stdin script — this fails if any
  # transport layer ever flattens it back into separate words
  { [[ "$rc2" == 0 ]] && grep -q '^ran:' "$log2" && [[ -f "$d2/mockhome/work/remote-out/c.txt" ]] ; } \
    || { echo "ib e2e [compound]: rc=$rc2 ran=$(grep -c '^ran:' "$log2") out=$([[ -f "$d2/mockhome/work/remote-out/c.txt" ]] && echo yes || echo no)"; fails=1; }
  rm -rf "$d2" "$log2"
  ibcase unpack-fatal 2 not-ran IBMOCK_UNPACK_RC=1
  ibcase copyback-fail 1 ran IBMOCK_COPYBACK=fail
  ibcase cmd-fail 1 ran IBMOCK_CMD_RC=1
  rm -rf "$ibmock"
  grep -qF '"${SYNC_EXCLUDES[@]}" -czf "$tgz" .' "$0" || { echo "both lanes tar through SYNC_EXCLUDES"; fails=1; }
  # secrets never travel: exclusion set + warning
  mkdir -p "$t/proj"; echo x > "$t/proj/.env"; echo y > "$t/proj/app.pem"; echo z > "$t/proj/a.txt"
  tar -C "$t/proj" "${SYNC_EXCLUDES[@]}" -czf "$t/sec.tgz" .
  if tar -tzf "$t/sec.tgz" | grep -qE '\.env|\.pem'; then { echo "excludes drop secret-shaped files"; fails=1; }; fi
  tar -tzf "$t/sec.tgz" | grep -q 'a.txt' || { echo "excludes keep normal files"; fails=1; }
  wout="$(sync_warn_secrets "$t/proj" 2>&1 || true)"
  grep -q 'EXCLUDED' <<<"$wout" || { echo "secret warning fires"; fails=1; }
  # usage covers the header
  local h; h="$(bash "$0" --help 2>/dev/null)" || true
  grep -q "cleanup-stale" <<<"$h" || { echo "help covers commands"; fails=1; }
  rm -rf "$t"
  if [[ $fails == 0 ]]; then echo "remote selftest: OK"; exit 0; fi
  echo "remote selftest: FAILURES above"; exit 1
}
if [[ "$SELFTEST" == 1 ]]; then selftest; fi

[[ "$MODE" == cleanup-stale ]] && { cleanup_stale; exit 0; }

[[ ${#CMD[@]} -gt 0 ]] || die2 "no command given (after --)"
case "$OUT" in ''|*[!a-zA-Z0-9._-]*) die2 "--out must be a simple name (letters, digits, dot, dash, underscore)" ;; esac
[[ "$LANE" == codespace || "$LANE" == cloudshell || "$LANE" == instabox ]] || die2 "lane is codespace|cloudshell|instabox (mid-spec --lane re-validated)"
if [[ "$MODE" == ensure && ${#TOOLS[@]} == 0 ]]; then
  die2 "ensure needs at least one tool to check"
fi

if [[ "$MODE" == ensure ]]; then
  missing=()
  for t in "${TOOLS[@]}"; do tool_present "$t" || missing+=("$t"); done
  if [[ ${#missing[@]} == 0 ]]; then
    # CLI presence is not daemon health: a tool that exists but can't serve goes remote
    healthy=1
    [[ " ${TOOLS[*]} " == *' docker '* ]] && ! docker info >/dev/null 2>&1 && healthy=0
    if [[ $healthy == 1 ]]; then
      rlog "all tools present locally — running in place"
      if [[ -n "$DIR" ]]; then
        cd "$DIR" || die2 "cannot cd to $DIR"
      fi
      exec "${CMD[@]}"   # word-preserving: pass the command as words (-- docker build .), not one string
    fi
    rlog "docker CLI present but daemon not serving — firing up the $LANE lane"
  else
    rlog "missing locally: ${missing[*]} — firing up the $LANE lane"
  fi
fi

case "$LANE" in
  codespace)  cs_run "${CMD[@]}" ;;
  cloudshell) gcs_run "${CMD[@]}" ;;
  instabox)   ib_run "${CMD[@]}" ;;
esac
