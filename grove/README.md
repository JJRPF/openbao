# OpenBao for Grove

This is a fork of [OpenBao](https://github.com/openbao/openbao) (MPL-2.0) that the
[Grove Bridge](https://github.com/JJRPF/grove-bridge) uses as its sealed secrets vault.
Everything Grove-specific is in this `grove/` folder and two workflows,
`.github/workflows/grove-ci.yml` and `grove-sync.yml`, on the `grove` branch.

**The fork changes nothing in OpenBao's code.** No crypto, storage, seal or audit
changes, and no patches: the `grove` branch is an upstream release tag plus this folder.
If Grove ever needs a code change, it goes upstream as a PR first.

## What is here

| File | What it is |
| --- | --- |
| `config/grove.hcl.tmpl` | The server configuration the bridge renders: Unix socket only (0600, in a 0700 directory), PebbleDB storage, a declared file audit device, no UI, Shamir seal. |
| `config/grove-bridge-policy.hcl` | The `grove-bridge` policy: KV v2 under `grove/` and `sys/seal`, nothing else. |
| `scripts/build.sh` | Builds `bao` from this checkout without the web UI, versioned `X.Y.Z+grove.N`. |
| `scripts/smoke-test.sh` | Runs a whole vault life on one binary with made-up values: init, setup, store, read, sealed after each, root token revoked, policy limits, no value in the audit log. |

How the bridge runs the vault (setup, an approved operation, failure handling) is
documented in grove-bridge's `docs/vault.md`.

## Builds and releases

`Grove CI` builds `bao` for linux/amd64 and linux/arm64 on native GitHub runners and
runs the smoke test on each, on every push and PR to `grove`. A tag `vX.Y.Z-grove.N`
on `grove` also publishes a release with `bao-linux-amd64.tar.gz`,
`bao-linux-arm64.tar.gz` (the binary, `LICENSE`, `config/` and this README) and
`SHA256SUMS`. Nothing is built on the machines that run the vault.

`X.Y.Z` is the upstream release, `N` counts Grove releases of it (a profile or build
change on the same upstream release is `N+1`).

## Upstream updates

`Grove upstream sync` runs weekly (and by hand): when upstream has a newer stable
release, it merges that tag into a `sync/vX.Y.Z` branch, starts Grove CI on it and opens
a PR into `grove`. A conflict opens an issue instead. A person reads the upstream
changelog, merges the PR when CI is green, and tags the merge `vX.Y.Z-grove.1`.

Upstream security releases should be merged and released promptly: watch
[openbao/openbao releases](https://github.com/openbao/openbao/releases) and its
security advisories.

## Running the smoke test

```sh
grove/scripts/build.sh dist
grove/scripts/smoke-test.sh dist/bao-linux-$(go env GOARCH)
```

It needs `jq`, and writes only into a temporary directory (pass a second argument to
choose it and keep it).
