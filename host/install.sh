#!/usr/bin/env bash
# Converge host config from this directory: the nightly timers (update, check) and
# needrestart. Idempotent. Called by bootstrap.sh (fresh box) and by every
# update.sh run (so changes pushed to the repo reach the live box). Needs fresh
# apt lists (both callers run apt update first).
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"

# needrestart: config first, so its apt hook is already list-only when the
# package itself is installed.
install -d -m 0755 /etc/needrestart/conf.d
install -m 0644 needrestart.conf /etc/needrestart/conf.d/vps-relay.conf
DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o DPkg::Lock::Timeout=600 needrestart

install -m 0644 vps-relay-autoupdate.service vps-relay-autoupdate.timer \
    vps-relay-check.service vps-relay-check.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now vps-relay-autoupdate.timer vps-relay-check.timer
