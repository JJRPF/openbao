#!/usr/bin/env bash
# Grove vault smoke test: runs the whole life of a Grove vault against one
# bao binary, with made-up values, in a throwaway directory.
#
#   grove/scripts/smoke-test.sh <path to bao> [<work dir>]
#
# Setup (init 1-of-1, kv-v2 at grove/, the grove-bridge policy and AppRole,
# root token revoked), then two approved operations (unseal, store or read
# with a short-lived token, seal), and the checks that matter: sealed after
# each one and after a restart, the root token gone, the policy limited to
# grove/, no value in the audit log in the clear, and (Linux, macOS) a
# vault whose parent dies is still stopped by its deadline.
#
# Runs on Linux, macOS and Windows (Git Bash, as on GitHub's runners). On
# Windows the vault directory is made owner-only by NTFS ACL and checked
# with icacls instead of Unix modes; grove/scripts/supervise-test.ps1 tests
# Windows supervision.
#
# Nothing here is printed that could be a secret: keys and tokens stay in
# shell variables, values are passed on stdin.
set -euo pipefail

case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) OS=windows ;;
  Darwin) OS=macos ;;
  *) OS=linux ;;
esac

step() { printf '== %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

BAO=$(realpath "${1:?usage: smoke-test.sh <bao> [<work dir>]}")
HERE=$(cd "$(dirname "$0")/.." && pwd)
TMP=${TMPDIR:-/tmp}
[ "$OS" = windows ] && TMP=$(cygpath -u "$TMP")
WORK=${2:-$(mktemp -d "$TMP/grove-vault-smoke.XXXXXX")}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
VAULT_DIR="$WORK/vault"
rm -rf "$VAULT_DIR"
mkdir -p "$VAULT_DIR"

# The path bao itself sees: C:/... on Windows.
native() { if [ "$OS" = windows ]; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
VAULT_NATIVE=$(native "$VAULT_DIR")

if [ "$OS" = windows ]; then
  # Owner only: no inherited entries, full control for this user alone,
  # inherited by everything created inside (data, socket, audit log).
  MSYS2_ARG_CONV_EXCL='*' icacls "$(cygpath -w "$VAULT_DIR")" /inheritance:r \
    /grant:r "$USERNAME:(OI)(CI)F" > /dev/null
else
  chmod 700 "$VAULT_DIR"
fi
mkdir -p "$VAULT_DIR/data"

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Only the bridge's user may hold an entry in a vault file's ACL / mode.
owner_only() {
  local path=$1
  if [ "$OS" = windows ]; then
    # Every access rule's principal must be this user; and no inherited rule.
    local rules
    rules=$(WIN_PATH="$(cygpath -w "$path")" powershell.exe -NoProfile -NonInteractive -Command \
      '(Get-Acl -LiteralPath $env:WIN_PATH).Access | ForEach-Object { "$($_.IdentityReference.Value)|$($_.AccessControlType)|$($_.IsInherited)" }' \
      | tr -d '\r') || fail "could not read the ACL of $path"
    [ -n "$rules" ] || fail "no ACL rules on $path"
    local me
    me=$(powershell.exe -NoProfile -NonInteractive -Command '[System.Security.Principal.WindowsIdentity]::GetCurrent().Name' | tr -d '\r')
    while IFS='|' read -r who kind _inherited; do
      if [ "$kind" = Allow ] && [ "$(lower "$who")" != "$(lower "$me")" ]; then
        printf '%s\n' "$rules" >&2
        fail "$path allows $who"
      fi
    done <<< "$rules"
  else
    local mode
    if [ "$OS" = macos ]; then mode=$(stat -f %Lp "$path"); else mode=$(stat -c %a "$path"); fi
    [ "$mode" = "$2" ] || fail "$path is mode $mode, not $2"
  fi
}

# A private HOME so the CLI's token helper never writes ~/.vault-token.
export HOME="$WORK/home"
mkdir -p "$HOME"
[ "$OS" = windows ] && export USERPROFILE=$(native "$HOME")
export BAO_ADDR="unix://$VAULT_NATIVE/bao.sock"
unset BAO_TOKEN VAULT_TOKEN VAULT_ADDR

render() {
  if [ "$OS" = windows ]; then
    sed -e '/# unix-only$/d' -e "s|@VAULT_DIR@|$VAULT_NATIVE|g" "$HERE/config/grove.hcl.tmpl"
  else
    sed -e "s|@VAULT_DIR@|$VAULT_NATIVE|g" -e "s|@USER@|$(id -un)|g" -e "s|@GROUP@|$(id -gn)|g" \
      "$HERE/config/grove.hcl.tmpl"
  fi
}
render > "$VAULT_DIR/grove.hcl"
sed 's/#.*//' "$VAULT_DIR/grove.hcl" | grep -q '@[A-Z_]*@' && fail "a placeholder is left in grove.hcl"

# A minimal environment: the server logs the names of the variables it
# inherits, and needs none of the caller's. (Windows programs need
# SYSTEMROOT, and Go there finds HOME as USERPROFILE.) Run it in the
# background only: it execs, so $! is bao's own pid.
server_env() {
  if [ "$OS" = windows ]; then
    exec env -i SYSTEMROOT="$SYSTEMROOT" PATH="$(cygpath -u "$SYSTEMROOT")/System32" USERPROFILE="$USERPROFILE" TEMP="$(native "$WORK")" TMP="$(native "$WORK")" "$@"
  else
    exec env -i PATH=/usr/bin:/bin HOME="$HOME" "$@"
  fi
}

SERVER_PID=
start_server() {
  [ -n "$SERVER_PID" ] && fail "a server is already running"
  rm -f "$VAULT_DIR/bao.sock"
  # A minimal environment: the server logs the names of the variables it
  # inherits, and needs none of the caller's.
  server_env "$BAO" server -config="$VAULT_NATIVE/grove.hcl" > "$VAULT_DIR/server.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 150); do
    if [ -e "$VAULT_DIR/bao.sock" ]; then
      # status exits 0 when unsealed, 2 when sealed, 1 on error.
      rc=0; "$BAO" status > /dev/null 2>&1 || rc=$?
      [ "$rc" -ne 1 ] && return 0
    fi
    sleep 0.1
  done
  cat "$VAULT_DIR/server.log" >&2
  fail "server did not start"
}
# The server must still be the one we started (not exited on an error).
server_alive() { kill -0 "$SERVER_PID" 2> /dev/null || { cat "$VAULT_DIR/server.log" >&2; fail "server exited"; }
}
stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2> /dev/null || true
    wait "$SERVER_PID" 2> /dev/null || true
    kill -0 "$SERVER_PID" 2> /dev/null && fail "server $SERVER_PID did not stop"
  fi
  SERVER_PID=
}
trap stop_server EXIT

# `bao status` exits 2 while sealed; that is not an error here.
status_json() { "$BAO" status -format=json || true; }
sealed() { [ "$(status_json | jq -r .sealed)" = true ]; }

unseal() { printf "%s" "$UNSEAL_KEY" | "$BAO" write sys/unseal key=- > /dev/null; }
bridge_token() {
  printf '%s' "$SECRET_ID" | "$BAO" write -field=token auth/approle/login \
    role_id="$ROLE_ID" secret_id=-
}

step "start: a new vault starts sealed and uninitialised"
start_server
[ "$(status_json | jq -r .initialized)" = false ] || fail "already initialised"
sealed || fail "not sealed at start"
owner_only "$VAULT_DIR" 700
owner_only "$VAULT_DIR/bao.sock" 600

step "init: one 1-of-1 Shamir key"
INIT=$("$BAO" operator init -key-shares=1 -key-threshold=1 -format=json)
UNSEAL_KEY=$(jq -r '.unseal_keys_b64[0]' <<< "$INIT")
ROOT=$(jq -r .root_token <<< "$INIT")
unset INIT
sealed || fail "not sealed after init"

step "setup: kv-v2 at grove/, policy grove-bridge, AppRole grove-bridge"
unseal
export BAO_TOKEN=$ROOT
"$BAO" secrets enable -path=grove -version=2 kv > /dev/null
"$BAO" policy write grove-bridge "$(native "$HERE/config/grove-bridge-policy.hcl")" > /dev/null
"$BAO" auth enable approle > /dev/null
"$BAO" write auth/approle/role/grove-bridge \
  token_policies=grove-bridge token_ttl=60s token_max_ttl=120s \
  token_no_default_policy=false secret_id_ttl=0 secret_id_num_uses=0 > /dev/null
ROLE_ID=$("$BAO" read -field=role_id auth/approle/role/grove-bridge/role-id)
SECRET_ID=$("$BAO" write -f -field=secret_id auth/approle/role/grove-bridge/secret-id)
"$BAO" audit list -format=json | jq -e '."grove/".type == "file"' > /dev/null \
  || fail "declared audit device missing"
"$BAO" token revoke -self > /dev/null
unset BAO_TOKEN
"$BAO" token lookup "$ROOT" > /dev/null 2>&1 && fail "root token still valid"
BAO_TOKEN=$(bridge_token) "$BAO" operator seal > /dev/null
sealed || fail "not sealed after setup"

VALUE="fake-value-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"

step "store: unseal, write with a grove-bridge token, seal"
unseal
TOKEN=$(bridge_token)
printf '%s' "$VALUE" | BAO_TOKEN=$TOKEN "$BAO" kv put -mount=grove smoke/example value=- > /dev/null
BAO_TOKEN=$TOKEN "$BAO" operator seal > /dev/null
sealed || fail "not sealed after store"
"$BAO" kv get -mount=grove smoke/example > /dev/null 2>&1 && fail "read while sealed"

step "read: unseal, read it back, seal"
unseal
TOKEN=$(bridge_token)
GOT=$(BAO_TOKEN=$TOKEN "$BAO" kv get -mount=grove -field=value smoke/example)
[ "$GOT" = "$VALUE" ] || fail "value read back differs"
unset GOT

step "policy: the bridge token can do nothing outside grove/"
BAO_TOKEN=$TOKEN "$BAO" kv put -mount=secret other x=1 > /dev/null 2>&1 && fail "wrote outside grove/"
BAO_TOKEN=$TOKEN "$BAO" policy read grove-bridge > /dev/null 2>&1 && fail "read a policy"
BAO_TOKEN=$TOKEN "$BAO" audit disable grove > /dev/null 2>&1 && fail "disabled the audit device"
BAO_TOKEN=$TOKEN "$BAO" auth enable userpass > /dev/null 2>&1 && fail "enabled an auth method"
BAO_TOKEN=$TOKEN "$BAO" token create > /dev/null 2>&1 && fail "created a child token"
BAO_TOKEN=$TOKEN "$BAO" operator seal > /dev/null
sealed || fail "not sealed after read"
unset TOKEN

step "restart: the vault comes back sealed"
stop_server
start_server
server_alive
sealed || fail "not sealed after restart"

step "audit: every request logged, no value in the clear"
[ -s "$VAULT_DIR/audit.log" ] || fail "audit log empty"
owner_only "$VAULT_DIR/audit.log" 600
# On Windows the data directory must have inherited the owner-only ACL.
[ "$OS" = windows ] && owner_only "$VAULT_DIR/data"
grep -q "$VALUE" "$VAULT_DIR/audit.log" && fail "value in the audit log"
grep -q "$SECRET_ID" "$VAULT_DIR/audit.log" && fail "secret_id in the audit log"
grep -q "$UNSEAL_KEY" "$VAULT_DIR/audit.log" "$VAULT_DIR/server.log" && fail "unseal key logged"
grep -q '"hmac-sha256:' "$VAULT_DIR/audit.log" || fail "no HMAC'd fields in the audit log"
grep -q '"path":"grove/data/smoke/example"' "$VAULT_DIR/audit.log" || fail "store not audited"

stop_server

if [ "$OS" != windows ]; then
  step "supervision: a vault whose parent dies is still stopped at its deadline"
  # How the bridge starts the vault on Linux and macOS: a POSIX sh runs bao
  # and a killer that stops it at the deadline. The killer is its own
  # process, so it stops bao even when the bridge (here: the sh) is gone.
  sh -c '"$0" server -config="$1" > "$2" 2>&1 & p=$!; (sleep "$3"; kill -9 "$p" 2> /dev/null) & wait "$p"' \
    "$BAO" "$VAULT_NATIVE/grove.hcl" "$VAULT_DIR/server.log" 4 &
  PARENT=$!
  for _ in $(seq 1 50); do [ -e "$VAULT_DIR/bao.sock" ] && break; sleep 0.1; done
  BAO_PID=$(pgrep -f -- "-config=$VAULT_NATIVE/grove.hcl") || fail "bounded vault did not start"
  kill -9 "$PARENT"
  wait "$PARENT" 2> /dev/null || true
  kill -0 "$BAO_PID" 2> /dev/null || fail "bao died with its parent before the deadline (test is wrong)"
  sleep 5
  kill -0 "$BAO_PID" 2> /dev/null && { kill -9 "$BAO_PID"; fail "bao outlived its deadline"; }
  step "crash: after a kill -9 the vault starts again, sealed"
  start_server
  server_alive
  sealed || fail "not sealed after a crash"
  stop_server
fi

unset UNSEAL_KEY ROOT SECRET_ID ROLE_ID VALUE
[ -z "${2:-}" ] && rm -rf "$WORK"
echo "OK: Grove vault smoke test passed ($("$BAO" version))"
