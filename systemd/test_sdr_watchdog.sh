#!/usr/bin/env bash
# Checks sdr-watchdog.sh's escalation with docker/uhubctl/systemctl/sleep stubbed
# and a fake /sys, /run and /var (SDR_WATCHDOG_TEST_ROOT).
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
usb=$tmp/sys/bus/usb/devices
mkdir -p "$tmp/bin" "$tmp/sys/block" "$usb/usb1" "$usb/usb3"
for c in uhubctl systemctl sleep; do printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$tmp" > "$tmp/bin/$c"; done
# "docker inspect" says running unless $tmp/stopped exists; other commands are logged.
# shellcheck disable=SC2016 # $1/$* belong to the stub
printf '#!/bin/sh\nif [ "$1" = inspect ]; then [ -f "%s/stopped" ] || echo true; else echo "docker $*" >> "%s/calls"; fi\n' "$tmp" "$tmp" > "$tmp/bin/docker"
# GNU stat's -c, for running this on macOS too.
# shellcheck disable=SC2016 # $3 belongs to the stub
printf '#!/bin/sh\n[ -f "$3" ] && date -r "$3" +%%s\n' > "$tmp/bin/stat"
chmod +x "$tmp"/bin/*

attach() { # PORT SERIAL DRIVER
    local port=$1 serial=$2 driver=$3
    mkdir -p "$usb/$port/$port:1.0"
    echo "$serial" > "$usb/$port/serial"
    ln -sfn "/bus/usb/drivers/$driver" "$usb/$port/$port:1.0/driver"
}
detach() { rm -r "${usb:?}/1-1"; }
run() {
    local times=$1 i
    for ((i = 0; i < times; i++)); do
        PATH="$tmp/bin:$PATH" SDR_WATCHDOG_TEST_ROOT=$tmp SDR_WATCHDOG_ENV=$tmp/env ./sdr-watchdog.sh >> "$tmp/out"
    done
}
reset() { rm -rf "${tmp:?}/calls" "${tmp:?}/out" "${tmp:?}/run" "${tmp:?}/var"; }
count() { # WANT PATTERN [FILE]
    local want=$1 pattern=$2 file=$tmp/${3:-calls} got
    got=$(grep -c -- "$pattern" "$file" 2> /dev/null || true)
    [[ ${got:-0} == "$want" ]] && return
    echo "FAIL line ${BASH_LINENO[0]}: '$pattern' ${got:-0} times, want $want" >&2
    cat "$tmp/calls" "$tmp/out" >&2 || true
    exit 1
}
printf 'SDR_1090_SERIAL="A1090"\nSDR_FLARM_SERIAL=B868 # note\n' > "$tmp/env"

# Both working: nothing happens.
attach 3-2 A1090 usbfs
attach 1-1 B868 usbfs
run 6
count 0 .

# 868 vanishes: power cut at runs 5, 10 and 20, then a reboot at 30.
detach
run 4
count 0 .
run 1
# The working SDR's bus goes off last.
diff - "$tmp/calls" << EOF
uhubctl -e -l 1 -a off
uhubctl -e -l 3 -a off
docker restart ogn-rf
sleep 10
uhubctl -e -l 1 -a on
uhubctl -e -l 3 -a on
EOF
run 24
count 3 "^sleep"
count 0 reboot
run 1
count 1 "systemctl reboot"
# Next boot: it hasn't worked yet, so no more reboots.
rm -r "${tmp:?}/run"
run 35
count 1 "systemctl reboot"
# Nor if it had, as the last one was under 24h ago.
touch "$tmp/run/sdr-watchdog/B868.seen-ok"
run 1
count 1 "systemctl reboot"
# It comes back.
attach 1-1 B868 usbfs
run 2
count 1 "B868: working again" out

# Attached but unclaimed: container restarted, then power cut, never a reboot.
reset
run 1
attach 1-1 B868 dvb_usb_rtl28xxu
run 3
count 1 "docker restart ogn-rf"
run 40
count 4 "docker restart ogn-rf" # once by itself, and with each power cut
count 3 "^sleep"
count 0 reboot
# ...unless its container was stopped on purpose.
reset
touch "$tmp/stopped"
run 10
count 0 .
rm "${tmp:?}/stopped"

# Settings: other thresholds, 0 = off, junk = default, blank serial = not watched.
detach
# shellcheck disable=SC2016 # must not be expanded, here or by the script
printf 'SDR_FLARM_SERIAL=B868\nSDR_WATCHDOG_POWER_AFTER=2\nSDR_WATCHDOG_POWER_CYCLES=1\nSDR_WATCHDOG_POWER_OFF_S=a[$(id)]\nSDR_WATCHDOG_REBOOT_AFTER=0\n' > "$tmp/env"
reset
mkdir -p "$tmp/run/sdr-watchdog"
touch "$tmp/run/sdr-watchdog/B868.seen-ok"
run 40
count 1 "sleep 10"
count 0 reboot

# Never cuts power under a USB disk, or without uhubctl.
reset
ln -s ../devices/platform/usb1/1-2/block/sda "$tmp/sys/block/sda"
run 2
count 0 uhubctl
count 1 "sda is a USB disk" out
rm "${tmp:?}/sys/block/sda" "${tmp:?}/bin/uhubctl"
reset
run 2
count 0 .
count 1 "uhubctl is not installed" out
echo ok
