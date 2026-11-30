#!/usr/bin/env bash
# Runs the promtool unit tests in this directory against the alerting rules
# in ../base/helmrelease.yaml, with the Prometheus image the HelmRelease
# deploys.
#
# Needs: docker, yq (mikefarah v4). Run from anywhere:
#   apps/prometheus/tests/rules-test.sh
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
HR="$DIR/../base/helmrelease.yaml"
TAG=$(yq '.spec.values.server.image.tag' "$HR")
[[ $TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "SETUP FAILED: unexpected Prometheus tag '$TAG'"; exit 1; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
yq '.spec.values.serverFiles."alerting_rules.yml"' "$HR" > "$WORK/alerting_rules.yml"
cp "$DIR"/*.test.yml "$WORK/"
cd "$WORK"
docker run --rm -v "$WORK:/w:ro" -w /w --entrypoint promtool "prom/prometheus:$TAG" check rules alerting_rules.yml
docker run --rm -v "$WORK:/w:ro" -w /w --entrypoint promtool "prom/prometheus:$TAG" test rules ./*.test.yml
