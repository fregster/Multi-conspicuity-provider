#!/usr/bin/env bash
# Run every minute by sdr-watchdog.timer. Each SDR with a serial in .env must be
# attached and claimed by its decoder (interface 0 bound to usbfs). While one
# isn't, escalates, counting consecutive runs (0 turns a step off):
#   SDR_WATCHDOG_RESTART_AFTER  attached but unclaimed: restart its container
#   SDR_WATCHDOG_POWER_AFTER    cut USB power for SDR_WATCHDOG_POWER_OFF_S; again
#                               at 2x, 4x... up to SDR_WATCHDOG_POWER_CYCLES times
#   SDR_WATCHDOG_REBOOT_AFTER   not attached: reboot - only if it worked earlier
#                               this boot, and once per SDR_WATCHDOG_REBOOT_GAP_H
# Added after a hung SDR (descriptor read error -110) went unnoticed for 15 days
# (2026-12); cutting USB power fixed it. A Pi 5 only drops power once every port
# is off, so the healthy SDR blips too.
set -uo pipefail

ENV_FILE=${SDR_WATCHDOG_ENV:-.env}
ROOT=${SDR_WATCHDOG_TEST_ROOT:-} # test_sdr_watchdog.sh points this at a fake filesystem
RUN=$ROOT/run/sdr-watchdog
LAST_REBOOT=$ROOT/var/lib/sdr-watchdog/last-reboot
mkdir -p "$RUN" "${LAST_REBOOT%/*}"

# .env is read key by key, never sourced: this runs as root.
setting() { grep -m1 "^$1=" "$ENV_FILE" | cut -d= -f2- | sed 's/[[:space:]]#.*//' | tr -d "\"'[:space:]"; }
number() {
    local v
    v=$(setting "$1")
    if [[ $v =~ ^[0-9]{1,6}$ ]]; then echo "$((10#$v))"; else echo "$2"; fi
}
RESTART_AFTER=$(number SDR_WATCHDOG_RESTART_AFTER 3)
POWER_AFTER=$(number SDR_WATCHDOG_POWER_AFTER 5)
POWER_CYCLES=$(number SDR_WATCHDOG_POWER_CYCLES 3)
POWER_OFF_S=$(number SDR_WATCHDOG_POWER_OFF_S 10)
REBOOT_AFTER=$(number SDR_WATCHDOG_REBOOT_AFTER 30)
REBOOT_GAP_H=$(number SDR_WATCHDOG_REBOOT_GAP_H 24)

# The sysfs directory of the USB device with this serial. Skips root hubs (usb1):
# reading theirs blocks while the kernel retries a hung device.
device() {
    local f
    f=$(grep -lsxF -- "$1" "$ROOT"/sys/bus/usb/devices/[0-9]*-*/serial | head -n1)
    [[ -n $f ]] && echo "${f%/serial}"
}

running() { [[ $(docker inspect -f '{{.State.Running}}' "$1" 2> /dev/null) == true ]]; }

hubs=()
set_power() {
    local bus
    for bus in "${hubs[@]}"; do uhubctl -e -l "$bus" -a "$1" > /dev/null; done
}
power_cycle() {
    local d bus s busy=" "
    for d in "$ROOT"/sys/block/*; do
        if [[ $(readlink "$d") == */usb* ]]; then
            echo "not cutting USB power: ${d##*/} is a USB disk"
            return
        fi
    done
    if ! command -v uhubctl > /dev/null; then
        echo "can't cut USB power: uhubctl is not installed"
        return
    fi
    # Buses with a working SDR go off last: a hung device can block uhubctl for minutes.
    for s in "$SERIAL_1090" "$SERIAL_FLARM"; do
        d=$(device "$s") && d=${d##*/} && busy+="${d%%-*} "
    done
    for d in "$ROOT"/sys/bus/usb/devices/usb*; do
        bus=${d##*/usb}
        if [[ $busy == *" $bus "* ]]; then hubs+=("$bus"); else hubs=("$bus" "${hubs[@]}"); fi
    done
    trap 'set_power on' EXIT # even if stopped halfway
    set_power off
    # A running ogn-rf that lost its SDR opens any other it finds, so it could take
    # the 1090 one before readsb does. Restarted, its entrypoint waits for its own.
    if running ogn-rf; then docker restart ogn-rf > /dev/null; fi
    sleep "$POWER_OFF_S"
    exit
}

# True on runs POWER_AFTER, 2x, 4x... (POWER_CYCLES of them).
power_due() {
    local n=$1 at=$POWER_AFTER i
    for ((i = 0; at > 0 && i < POWER_CYCLES; i++, at *= 2)); do ((n == at)) && return; done
    return 1
}

reboot_due() {
    local n=$1 serial=$2 last
    ((REBOOT_AFTER > 0 && n >= REBOOT_AFTER)) && [[ -f $RUN/$serial.seen-ok ]] || return 1
    last=$(stat -c %Y "$LAST_REBOOT" 2> /dev/null || echo 0)
    (($(date +%s) - last >= REBOOT_GAP_H * 3600))
}

check() {
    local serial=$1 container=$2 dev problem n
    [[ $serial =~ ^[A-Za-z0-9._-]+$ ]] || return 0 # not set: nothing to look for
    if ! dev=$(device "$serial"); then
        problem="not attached"
    elif [[ $(readlink "$dev/${dev##*/}:1.0/driver") == */usbfs ]]; then
        [[ ! -f $RUN/$serial.fails ]] || echo "$serial: working again"
        rm -f "${RUN:?}/${serial:?}.fails"
        touch "$RUN/$serial.seen-ok"
        return
    elif running "$container"; then
        problem="attached but not in use by $container"
    else
        rm -f "${RUN:?}/${serial:?}.fails" # decoder stopped on purpose
        return
    fi

    n=$(($(cat "$RUN/$serial.fails" 2> /dev/null || echo 0) + 1))
    echo "$n" > "$RUN/$serial.fails"
    ((n > 1)) || echo "$serial: $problem"
    if [[ $problem == "not attached" ]] && reboot_due "$n" "$serial"; then
        echo "$serial: $problem ($n runs) - rebooting"
        touch "$LAST_REBOOT"
        systemctl reboot
        exit
    elif power_due "$n"; then
        echo "$serial: $problem ($n runs) - cutting USB power for ${POWER_OFF_S}s"
        power_cycle
    elif ((n == RESTART_AFTER)) && [[ $problem != "not attached" ]]; then
        echo "$serial: $problem ($n runs) - restarting $container"
        docker restart "$container" > /dev/null
    fi
}

SERIAL_1090=$(setting SDR_1090_SERIAL)
SERIAL_FLARM=$(setting SDR_FLARM_SERIAL)
check "$SERIAL_1090" ultrafeeder
check "$SERIAL_FLARM" ogn-rf
