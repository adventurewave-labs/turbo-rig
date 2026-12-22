#!/usr/bin/env bash
# turbo-rig secrets — encrypted at rest on every platform, zero mandatory deps.
#
# Why not hashes: hashes are one-way. Secrets the rig must USE (API keys,
# tokens) must be recoverable, so they get ENCRYPTED storage. (Hashing is for
# verifying things at login, not storing usable credentials.)
#
# Backends, auto-detected in order (first available wins):
#   keychain  — macOS, built-in `security` CLI. Zero install.
#   libsecret — Linux desktops (GNOME Keyring/KWallet) via `secret-tool`.
#   age       — anywhere with the single static `age` binary (recommended on
#               headless servers/VPS: `apt install age` / `brew install age`).
#               Key file ~/.config/rig/secret.key (chmod 600); secrets stored
#               per-name, encrypted to its public key.
#   file      — legacy read/removal only. New writes require encrypted storage.
#
# Containers/CI: if the value already exists as an env var, scripts should
# just use it — `secret.sh` is for the persistent-plane case. In Codespaces,
# prefer GitHub Codespace Secrets (arrive as env vars; nothing stored).
#
# Usage:
#   scripts/secret.sh set NAME    # value via hidden prompt or stdin
#   scripts/secret.sh get NAME    # prints value
#   scripts/secret.sh rm NAME
#   scripts/secret.sh list        # names only, never values
#   scripts/secret.sh backend     # active backend
#   scripts/secret.sh --selftest  # round-trip + name-validation check (exit 0/3)
#
# Sourceable: `. secret.sh` exposes rig_secret_get / rig_secret_set.
set -uo pipefail
SVC="turbo-rig"
CFG="$HOME/.config/rig"
AGE_DIR="$CFG/secrets.d"
AGE_KEY="$CFG/secret.key"
AGE_PUB="$CFG/secret.pub"
FILE_STORE="$CFG/secrets.env"
# names-only index (not secret) — Apple's dump-keychain format isn't stably
# parseable, so keychain/libsecret `list` reads this instead. age/file list natively.
INDEX="$CFG/secret-names.txt"

_backend() {
  if [[ "$(uname)" == "Darwin" ]] && command -v security >/dev/null 2>&1; then echo "keychain"
  elif command -v secret-tool >/dev/null 2>&1 && \
       (command -v gnome-keyring-daemon >/dev/null 2>&1 || command -v kwalletd5 >/dev/null 2>&1 || \
        [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]); then echo "libsecret"
  elif command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then echo "age"
  else echo "file"; fi
}

_warn_file() {
  echo "No encrypted secret store available. Refusing to persist a secret." >&2
  echo "  macOS: Keychain is built in ('security').  Linux desktop: install secret-tool (libsecret)." >&2
  echo "  Headless server: install age ('apt install age' — one static binary) for an encrypted store." >&2
  echo "  Codespaces/CI: use GitHub environment secrets (env vars) — nothing to store here." >&2
}

_age_ensure() {
  [ -f "$AGE_KEY" ] && return 0
  mkdir -p "$CFG" "$AGE_DIR" && chmod 700 "$CFG" "$AGE_DIR" 2>/dev/null
  age-keygen -o "$AGE_KEY" 2>/dev/null && chmod 600 "$AGE_KEY"
  age-keygen -y "$AGE_KEY" > "$AGE_PUB" 2>/dev/null
  [ -s "$AGE_PUB" ]
}

_index_add() { touch "$INDEX"; chmod 600 "$INDEX"; grep -qxF -- "$1" "$INDEX" || printf '%s\n' "$1" >> "$INDEX"; }
# fixed-string deletes (grep -vxF / awk prefix) — the name is operator data and
# `.` is a regex metacharacter, so sed addresses would over-match. `--` guards
# option injection. Tmp files are mktemp-UNIQUE and 0600: no stale-file mv, no
# world-readable moment, and a creation failure aborts before any filter runs.
# rc mapping (gate r13): grep 0/1 = fine (1 = legitimately empty result — with a
# fresh mktemp file, redirection failure is no longer confusable with rc 1);
# anything else discards the tmp and leaves the store intact, rc propagated.
_index_del() {
  [ -f "$INDEX" ] || return 0
  TMP="$(mktemp "${INDEX}.XXXXXX")" || return 1
  # open the sink FIRST (a noclobber/permission failure here must not be
  # mistaken for grep's legitimate rc 1 "no lines selected" — gate r4 canonical)
  { exec 9>"$TMP"; } 2>/dev/null || { rm -f "$TMP"; return 1; }
  grep -vxF -- "$1" "$INDEX" >&9 2>/dev/null; RC=$?
  exec 9>&-
  if [ "$RC" -le 1 ]; then mv "$TMP" "$INDEX" || { rm -f "$TMP"; return 1; }
  else rm -f "$TMP"; return 1; fi
}
_file_del() {
  [ -f "$FILE_STORE" ] || return 0
  TMP="$(mktemp "${FILE_STORE}.XXXXXX")" || return 1
  { exec 9>"$TMP"; } 2>/dev/null || { rm -f "$TMP"; return 1; }
  awk -v n="$1" 'index($0, n "=") != 1' "$FILE_STORE" >&9 2>/dev/null || { exec 9>&-; rm -f "$TMP"; return 1; }
  exec 9>&-
  mv "$TMP" "$FILE_STORE" || { rm -f "$TMP"; return 1; }
}

# Names are operator-supplied and interpolate into paths and command streams —
# restrict to a safe charset (path traversal, quoting breakout, and OPTION
# INJECTION via leading hyphens are all rejected). Validated INSIDE _set/_get/_rm
# so the sourceable rig_secret_* API can't bypass it.
_name_ok() { case "$1" in ''|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac; return 0; }

_set() { # NAME VALUE
  _name_ok "$1" || { echo "invalid name '$1' (allowed: A-Za-z0-9._-)" >&2; return 2; }
  [ -n "$2" ] || { echo "empty value rejected (read-back proof can't distinguish a failed lookup)" >&2; return 1; }
  case "$(_backend)" in
    keychain)  # Value rides stdin via `security -i` command mode — never argv
               # (invariant). Empirically (selftest-driven): the -w prompt path
               # truncates at 128 chars; security -i's tokenizer drops '\'
               # silently and breaks on ''' — so values containing newline, ',
               # or \ are REJECTED up front (byte-compare read-back would catch
               # the corruption anyway; failing early is the honest error).
               # security -i exits 1 even on success, and existence alone can't
               # prove a failed -U update — the proof is the read-back compare.
               case "$2" in *$'\n'*|*$'\r'*|*"'"*|*'\'*) echo "keychain backend: values with newline, quote, or backslash unsupported (security -i tokenizer)" >&2; return 1 ;; esac
               printf "add-generic-password -U -s %s -a '%s' -w '%s'\nquit\n" "$SVC" "$1" "$2" | security -i >/dev/null 2>&1
               [ "$(security find-generic-password -s "$SVC" -a "$1" -w 2>/dev/null)" = "$2" ] || { echo "keychain set failed (read-back mismatch)" >&2; return 1; }
               _index_add "$1" ;;
    libsecret) printf '%s' "$2" | secret-tool store --label="turbo-rig $1" service "$SVC" name "$1" && _index_add "$1" ;;
    age)       _age_ensure || { echo "age key setup failed" >&2; return 1; }
               printf '%s' "$2" | age -r "$(cat "$AGE_PUB")" > "$AGE_DIR/$1.age" ;;
    file)      _warn_file; return 1 ;;
  esac
}

_get() { # NAME
  _name_ok "$1" || return 2
  case "$(_backend)" in
    keychain)  security find-generic-password -s "$SVC" -a "$1" -w 2>/dev/null ;;
    libsecret) secret-tool lookup service "$SVC" name "$1" 2>/dev/null ;;
    age)       [ -f "$AGE_DIR/$1.age" ] && age -d -i "$AGE_KEY" "$AGE_DIR/$1.age" 2>/dev/null ;;
    file)      OUT="$(awk -v n="$1" 'index($0, n "=") == 1 { print substr($0, length(n) + 2); exit }' "$FILE_STORE" 2>/dev/null)"; [ -n "$OUT" ] || return 1; printf '%s\n' "$OUT" ;;  # absence = rc 1 (contract held by every backend)
  esac
}

_rm() { # NAME
  _name_ok "$1" || return 2
  case "$(_backend)" in
    keychain)  security delete-generic-password -s "$SVC" -a "$1" >/dev/null 2>&1 || return 1; _index_del "$1" ;;
    libsecret) secret-tool clear service "$SVC" name "$1" >/dev/null 2>&1 || return 1; _index_del "$1" ;;
    age)       rm -f "$AGE_DIR/$1.age" ;;
    file)      _file_del "$1" ;;
  esac
}

_list() {
  case "$(_backend)" in
    keychain|libsecret) [ -f "$INDEX" ] && cat "$INDEX" ;;
    age)       [ -d "$AGE_DIR" ] && ls "$AGE_DIR" 2>/dev/null | sed 's/\.age$//' ;;
    file)      [ -f "$FILE_STORE" ] && sed 's/=.*//' "$FILE_STORE" ;;
  esac
}

# sourceable helpers
rig_secret_get() { _get "$1"; }
rig_secret_set() { _set "$1" "$2"; }

case "${1:-help}" in
  --selftest)
    if [[ $(_backend) == file ]]; then
      scratch=$(mktemp -d) || exit 3
      reason=$(printf 'fixture' | HOME="$scratch" "$0" set TEST 2>&1)
      if [[ $? -ne 1 || "$reason" != *"Refusing to persist a secret"* || -n "$(ls -A "$scratch")" ]]; then
        echo 'selftest FAILED — plaintext persistence' >&2
        exit 3
      fi
      rmdir "$scratch" || exit 3
      echo 'secret.sh selftest OK — plaintext refused, encrypted round trip unavailable'
      exit 0
    fi
    # Round-trip proof on the ACTIVE backend (gate r2 demand, kit PR review):
    # stdin-set → get → byte-compare (320 chars, truncation would show) → rm →
    # empty-get, plus the invalid-name rejection contract.
    T="RIG-SELFTEST-$$"
    V="$(printf 'Ab1-%.0s' $(seq 1 78))x\"z-end"   # 320 chars incl. double quotes
    printf '%s' "$V" | "$0" set "$T" >/dev/null 2>&1 || { echo "selftest FAILED — set rc=$? (backend: $(_backend))"; exit 3; }
    G="$("$0" get "$T" 2>/dev/null)"
    [ "$G" = "$V" ] || { echo "selftest FAILED — round-trip mismatch (${#G} vs ${#V} chars)"; "$0" rm "$T" >/dev/null 2>&1; exit 3; }
    # overwrite must WIN (-U): the overwrite COMMAND must succeed AND the stored
    # value must be the new one (a failed _index_add would fail set while the
    # read-back alone still matches — both facts are required)
    V2="second-value-$$-overwrite"
    printf '%s' "$V2" | "$0" set "$T" >/dev/null 2>&1 || { echo "selftest FAILED — overwrite set rc nonzero"; "$0" rm "$T" >/dev/null 2>&1; exit 3; }
    [ "$("$0" get "$T" 2>/dev/null)" = "$V2" ] || { echo "selftest FAILED — overwrite did not take (-U stale)"; "$0" rm "$T" >/dev/null 2>&1; exit 3; }
    "$0" rm "$T" >/dev/null 2>&1; [ $? -eq 0 ] || { echo "selftest FAILED — rm exited nonzero"; exit 3; }
    # gone = get fails AND prints nothing (absence contract; a locked/failing
    # backend also looks like this, but rm's rc=0 above already proved deletion)
    "$0" get "$T" >/dev/null 2>&1; GRC=$?
    { [ "$GRC" -ne 0 ] && [ -z "$("$0" get "$T" 2>/dev/null)" ]; } || { echo "selftest FAILED — secret still retrievable after rm"; exit 3; }
    # rm of a NEVER-SET name must fail on daemon-backed stores (deletion status
    # propagated — absence is not deletion). age/file are idempotent file ops
    # (rm of missing = success) by design.
    case "$(_backend)" in keychain|libsecret)
      "$0" rm "${T}-NEVER" >/dev/null 2>&1 && { echo "selftest FAILED — rm of absent secret reported success"; exit 3; } ;; esac
    # newline policy is per-backend: keychain (-i command stream) and file
    # (NAME=VALUE line format) must REJECT them; libsecret/age are binary-safe —
    # store, READ-BACK-PROVE (gate r7), then clean up so no leak on any plane
    B="$(_backend)"
    if [ "$B" = keychain ] || [ "$B" = file ]; then
      printf 'a\nb' | "$0" set "$T-NL" >/dev/null 2>&1 && { echo "selftest FAILED — newline value accepted on $B backend"; exit 3; }
    else
      printf 'a\nb' | "$0" set "$T-NL" >/dev/null 2>&1 || { echo "selftest FAILED — newline value rejected on $B backend"; exit 3; }
      [ "$("$0" get "$T-NL" 2>/dev/null)" = "$(printf 'a\nb')" ] || { echo "selftest FAILED — newline round-trip mismatch on $B backend"; "$0" rm "$T-NL" >/dev/null 2>&1; exit 3; }
      "$0" rm "$T-NL" >/dev/null 2>&1
    fi
    if [ "$(_backend)" = keychain ]; then
      printf "sq'" | "$0" set "$T-SQ" >/dev/null 2>&1 && { echo "selftest FAILED — single-quote value accepted on keychain"; exit 3; }
      printf 'a\\b' | "$0" set "$T-BS" >/dev/null 2>&1 && { echo "selftest FAILED — backslash value accepted (silent-corruption class)"; exit 3; }
    fi
    "$0" get "bad/../name" >/dev/null 2>&1; [ $? -eq 2 ] || { echo "selftest FAILED — invalid name not rejected rc=2"; exit 3; }
    "$0" get "-optish" >/dev/null 2>&1; [ $? -eq 2 ] || { echo "selftest FAILED — leading-hyphen name not rejected rc=2"; exit 3; }
    # fixed-string delete regression (dot metachar): both secrets must STORE
    # (setup proven, values read back) before rm; then rm must SUCCEED, remove
    # exactly NAME.dot, and leave NAMEDOT's value retrievable (the old
    # sed-address form over-matched; a never-stored target must not pass either)
    printf 'dotval' | "$0" set "${T}.dot" >/dev/null 2>&1 || { echo "selftest FAILED — regression setup (.dot) did not store"; exit 3; }
    printf 'zdotval' | "$0" set "${T}Zdot" >/dev/null 2>&1 || { echo "selftest FAILED — regression setup (Zdot) did not store"; "$0" rm "${T}.dot" >/dev/null 2>&1; exit 3; }
    [ "$("$0" get "${T}.dot" 2>/dev/null)" = dotval ] && [ "$("$0" get "${T}Zdot" 2>/dev/null)" = zdotval ] || { echo "selftest FAILED — regression setup read-back mismatch"; "$0" rm "${T}.dot" >/dev/null 2>&1; "$0" rm "${T}Zdot" >/dev/null 2>&1; exit 3; }
    "$0" rm "${T}.dot" >/dev/null 2>&1 || { echo "selftest FAILED — regression rm exited nonzero"; "$0" rm "${T}Zdot" >/dev/null 2>&1; exit 3; }
    "$0" get "${T}.dot" >/dev/null 2>&1 && { echo "selftest FAILED — .dot secret retrievable after rm"; "$0" rm "${T}Zdot" >/dev/null 2>&1; exit 3; }
    [ "$("$0" get "${T}Zdot" 2>/dev/null)" = zdotval ] || { echo "selftest FAILED — sibling value lost to over-match"; "$0" rm "${T}Zdot" >/dev/null 2>&1; exit 3; }
    "$0" rm "${T}Zdot" >/dev/null 2>&1
    echo "secret.sh selftest OK — backend $(_backend): 320-char round-trip, overwrite-wins, rm-clears, charset policy, name rejection, fixed-string delete"
    ;;
  set)
    NAME="${2:?usage: secret.sh set NAME}"
    _name_ok "$NAME" || { echo "invalid name '$NAME' (allowed: A-Za-z0-9._-)" >&2; exit 2; }
    if [ -t 0 ]; then
      printf 'value for %s: ' "$NAME" >&2; IFS= read -rs VALUE; echo >&2
    else
      VALUE="$(cat)"
    fi
    [ -n "$VALUE" ] || { echo "empty value, aborting" >&2; exit 1; }
    _set "$NAME" "$VALUE" && echo "stored: $NAME (backend: $(_backend))" >&2
    ;;
  get)  [ -n "${2:-}" ] || { echo "usage: secret.sh get NAME" >&2; exit 1; }; _name_ok "$2" || { echo "invalid name" >&2; exit 2; }; _get "$2" ;;
  rm)   [ -n "${2:-}" ] || { echo "usage: secret.sh rm NAME" >&2; exit 1; }; _name_ok "$2" || { echo "invalid name" >&2; exit 2; }; _rm "$2" && echo "removed: $2" >&2 ;;
  list) _list ;;
  backend) _backend ;;
  *)
    sed -n '2,30p' "$0"; exit 1 ;;
esac
