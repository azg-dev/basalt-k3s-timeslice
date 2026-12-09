#!/usr/bin/env bash
# Build the stock Basalt image from upstream main (no fork) and import it into k3s containerd.
# Needs docker on the build machine; building needs no GPU. Pin BASALT_REF to a tag/commit once it works.
set -euo pipefail
BASALT_REF="${BASALT_REF:-main}"
work="$(mktemp -d)"
git clone --depth 1 --branch "$BASALT_REF" https://github.com/jesdga95/basalt "$work/basalt"
docker build -t basalt:local "$work/basalt"
docker save basalt:local | sudo k3s ctr images import -
sudo k3s ctr images ls | grep 'basalt:local'
