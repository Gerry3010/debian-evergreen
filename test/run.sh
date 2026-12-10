#!/bin/bash
# Installs everything in a throwaway Debian container and checks the result.
# Usage: test/run.sh [image]      (default debian:trixie; needs docker)
set -euo pipefail
image=${1:-debian:trixie}
repo=$(cd "$(dirname "$0")/.." && pwd)
# docker cp instead of a bind mount: works with Docker Desktop's file sharing too.
id=$(docker create "$image" bash /src/test/inside.sh)
trap 'docker rm -f "$id" >/dev/null' EXIT
docker cp "$repo/." "$id:/src"
docker start -a "$id"
