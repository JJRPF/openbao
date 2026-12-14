#!/usr/bin/env bash
# Build the Grove OpenBao binary: upstream's source, unchanged, built without
# the web UI (Grove never serves it) and with "+grove.N" version metadata.
#
#   grove/scripts/build.sh [<out dir>]     (default: dist/)
#
# GOOS / GOARCH pick the target (default: this machine). The version comes
# from the nearest upstream release tag (vX.Y.Z) and GROVE_RELEASE (default
# 0, a development build); CI sets GROVE_RELEASE from a vX.Y.Z-grove.N tag.
set -euo pipefail
cd "$(dirname "$0")/../.."

OUT=${1:-dist}
GOOS=${GOOS:-$(go env GOOS)}
GOARCH=${GOARCH:-$(go env GOARCH)}
UPSTREAM=$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' --exclude '*-*')
GROVE_RELEASE=${GROVE_RELEASE:-0}
COMMIT=$(git rev-parse HEAD)
COMMIT_DATE=$(git show --no-show-signature -s --format=%cd --date=format:%Y-%m-%dT%H:%M:%SZ HEAD)
PKG=github.com/openbao/openbao/v2/internal/version

mkdir -p "$OUT"
echo "==> bao ${UPSTREAM#v}+grove.$GROVE_RELEASE for $GOOS/$GOARCH"
CGO_ENABLED=0 GOOS=$GOOS GOARCH=$GOARCH go build -trimpath \
  -tags openbao \
  -ldflags "-s -w -X $PKG.fullVersion=${UPSTREAM#v} -X $PKG.VersionMetadata=grove.$GROVE_RELEASE -X $PKG.GitCommit=$COMMIT -X $PKG.CommitDate=$COMMIT_DATE" \
  -o "$OUT/bao-$GOOS-$GOARCH" .
ls -l "$OUT/bao-$GOOS-$GOARCH"
