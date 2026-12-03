#!/usr/bin/env bash
# Boot the relay's pinned images with this repo's config. CI's `smoke` job runs
# this, so a Renovate bump that breaks Traefik's config or won't pull never
# merges, and so never reaches the box. The pre-push hook runs it too.
#
# Traefik runs as its compose service (same mounts, read-only root, tmpfs), but
# via `compose run`, so no ports are published and nothing dials the tailnet.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
export TS_AUTHKEY_RELAY=dummy
export COMPOSE_PROJECT_NAME=vps-relay-smoke
name=vps-relay-smoke-traefik

step() { printf '\n==> %s\n' "$*"; }
cleanup() {
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker compose down --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT

step "pull pinned images"
docker compose pull --quiet

step "tailscale image runs"
ts_image=$(docker compose config --format json | python3 -c 'import json, sys; print(json.load(sys.stdin)["services"]["tailscale-relay"]["image"])')
docker run --rm --entrypoint tailscale "$ts_image" version

step "traefik starts with traefik.yaml + traefik/*.yaml"
cleanup
docker compose run -d -T --no-deps --name "$name" traefik >/dev/null
sleep 10
# Strip ANSI colours, or the ERR match below silently misses.
logs=$(docker logs "$name" 2>&1 | sed $'s/\x1b\[[0-9;]*m//g')
printf '%s\n' "$logs"
if [[ $(docker inspect -f '{{.State.Running}}' "$name") != true ]]; then
    echo "FAIL: traefik exited" >&2
    exit 1
fi
# Traefik logs a bad static or dynamic config as ERR (or FTL, then exits).
if grep -Eq '\b(ERR|FTL|level=(error|fatal))\b' <<<"$logs"; then
    echo "FAIL: traefik logged errors" >&2
    exit 1
fi

printf '\nSmoke test passed.\n'
