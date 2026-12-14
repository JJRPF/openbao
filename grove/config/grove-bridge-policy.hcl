# Policy "grove-bridge": the token the bridge gets for one approved
# operation. It can use secrets under the grove/ KV v2 mount and seal the
# vault again afterwards; nothing else (no auth, mounts, policies, audit).

path "grove/data/*" {
  capabilities = ["create", "read", "update"]
}

path "grove/metadata/*" {
  capabilities = ["read", "list", "delete"]
}

path "grove/metadata" {
  capabilities = ["list"]
}

# Seal right after the operation.
path "sys/seal" {
  capabilities = ["update", "sudo"]
}
