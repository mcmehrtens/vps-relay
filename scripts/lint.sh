#!/usr/bin/env bash
# Static checks. CI's `lint` job runs exactly this; so does the pre-push hook.
# Every tool runs from a digest-pinned image that Renovate keeps current.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# renovate: datasource=docker depName=koalaman/shellcheck
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d"
# renovate: datasource=docker depName=rhysd/actionlint
ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667"
# zizmor's own image is on ghcr.io, which gives Renovate no release dates, so the
# 3-day cooldown can't apply to it. Install the pinned PyPI release instead.
# renovate: datasource=docker depName=python
PYTHON_IMAGE="python:3.14-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604"
# renovate: datasource=pypi depName=zizmor
ZIZMOR_VERSION="1.33.1"

step() { printf '\n==> %s\n' "$*"; }
run_in() { docker run --rm -v "$PWD:/repo:ro" -w /repo "$@"; }

step "shellcheck"
git ls-files -z '*.sh' '.githooks/*' | xargs -0 docker run --rm -v "$PWD:/repo:ro" -w /repo "$SHELLCHECK_IMAGE" --severity=warning

step "actionlint"
run_in "$ACTIONLINT_IMAGE" -color=false

step "zizmor (workflow security)"
format=plain
if [[ -n ${GITHUB_ACTIONS:-} ]]; then format=github; fi
run_in -e PIP_DISABLE_PIP_VERSION_CHECK=1 -e PIP_ROOT_USER_ACTION=ignore "$PYTHON_IMAGE" \
    sh -c "pip install -q --no-cache-dir zizmor==$ZIZMOR_VERSION && zizmor --offline --format=$format .github/workflows"

step "JSON parses"
git ls-files -z '*.json' | xargs -0 python3 -c 'import json, sys; [json.load(open(f)) for f in sys.argv[1:]]'

step "compose files"
TS_AUTHKEY_RELAY=dummy docker compose -f compose.yaml config --quiet
RCON_PASSWORD=dummy docker compose -f mc-temp/compose.yaml config --quiet

printf '\nAll lint checks passed.\n'
