#!/usr/bin/env bash
# Static checks. CI's `lint` job runs exactly this; so does the pre-push hook.
# Every tool runs from a digest-pinned image that Renovate keeps current.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# renovate: datasource=docker depName=koalaman/shellcheck
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149"
# renovate: datasource=docker depName=rhysd/actionlint
ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667"
# zizmor's own image is on ghcr.io, which gives Renovate no release dates, so the
# cooldown can't apply to it. Install the pinned PyPI release instead.
# renovate: datasource=docker depName=python
PYTHON_IMAGE="python:3.15-slim@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a"
# renovate: datasource=pypi depName=zizmor
ZIZMOR_VERSION="1.33.1"

step() { printf '\n==> %s\n' "$*"; }
run_in() { docker run --rm -v "$PWD:/repo:ro" -w /repo "$@"; }

step "shellcheck"
git ls-files -z '*.sh' '.githooks/*' | xargs -0 docker run --rm -v "$PWD:/repo:ro" -w /repo "$SHELLCHECK_IMAGE" --severity=warning

step "actionlint"
run_in "$ACTIONLINT_IMAGE" -color=false

# CI passes a read-only GH_TOKEN, which turns on zizmor's online checks: above all, that
# each pinned SHA really belongs to the action's repo and not to a fork of it, and that no
# action has a published vulnerability (Dependabot doesn't alert on SHA-pinned actions).
# Local runs stay offline, so your own GitHub token isn't handed to a tool.
step "zizmor (workflow security)"
zizmor_args="--offline"
if [[ -n ${GITHUB_ACTIONS:-} ]]; then zizmor_args="--format=github"; fi
run_in ${GITHUB_ACTIONS:+-e GH_TOKEN} -e PIP_DISABLE_PIP_VERSION_CHECK=1 -e PIP_ROOT_USER_ACTION=ignore "$PYTHON_IMAGE" \
    sh -c "pip install -q --no-cache-dir zizmor==$ZIZMOR_VERSION && zizmor $zizmor_args .github/workflows"

step "JSON parses"
git ls-files -z '*.json' | xargs -0 python3 -c 'import json, sys; [json.load(open(f)) for f in sys.argv[1:]]'

# With the image that the renovate workflow runs, so with the version that will read it. Not
# --strict: that also fails when Renovate would just write an option differently, and so
# could block the update of Renovate itself.
step "renovate.json is valid"
renovate_image=$(sed -n 's/^ *renovate-image: //p' .github/workflows/renovate.yaml)
run_in --entrypoint renovate-config-validator "${renovate_image:?not found in renovate.yaml}"

step "compose files"
TS_AUTHKEY_RELAY=dummy docker compose -f compose.yaml config --quiet
RCON_PASSWORD=dummy docker compose -f mc-temp/compose.yaml config --quiet

step "compose hardening"
TS_AUTHKEY_RELAY=dummy RCON_PASSWORD=dummy scripts/check-hardening.py compose.yaml mc-temp/compose.yaml

printf '\nAll lint checks passed.\n'
