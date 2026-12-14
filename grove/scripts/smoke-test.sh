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
# grove/, and no value in the audit log in the clear.
#
# Nothing here is printed that could be a secret: keys and tokens stay in
# shell variables, values are passed on stdin.
set -euo pipefail

BAO=$(realpath "${1:?usage: smoke-test.sh <bao> [<work dir>]}")
HERE=$(cd "$(dirname "$0")/.." && pwd)
WORK=${2:-$(mktemp -d "${TMPDIR:-/tmp}/grove-vault-smoke.XXXXXX")}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
VAULT_DIR="$WORK/vault"
rm -rf "$VAULT_DIR"
mkdir -p "$VAULT_DIR/data"
chmod 700 "$VAULT_DIR"

# A private HOME so the CLI's token helper never writes ~/.vault-token.
export HOME="$WORK/home"
mkdir -p "$HOME"
export BAO_ADDR="unix://$VAULT_DIR/bao.sock"
unset BAO_TOKEN VAULT_TOKEN VAULT_ADDR

step() { printf '== %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

sed -e "s|@VAULT_DIR@|$VAULT_DIR|g" -e "s|@USER@|$(id -un)|g" -e "s|@GROUP@|$(id -gn)|g" \
  "$HERE/config/grove.hcl.tmpl" > "$VAULT_DIR/grove.hcl"

SERVER_PID=
start_server() {
  # A minimal environment: the server logs the names of the variables it
  # inherits, and needs none of the caller's.
  env -i PATH=/usr/bin:/bin HOME="$HOME" "$BAO" server -config="$VAULT_DIR/grove.hcl" > "$VAULT_DIR/server.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 100); do
    if [ -S "$VAULT_DIR/bao.sock" ]; then
      # status exits 0 when unsealed, 2 when sealed, 1 on error.
      rc=0; "$BAO" status > /dev/null 2>&1 || rc=$?
      [ "$rc" -ne 1 ] && return 0
    fi
    sleep 0.1
  done
  cat "$VAULT_DIR/server.log" >&2
  fail "server did not start"
}
stop_server() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2> /dev/null && wait "$SERVER_PID" 2> /dev/null || true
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
[ "$(stat -c %a "$VAULT_DIR/bao.sock")" = 600 ] || fail "socket is not 0600"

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
"$BAO" policy write grove-bridge "$HERE/config/grove-bridge-policy.hcl" > /dev/null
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
sealed || fail "not sealed after restart"

step "audit: every request logged, no value in the clear"
[ -s "$VAULT_DIR/audit.log" ] || fail "audit log empty"
[ "$(stat -c %a "$VAULT_DIR/audit.log")" = 600 ] || fail "audit log is not 0600"
grep -q "$VALUE" "$VAULT_DIR/audit.log" && fail "value in the audit log"
grep -q "$SECRET_ID" "$VAULT_DIR/audit.log" && fail "secret_id in the audit log"
grep -q "$UNSEAL_KEY" "$VAULT_DIR/audit.log" "$VAULT_DIR/server.log" && fail "unseal key logged"
grep -q '"hmac-sha256:' "$VAULT_DIR/audit.log" || fail "no HMAC'd fields in the audit log"
grep -q '"path":"grove/data/smoke/example"' "$VAULT_DIR/audit.log" || fail "store not audited"

stop_server
unset UNSEAL_KEY ROOT SECRET_ID ROLE_ID VALUE
[ -z "${2:-}" ] && rm -rf "$WORK"
echo "OK: Grove vault smoke test passed ($("$BAO" version))"
