#!/usr/bin/env bash
# Runs the promtool unit tests in this directory against the alerting rules
# in ../base/helmrelease.yaml, with the Prometheus image the HelmRelease
# deploys.
#
# Needs: docker, yq (mikefarah v4). Run from anywhere:
#   apps/prometheus/tests/rules-test.sh
set -euo pipefail
for t in docker yq; do
  command -v "$t" >/dev/null || { echo "SETUP FAILED: needs $t"; exit 1; }
done
yq --version 2>&1 | grep -qE 'mikefarah.* v4\.' || { echo "SETUP FAILED: needs mikefarah yq v4"; exit 1; }
DIR=$(cd "$(dirname "$0")" && pwd)
HR="$DIR/../base/helmrelease.yaml"
REPO=$(yq '.spec.values.server.image.repository' "$HR")
TAG=$(yq '.spec.values.server.image.tag' "$HR")
[[ $REPO =~ ^[a-z0-9./-]+$ && $TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || { echo "SETUP FAILED: unexpected Prometheus image '$REPO:$TAG'"; exit 1; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
yq '.spec.values.serverFiles."alerting_rules.yml"' "$HR" > "$WORK/alerting_rules.yml"
cp "$DIR"/*.test.yml "$WORK/"
# promtool needs no network or privileges; its test TSDB goes in a tmpfs.
RUN=(docker run --rm --network none --read-only --tmpfs /tmp --cap-drop ALL
  --security-opt no-new-privileges --user 65534:65534 -v "$WORK:/w:ro" -w /w
  --entrypoint promtool "$REPO:$TAG")
"${RUN[@]}" check rules alerting_rules.yml
"${RUN[@]}" test rules storage-rules.test.yml
