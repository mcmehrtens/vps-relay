#!/usr/bin/env bash
# Install this repo's systemd units and enable the nightly update timer.
# Idempotent. Called by bootstrap.sh (fresh box) and by every update.sh run (so
# unit changes pushed to the repo reach the live box).
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"

install -m 0644 vps-relay-autoupdate.service vps-relay-autoupdate.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now vps-relay-autoupdate.timer
