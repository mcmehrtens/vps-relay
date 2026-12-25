#!/usr/bin/env bash
# One-command maintenance for the relay VPS.
#
#   From your laptop (repo checkout):   ./update.sh [--no-reboot]
#   Re-attach to a running/last run:    ./update.sh --follow   (alias --attach)
#   One-shot result + health check:     ./update.sh --status
#   (Run on the box itself, the same commands work in /root/vps-relay.)
#
# What a run does, on the box, as root:
#   1. apt full-upgrade: Debian, Docker engine, host Tailscale; autoremove
#   2. git pull --ff-only, then converge host config (host/install.sh)
#   3. needrestart: restart services still using replaced libraries (skipped
#      when this run is about to reboot anyway)
#   4. docker compose pull + up -d (pinned image bumps); if the relay stops
#      working, go back to the last config that worked; prune old images
#   5. reboot if a newer kernel / reboot-required is pending (unless --no-reboot)
# A step that fails doesn't stop the ones after it, but the run then ends in
# "RESULT: failed", with each problem listed in the log.
#
# The same run also happens unattended every night at 04:00 America/Chicago:
# host/vps-relay-autoupdate.timer pulls the repo, then calls `update.sh
# --spawn`, which starts the run in the background. --status and --follow work
# for those runs too. At 04:30, host/vps-relay-check.timer calls `update.sh
# --check`, which tells Healthchecks.io how the night went.
#
# Why it's shaped like this: admin access is Tailscale SSH, served by the very
# tailscaled that apt may upgrade. Restarting tailscaled drops every SSH session
# and can kill whatever runs inside it -- including a half-finished dpkg. So the
# real work runs in a transient systemd unit (its own cgroup, unaffected by the
# session dying) that writes to $LOG; the SSH session only streams that log.
#
# The laptop side never trusts how a streaming session ended (a session killed
# by tailscaled restarting or the box shutting down exits with an arbitrary
# code). After every stream it asks the box for --status, retrying through
# drops and reboots until the box reports the run finished AND healthy.
set -euo pipefail

UNIT=vps-relay-update
LOG=/var/log/vps-relay-update.log
HOST=${VPS_HOST:-root@vps-relay}
REMOTE_SCRIPT=/root/vps-relay/update.sh
WAIT_LIMIT=900 # seconds the laptop waits for the box to come back healthy

STATE=/var/lib/vps-relay # configs/<id>/: copies of the config; last-good, held: the id
                         # of the last one that worked, and of one that didn't
HEALTH_WAIT=180          # seconds the relay gets to come up after an update
SETTLE=20                # it must still be up this much later
CHECK=vps-relay-update   # Healthchecks.io check
CHECK_WAIT=1200          # seconds --check waits for a run or reboot to finish

# Asked through this box's own Traefik, so an answer proves that Traefik, the
# tailnet and the NAS all work.
PROBES=("auth.mehrtens.com/-/health/live/" "photos.mehrtens.com/api/server/ping")

# --status exit codes (box side)
ST_OK=0 ST_FAILED=1 ST_RUNNING=3 ST_NOT_READY=4

usage() {
    sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
}

### Laptop side ###
client() {
    local opts=(-o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
    local stream_opts=("${opts[@]}")
    if [[ -t 0 ]]; then stream_opts+=(-t); fi
    local stream=() rc

    case ${1:-} in
        "" | --no-reboot)
            # Refresh the box's checkout first so this run uses the current script.
            if ! ssh "${opts[@]}" "$HOST" "git -C ${REMOTE_SCRIPT%/*} pull --ff-only -q"; then
                echo "cannot reach $HOST (or git pull failed there)" >&2
                exit 1
            fi
            stream=(--start-stream "$@")
            ;;
        --follow | --attach | -f) stream=(--stream) ;;
        --status) ;;
        *) usage >&2; exit 2 ;;
    esac

    local waited_since=$SECONDS
    while :; do
        if [[ ${#stream[@]} -gt 0 ]]; then
            rc=0
            ssh "${stream_opts[@]}" "$HOST" "$REMOTE_SCRIPT" "${stream[@]}" || rc=$?
            if [[ $rc -eq 130 ]]; then
                echo "detached -- the update keeps running; re-attach with: ./update.sh --follow"
                exit 0
            fi
            stream=()
        fi

        rc=0
        ssh "${opts[@]}" -o BatchMode=yes "$HOST" "$REMOTE_SCRIPT" --status 2>/dev/null || rc=$?
        case $rc in
            "$ST_OK" | "$ST_FAILED" | 2) exit "$rc" ;;
            "$ST_RUNNING") stream=(--stream); waited_since=$SECONDS; continue ;;
            "$ST_NOT_READY") ;;
            255) echo "--- $HOST unreachable (tailscaled restart or reboot) ---" ;;
            *) echo "--- unexpected status $rc from $HOST ---" ;;
        esac
        if [[ $((SECONDS - waited_since)) -ge $WAIT_LIMIT ]]; then
            echo "gave up after ${WAIT_LIMIT}s -- check later with: ./update.sh --status" >&2
            exit 1
        fi
        sleep 10
    done
}

### Box side ###
log() { echo "==> [$(date '+%F %T')] $*"; }

# A step failed: the run goes on, but ends in "RESULT: failed".
PROBLEMS=0
problem() {
    PROBLEMS=$((PROBLEMS + 1))
    echo "==> PROBLEM: $*"
}

reboot_needed() {
    [[ -e /run/reboot-required ]] && return 0
    local newest
    newest=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' | sort -V | tail -n1)
    [[ -n $newest && $newest != "$(uname -r)" ]]
}

# Prints problems; returns non-zero if the relay isn't fully up.
health() {
    local bad=0 c state
    state=$(systemctl is-system-running 2>/dev/null || true)
    case $state in
        running) ;;
        degraded) echo "system degraded -- failed units: $(systemctl --failed --no-legend --plain | awk '{print $1}' | xargs)" ;;
        *) echo "system state: $state"; bad=1 ;;
    esac
    for c in traefik tailscale-relay; do
        if [[ $(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null) != true ]]; then
            echo "container $c not running"
            bad=1
        fi
    done
    if ! docker exec tailscale-relay tailscale status --peers=false >/dev/null 2>&1; then
        echo "relay Tailscale (vps-relay-data) not connected"
        bad=1
    fi
    return "$bad"
}

summary() {
    echo "kernel:    $(uname -r)  (up since $(uptime -s))"
    echo "tailscale: $(tailscale version | head -n1)"
    docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
}

# Exit codes: ST_OK, ST_FAILED, ST_RUNNING, ST_NOT_READY (rebooting / coming up).
status() {
    if systemctl is-active --quiet "$UNIT"; then
        echo "update still running"
        return "$ST_RUNNING"
    fi
    if [[ ! -f $LOG ]]; then
        echo "no update log at $LOG"
        return "$ST_FAILED"
    fi

    local result problems
    result=$(grep '^==> RESULT: ' "$LOG" | tail -n1 || true)
    problems=$(sed -n 's/^==> PROBLEM: /  - /p' "$LOG")
    case $result in
        *"RESULT: ok"*) ;;
        *"RESULT: reboot"*)
            if [[ $(stat -c %Y "$LOG") -ge $(date -d "$(uptime -s)" +%s) ]]; then
                echo "--- rebooting ---"
                return "$ST_NOT_READY"
            fi
            if [[ -n $problems ]]; then
                echo "update had problems (and rebooted) -- full log: $LOG"
                echo "$problems"
                return "$ST_FAILED"
            fi
            ;;
        *"RESULT: failed"*)
            echo "update FAILED -- full log: $LOG (previous run: $LOG.prev)"
            [[ -n $problems ]] && echo "$problems"
            return "$ST_FAILED"
            ;;
        *)
            echo "run ended without a result -- see: journalctl -u $UNIT"
            return "$ST_FAILED"
            ;;
    esac

    if ! problems=$(health); then
        if [[ $(cut -d. -f1 /proc/uptime) -lt 300 ]]; then
            echo "--- up $(cut -d. -f1 /proc/uptime)s, still coming up: $(echo "$problems" | paste -sd ';' -) ---"
            return "$ST_NOT_READY"
        fi
        echo "UNHEALTHY after update:"
        echo "$problems"
        summary
        return "$ST_FAILED"
    fi
    [[ $result == *reboot* ]] && echo "rebooted."
    [[ -n $problems ]] && echo "WARNING: $problems"
    echo "update OK, relay healthy."
    summary
    return "$ST_OK"
}

# Tell Healthchecks.io how the night went: checkin <0 = fine> <text>. A ping that
# can't be sent needs no handling: the check alerts when pings stop.
checkin() {
    local key url
    key=$(sed -n 's/^HEALTHCHECKS_PING_KEY=//p' "$DIR/.env" 2>/dev/null | tail -n1)
    if [[ -z $key ]]; then
        echo "no ping sent: HEALTHCHECKS_PING_KEY isn't set in $DIR/.env"
        return 0
    fi
    url=https://hc-ping.com/$key/$CHECK
    if [[ $1 -ne 0 ]]; then url+=/fail; fi
    curl -fsS -m 10 --retry 5 -o /dev/null --data-raw "$2" "$url" ||
        echo "WARNING: could not ping the Healthchecks.io check $CHECK"
}

# 04:30 timer: did tonight's run happen, did it work, and is the relay up now?
# Always exits 0, or this unit itself would count as a failed one from then on.
check() {
    local out rc deadline=$((SECONDS + CHECK_WAIT))
    while :; do
        rc=0
        out=$(
            summary() { :; } # versions and containers are of no use in an alert
            status
        ) || rc=$?
        [[ $rc -eq $ST_RUNNING || $rc -eq $ST_NOT_READY ]] || break
        [[ $SECONDS -lt $deadline ]] || break
        sleep 30
    done
    # A warning is a failed systemd unit.
    if grep -q '^WARNING' <<<"$out"; then rc=1; fi
    if [[ -f $LOG && $(($(date +%s) - $(stat -c %Y "$LOG"))) -gt 3600 ]]; then
        out="tonight's update never ran: the last one was at $(date -r "$LOG" '+%F %T')"$'\n'"$out"
        rc=1
    fi
    echo "$out"
    checkin "$rc" "$out"
}

# Stream the log until the run ends. Ctrl-C exits 130 (= detach).
stream() {
    trap 'exit 130' INT
    if systemctl is-active --quiet "$UNIT"; then
        tail -n 20 -F --pid=$$ "$LOG" 2>/dev/null &
        local tail_pid=$!
        trap 'kill "$tail_pid" 2>/dev/null; exit 130' INT
        while systemctl is-active --quiet "$UNIT"; do sleep 2; done
        sleep 1
        kill "$tail_pid" 2>/dev/null || true
    elif [[ -f $LOG ]]; then
        tail -n 20 "$LOG"
    fi
}

# Start a run in its own transient unit and return. Used directly by the nightly
# timer (--spawn) and by start() below.
spawn() (
    # One at a time, or a second start could move the log of the first away.
    exec 9>"/run/$UNIT.lock"
    flock 9
    if systemctl is-active --quiet "$UNIT"; then
        echo "an update is already running"
        return 0
    fi
    if [[ -f $LOG ]]; then mv -f "$LOG" "$LOG.prev"; fi
    systemd-run --unit="$UNIT" --collect --quiet \
        --setenv=HOME=/root \
        -p StandardOutput="append:$LOG" -p StandardError="append:$LOG" \
        "$SELF" --run "$@"
    echo "started $UNIT -- it keeps running if this session drops (Ctrl-C only detaches)"
)

start() {
    spawn "$@"
    stream
}

### Containers: update, and go back if that broke the relay ###

# The containers don't use the checkout but a copy of its config, in a directory named
# after what's in it. So a pull changes nothing yet, any change makes `up -d` recreate
# Traefik (it wouldn't for a new traefik.yaml at the same path), and going back is
# starting the previous copy.
config_id() {
    (cd "$DIR" && find compose.yaml traefik.yaml traefik -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) |
        sha256sum | cut -c1-16
}

copy_config() {
    local to=$STATE/configs/$1 new=$STATE/configs/.new
    if [[ -d $to ]]; then return 0; fi
    rm -rf "$new"
    install -d -m 0700 "$STATE/configs" "$new"
    cp -R "$DIR/compose.yaml" "$DIR/traefik.yaml" "$DIR/traefik" "$new/"
    mv "$new" "$to"
}

# compose <config id> <arguments>
compose() {
    RELAY_CONFIG=$STATE/configs/$1 docker compose --project-directory "$DIR" -f "$STATE/configs/$1/compose.yaml" "${@:2}"
}

# Prints the given probes that get no answer; returns non-zero if there are any.
probe() {
    local p bad=0
    for p in "$@"; do
        if ! curl -fsS -m 10 -o /dev/null --resolve "${p%%/*}:443:127.0.0.1" "https://$p" 2>/dev/null; then
            echo "${p%%/*} doesn't answer through the relay"
            bad=1
        fi
    done
    return "$bad"
}

# Healthy, answering the given probes, and still so $SETTLE later. $WHY says what's wrong.
wait_healthy() {
    local deadline=$((SECONDS + HEALTH_WAIT))
    while :; do
        if WHY=$(health && probe "$@"); then
            sleep "$SETTLE"
            if WHY=$(health && probe "$@"); then return 0; fi
        fi
        [[ $SECONDS -lt $deadline ]] || return 1
        sleep 10
    done
}

why() { paste -sd ';' - <<<"$WHY"; }

deploy() {
    local id good p working=()
    id=$(config_id)
    good=$(cat "$STATE/last-good" 2>/dev/null || true)
    if [[ $id == "$(cat "$STATE/held" 2>/dev/null)" ]]; then
        problem "held back: this config broke the relay on $(date -r "$STATE/held" '+%F'), so the previous one keeps running until the config changes (to retry it: rm $STATE/held)"
        wait_healthy || problem "relay unhealthy: $(why)"
        return 0
    fi

    # Only what works now can show that the update broke something: the NAS may be down.
    for p in "${PROBES[@]}"; do
        if probe "$p" >/dev/null; then working+=("$p"); fi
    done

    copy_config "$id"
    # Images are pinned by digest, so one that's here already needs no registry.
    if ! compose "$id" pull --policy missing; then
        problem "docker compose pull failed; the running containers are unchanged"
        return 0
    fi
    if ! compose "$id" up -d; then
        WHY="docker compose up failed"
    elif wait_healthy "${working[@]}"; then
        log "relay healthy"
        echo "$id" >"$STATE/last-good"
        rm -f "$STATE/held"
        find "$STATE/configs" -mindepth 1 -maxdepth 1 ! -name "$id" -exec rm -rf {} +
        log "prune images not used by a container (old pinned versions)"
        docker image prune -af || problem "docker image prune failed"
        return 0
    fi

    problem "relay broken after the container update: $(why)"
    if [[ -z $good || $good == "$id" || ! -d $STATE/configs/$good ]]; then
        log "no rollback: there is no earlier config that worked"
        return 0
    fi
    log "rolling back to the last config that worked"
    if ! compose "$good" up -d; then
        problem "ROLLBACK FAILED: docker compose up failed"
    elif ! wait_healthy "${working[@]}"; then
        # Then the new config wasn't to blame, so don't hold it back.
        problem "rolled back, but STILL broken: $(why)"
    else
        echo "$id" >"$STATE/held"
        problem "rolled back to the previous config, which works; the new one is held back until it changes"
    fi
}

run() {
    local reboot=1 apt_ok=1 arg
    for arg in "$@"; do
        if [[ $arg == --no-reboot ]]; then reboot=0; fi
    done
    trap 'rc=$?; if [[ $rc -ne 0 ]]; then echo "==> RESULT: failed (exit $rc)"; fi; exit $rc' EXIT

    export DEBIAN_FRONTEND=noninteractive
    local apt=(apt-get -y -o DPkg::Lock::Timeout=600
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

    log "apt update"
    # Error-Mode: by default an unreachable repo is only a warning, and its updates
    # are silently missing.
    apt+=(-o APT::Update::Error-Mode=any)
    "${apt[@]}" update || { sleep 60; "${apt[@]}" update; } || problem "apt update failed"
    log "apt full-upgrade (Debian, Docker engine, host Tailscale -- SSH may drop here)"
    if "${apt[@]}" full-upgrade; then
        log "apt autoremove"
        { "${apt[@]}" autoremove --purge && "${apt[@]}" autoclean; } || problem "apt autoremove failed"
    else
        apt_ok=0
        problem "apt full-upgrade failed"
    fi

    log "git pull"
    git -C "$DIR" pull --ff-only || problem "git pull failed; used the current checkout"
    log "converge host config (nightly timers, needrestart)"
    "$DIR/host/install.sh" || problem "host/install.sh failed"

    # A half-installed kernel may not boot.
    if [[ $apt_ok -eq 0 && $reboot -eq 1 ]]; then
        reboot=0
        log "no reboot tonight, because the upgrade failed"
    fi

    if [[ $reboot -eq 1 ]] && reboot_needed; then
        log "needrestart skipped: this run reboots at the end"
    else
        log "needrestart: restart services using replaced libraries (tailscaled restart drops SSH)"
        needrestart -r a || problem "needrestart failed"
    fi

    log "docker compose pull + up"
    deploy

    if reboot_needed; then
        if [[ $reboot -eq 1 ]]; then
            log "reboot required (running $(uname -r)) -- rebooting in 5s"
            echo "==> RESULT: reboot"
            sleep 5
            systemctl reboot
            exit 0
        fi
        log "NOTE: a reboot is pending; run 'systemctl reboot' when convenient"
    fi
    log "done"
    if [[ $PROBLEMS -gt 0 ]]; then
        echo "==> RESULT: failed ($PROBLEMS problems)"
        trap - EXIT
        exit 1
    fi
    echo "==> RESULT: ok"
}

### Dispatch ###
case ${1:-} in -h | --help) usage; exit 0 ;; esac

if [[ $(hostname) != vps-relay ]]; then
    client "$@"
fi

[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
SELF=$(readlink -f "$0")
DIR=$(dirname "$SELF")

reject() { echo "unexpected arguments: $*" >&2; usage >&2; exit 2; }

# Strict args: wrappers (e.g. Ghostty's ssh integration) have been seen appending
# their own words to the remote command, which must never start a run.
cmd=${1:-}
if [[ $# -gt 0 ]]; then shift; fi
case $cmd in
    --run | --spawn | --start-stream | "" | --no-reboot)
        for arg in "$@"; do [[ $arg == --no-reboot ]] || reject "$cmd" "$@"; done ;;
    *) [[ $# -eq 0 ]] || reject "$cmd" "$@" ;;
esac
case $cmd in
    --run) run "$@" ;;
    --spawn) spawn "$@" ;; # nightly timer
    --start-stream) start "$@" ;; # laptop-side helpers
    --stream) stream ;;
    --status) status ;;
    --check) check ;; # 04:30 timer
    --follow | --attach | -f) stream; status ;;
    "") start; status ;;
    --no-reboot) start --no-reboot; status ;;
    *) reject "$cmd" ;;
esac
