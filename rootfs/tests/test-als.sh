#!/bin/sh
# Host test for uc-pxx-als and tsx-als. It uses a made-up IIO device, backlight
# and /run/tsx. It checks:
#   - counts to lux (counts x in_illuminance_scale x ALS_SCALE), with the
#     three readings of the tested unit: room 58, covered 1, flashlight 138;
#     the log curve of a board without ALS_CURVE
#   - the real default.conf: ALS_SCALE 4, the stock curve of the factory
#     Android (ALS_CURVE, the Android 9 spline), the floor 16, a user ALS_SCALE
#   - learned points on the stock curve: the file of unit 2 (2026-11-21)
#   - the files als.state and als-level, and AUTO_BRIGHTNESS off
#   - the backlight range from the board file and from the device
#   - a missing sensor, a bad reading, a reload with SIGHUP
#   - the tsx-als command
# The shared module tsx_brightness.py (tsx-linux-common) gives the debounce
# and the learning. The test runs without it (plain light) and, when a
# checkout of tsx-linux-common is next to this repository or TSX_COMMON_DIR
# names one, also with it.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
ALS=$HERE/overlay/usr/local/sbin/uc-pxx-als
TSXALS=$HERE/overlay/usr/local/sbin/tsx-als
INIT=$HERE/overlay/etc/init.d/uc-pxx-als
T=$(mktemp -d); trap 'rm -rf "$T"; kill $BG 2>/dev/null' EXIT
BG=
N=0 F=0
ok()  { N=$((N + 1)); echo "  ok: $*"; }
bad() { F=$((F + 1)); echo "  FAIL: $*"; }
eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
command -v python3 >/dev/null 2>&1 || { echo "SKIPPED: no python3"; exit 0; }

echo "== syntax =="
python3 -I -m py_compile "$ALS" && ok "uc-pxx-als compiles" || bad "uc-pxx-als: py_compile"
find "$HERE/overlay" -name __pycache__ -exec rm -rf {} + 2>/dev/null
busybox sh -n "$TSXALS" && ok "tsx-als passes busybox sh -n" || bad "tsx-als: busybox sh -n"
busybox sh -n "$INIT" && ok "the init script passes busybox sh -n" || bad "the init script: busybox sh -n"
[ -x "$ALS" ] && [ -x "$TSXALS" ] && [ -x "$INIT" ] && ok "the three files are executable" || bad "a file is not executable"

COMMON=${TSX_COMMON_DIR:-$HERE/../../tsx-linux-common}/base/usr/local/lib/tsx
[ -r "$COMMON/tsx_brightness.py" ] || COMMON=

# setup [COUNTS [SCALE]]: a fresh fake system
setup() {   # the made-up backlight has the 4 steps of the old device tree unless a test changes it
	rm -rf "$T/sys" "$T/run" "$T/bl"
	mkdir -p "$T/sys/iio:device0" "$T/run" "$T/bl/backlight/bl0"
	echo jsa1212 > "$T/sys/iio:device0/name"
	echo "${1-58}" > "$T/sys/iio:device0/in_illuminance_raw"
	[ "${2-0.5}" = none ] || echo "${2-0.5}" > "$T/sys/iio:device0/in_illuminance_scale"
	echo 4 > "$T/bl/backlight/bl0/max_brightness"
	: > "$T/board.conf"; : > "$T/kiosk.conf"; : > "$T/sensors.conf"; rm -f "$T/learn.json"
}
# daemon ARGS...: run the daemon for a few passes. LIB: the folder of tsx_brightness.py
daemon() {
	env -i PATH="$PATH" PYTHONDONTWRITEBYTECODE=1 TSX_RUN_DIR="$T/run" TSX_SENSORS_CONF="$T/sensors.conf" TSX_KIOSK_CONF="$T/kiosk.conf" \
		TSX_PANEL_BOARD_CONF="$T/board.conf" TSX_IIO_DIR="$T/sys" TSX_BACKLIGHT_DIR="$T/bl/backlight" \
		TSX_LIB_DIR="${LIB:-$T/nolib}" TSX_LEARN_FILE="$T/learn.json" TSX_IDLED_STATE="$T/idled" \
		UC_PXX_ALS_TICK=0.05 UC_PXX_ALS_LOOPS="${LOOPS:-3}" python3 -I "$ALS" "$@" > "$T/out" 2>&1
}
st() { sed -n "s/^$1 //p" "$T/run/als.state"; }
lvl() { cat "$T/run/als-level" 2>/dev/null; }
# the default.conf of the board, as tsx-hw writes it
cp "$HERE/overlay/etc/tsx/panel-board.d/default.conf" "$T/default.conf"
# the same board without the stock curve and with scale 1: the log curve of
# BRIGHTNESS_NIGHT to BRIGHTNESS_DAY (the UC-P10 default before 2026-11-21)
grep -v -e '^ALS_CURVE' -e '^ALS_SCALE=' "$T/default.conf" > "$T/logcurve.conf"

run_suite() {
echo "== counts to lux: the three readings of the tested unit (the log curve, scale 1) =="
setup 58; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/logcurve.conf" "$T/board.conf"; daemon; eq "$?" "0" "exit 0"
eq "$(st raw)|$(st report)|$(st counts)" "29.00|29.0|58" "room: 58 counts = 29 lux"
eq "$(st auto)|$(st scale)" "on|1.00" "auto on while panel.conf says nothing, scale 1"
eq "$(lvl)" "149" "room: level 149 of 40 to 240"
grep -q 'full at 500 lux' "$T/out" && ok "the log says: the log curve" || bad "log: $(cat "$T/out")"
setup 1; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/logcurve.conf" "$T/board.conf"; daemon
eq "$(st raw)|$(st counts)|$(lvl)" "0.50|1|53" "covered: 1 count = 0.5 lux, near the night level"
setup 138; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/logcurve.conf" "$T/board.conf"; daemon
eq "$(st raw)|$(st counts)|$(lvl)" "69.00|138|177" "flashlight: 138 counts = 69 lux"
setup 4095; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/logcurve.conf" "$T/board.conf"; daemon
eq "$(st raw)|$(lvl)" "2047.50|240" "full scale: 4095 counts = 2047.5 lux, BRIGHTNESS_DAY"
setup 0; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/logcurve.conf" "$T/board.conf"; daemon
eq "$(st raw)|$(lvl)" "0.00|40" "dark: 0 lux, BRIGHTNESS_NIGHT (never 0)"
setup 58; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/logcurve.conf" "$T/board.conf"; echo 'ALS_CURVE="nothing here"' >> "$T/board.conf"; daemon
eq "$(lvl)" "149" "an ALS_CURVE with no pair: the log curve"

echo "== the real default.conf: ALS_SCALE 4 and the stock curve of the factory Android =="
real1() {   # COUNTS [SENSORS]: the real board file, a 255 backlight, a few passes
	setup "$1"; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/default.conf" "$T/board.conf"
	[ -z "${2:-}" ] || printf '%s\n' "$2" > "$T/sensors.conf"
	daemon
}
real1 58; eq "$(st raw)|$(st report)|$(st counts)|$(st scale)" "116.00|116.0|58|4.00" "room: 58 counts = 116 stock lux (scale 4 of the board file)"
real1 58 'ALS_SCALE="1"'; eq "$(st raw)|$(st scale)" "29.00|1.00" "ALS_SCALE of panel.conf wins over the 4 of the board file"
real1 58 'ALS_SCALE="4"'; eq "$(st raw)|$(st scale)" "116.00|4.00" "unit 2: ALS_SCALE 4 set by hand gives the same"
real1 58; grep -q 'ALS_CURVE 10 points' "$T/out" && ok "the log says: ALS_CURVE of 10 points" || bad "log: $(cat "$T/out")"
eq "$(sed -n 's/^AUTO_BRIGHTEN_S=//p; s/^AUTO_DARKEN_S=//p' "$T/default.conf" | tr '\n' ' ')" "4 8 " "the stock debounce: brighter after 4 s, darker after 8 s"
# The stock points (Android lux, = 2 x counts with scale 4): the curve goes through them in both modes.
want="0:16 4:48 12:48 14:77 21:106 28:133 37:164 123:194 181:225 350:255 758:255 8190:255"
got=
for p in $want; do
	lux=${p%%:*}
	real1 "$(awk -v l="$lux" 'BEGIN { printf "%g", l / 2 }')"
	got="$got${got:+ }$lux:$(lvl)"
done
eq "$got" "$want" "the stock points: level 10 at 0 lux is the floor 16, then 48 ... 255, flat above 350 lux"
# NEW: the tsx_brightness.py of the test has the spline and the learning of 2026-11-21
NEW=; [ -n "${LIB:-}" ] && grep -q '^class AndroidSpline' "$LIB/tsx_brightness.py" && NEW=1
if [ -n "${LIB:-}" ] && [ -z "$NEW" ]; then
	real1 1; eq "$(lvl)" "38" "a tsx_brightness.py without the spline: a line in log lux (2 lux = 38)"
	grep -q 'no spline in this tsx_brightness.py' "$T/out" && ok "a tsx_brightness.py without the spline: the log says so" || bad "log: $(cat "$T/out")"
	echo "  SKIPPED: the spline and the learned points (the tsx_brightness.py of $LIB is older)"
elif [ -n "${LIB:-}" ]; then
	real1 1; eq "$(st raw)|$(lvl)" "2.00|34" "covered: 1 count = 2 lux, the Android 9 spline gives 34"
	grep -q ', spline)' "$T/out" && ok "the log says: spline" || bad "log: $(cat "$T/out")"
	real1 15; eq "$(lvl)" "141" "30 lux: the spline gives 141"
	real1 60; eq "$(lvl)" "193" "120 lux: the spline gives 193"
	real1 1; sed -i 's/^ALS_CURVE_SPLINE=on/ALS_CURVE_SPLINE=off/' "$T/board.conf"; daemon
	eq "$(lvl)" "36" "ALS_CURVE_SPLINE=off: a line in log lux (2 lux = 36)"
	# a lux twice in ALS_CURVE: the spline refuses it; the daemon still runs, on a line in log lux
	real1 1; sed -i 's/^ALS_CURVE=.*/ALS_CURVE="0:10 4:48 4:50 12:48 14:77 21:106 28:133 37:164 123:194 181:225 350:255"/' "$T/board.conf"; LOOPS=5 daemon
	[ -s "$T/run/als-level" ] && grep -q 'no spline: ' "$T/out" && ! grep -q 'pass failed' "$T/out" \
		&& ok "a lux twice in ALS_CURVE: no spline, the level is written, no failed pass ($(lvl))" || bad "a lux twice: $(cat "$T/out")"
	# The tsx_brightness.py before the spline (tsx-linux-common 5ae8ce0, the same file as
	# tsx-base 0.3.13_pre20261113 on unit 2): its Curve takes no spline argument. It puts the
	# floor on the points first (0:10 becomes 0:16), so 2 lux gives 38 there.
	COMMON_GIT=$(cd "$LIB/../../../.." 2>/dev/null && pwd)
	if git -C "$COMMON_GIT" cat-file -e 5ae8ce0:base/usr/local/lib/tsx/tsx_brightness.py 2>/dev/null; then
		mkdir -p "$T/oldlib"
		git -C "$COMMON_GIT" show 5ae8ce0:base/usr/local/lib/tsx/tsx_brightness.py > "$T/oldlib/tsx_brightness.py"
		git -C "$COMMON_GIT" show 5ae8ce0:base/usr/local/lib/tsx/tsx_conf.py > "$T/oldlib/tsx_conf.py"
		real1 1; LIB=$T/oldlib daemon
		eq "$(lvl)" "38" "the tsx_brightness.py before the spline: a line in log lux (2 lux = 38)"
		grep -q 'no spline in this tsx_brightness.py' "$T/out" && ok "the tsx_brightness.py before the spline: the log says so" || bad "log: $(cat "$T/out")"
		real1 61.5; LIB=$T/oldlib daemon; eq "$(lvl)" "194" "the tsx_brightness.py before the spline: the stock points stay (123 lux = 194)"
	else
		echo "  SKIPPED: no git history (5ae8ce0) in $COMMON_GIT for the tsx_brightness.py before the spline"
	fi
else
	real1 1; eq "$(st raw)|$(lvl)" "2.00|36" "plain mode: a line in log lux between the stock points (2 lux = 36)"
	grep -q ', no tsx_brightness.py)' "$T/out" && ok "plain mode: the log says no tsx_brightness.py" || bad "log: $(cat "$T/out")"
fi

if [ -n "${LIB:-}" ]; then
echo "== the stock debounce of the board file: 4 s before a brighter light counts =="
setup 1; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/default.conf" "$T/board.conf"
env -i PATH="$PATH" PYTHONDONTWRITEBYTECODE=1 TSX_RUN_DIR="$T/run" TSX_SENSORS_CONF="$T/sensors.conf" TSX_KIOSK_CONF="$T/kiosk.conf" \
	TSX_PANEL_BOARD_CONF="$T/board.conf" TSX_IIO_DIR="$T/sys" TSX_BACKLIGHT_DIR="$T/bl/backlight" \
	TSX_LIB_DIR="$LIB" TSX_LEARN_FILE="$T/learn.json" TSX_IDLED_STATE="$T/idled" \
	UC_PXX_ALS_TICK=0.05 python3 -I "$ALS" > "$T/bg.out" 2>&1 &
BG=$!
sleep 1.5; first=$(lvl)
echo 175 > "$T/sys/iio:device0/in_illuminance_raw"
sleep 2.5; mid=$(lvl)
sleep 3; last=$(lvl)
kill -TERM $BG; wait $BG 2>/dev/null; BG=
[ -n "$first" ] && [ "$first" -lt 60 ] && ok "2 lux: level $first" || bad "2 lux: level '$first'"
eq "$mid|$last" "$first|255" "then 350 lux: still $first after 2.5 s, 255 after 5.5 s"
fi

if [ -n "$NEW" ]; then
echo "== learned points on the stock curve: the file of unit 2 (2026-11-21) =="
learn_one='{"version": 1, "points": [{"lux": 758.0, "frac": 0.30417, "t": 1795320896}]}'
learn_two='{"version": 1, "points": [{"lux": 758.0, "frac": 0.30417, "t": 1795320896}, {"lux": 10.0, "frac": 0.06667, "t": 1795321494}]}'
levels() {   # JSON [SENSORS]: the levels at 0 2 8 30 120 350 758 lux with that file (written before each run)
	got=
	for lux in 0 2 8 30 120 350 758; do
		real1 "$(awk -v l="$lux" 'BEGIN { printf "%g", l / 2 }')" "${2:-}"; printf '%s\n' "$1" > "$T/learn.json"; daemon
		got="$got${got:+ }$lux:$(lvl)"
	done
	echo "$got"
}
# Unit 2 set ALS_SCALE=4 in panel.conf before it learned (HANDOFF 21:10, points 21:14 and later), with
# the old top 240: the file has no basis, so it is converted once: the levels 73 and 16 stay, the lux stays.
got=$(levels "$learn_one" 'ALS_SCALE="4"'); echo "  one point (unit 2, scale 4 in panel.conf): $got"
eq "$(st learned)" "1" "one learned point"
eq "$got" "0:16 2:27 8:32 30:54 120:64 350:73 758:73" "one bright-room point (758 lux, 73 of 240): 73 there, the dim end stays dim (8 lux = 32, not 73)"
python3 - "$T/learn.json" <<'PY' && ok "the file is saved again with the basis top 255, scale 4, the lux and level kept" || bad "the converted file: $(cat "$T/learn.json")"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["basis"] == {"top": 255.0, "scale": 4.0}, d
p = d["points"][0]
assert abs(p["lux"] - 758.0) < 1e-6 and abs(p["frac"] * 255 - 73.0) < 0.01, p
PY
cp "$T/learn.json" "$T/learn.saved"; daemon
cmp -s "$T/learn.json" "$T/learn.saved" && ok "the next start converts nothing (the file stays)" || bad "the file changed again: $(cat "$T/learn.json")"
got=$(levels "$learn_two" 'ALS_SCALE="4"'); echo "  two points (unit 2 now): $got"
eq "$(st learned)" "2" "two learned points"
eq "$got" "0:16 2:16 8:16 30:43 120:57 350:73 758:73" "unit 2 now (and 10 lux at 16): both points hold, the room is between them"
# A unit that learned at the old default scale 1 (no ALS_SCALE in panel.conf, like unit 4): a user set
# 100 (of 240) at 10.5 lux of scale 1, that is 42 stock lux. The point moves to 42 lux and keeps 100.
learn_s1='{"version": 1, "points": [{"lux": 10.5, "frac": 0.41667, "t": 1795300000}]}'
real1 21; printf '%s\n' "$learn_s1" > "$T/learn.json"; daemon
eq "$(lvl)" "100" "a point learned at scale 1: 100 at 42 stock lux (the same light as 10.5 lux at scale 1)"
python3 - "$T/learn.json" <<'PY' && ok "... the file now has lux 42 and the basis scale 4" || bad "the scale-1 file: $(cat "$T/learn.json")"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["basis"] == {"top": 255.0, "scale": 4.0}, d
assert abs(d["points"][0]["lux"] - 42.0) < 1e-3 and abs(d["points"][0]["frac"] * 255 - 100.0) < 0.01, d
PY
real1 5.25; printf '%s\n' "$learn_s1" > "$T/learn.json"; daemon
l=$(lvl); [ "$l" -lt 100 ] && ok "... and at 10.5 stock lux (the old lux) the level is below it ($l)" || bad "10.5 lux: $l"
fi

echo "== the scale =="
setup 58 none; daemon
eq "$(st raw)" "29.00" "no in_illuminance_scale file: 0.5 lux per count"
setup 58 1.0; daemon
eq "$(st raw)" "58.00" "in_illuminance_scale 1.0: 58 lux"
setup 58; echo 'ALS_SCALE="2"' > "$T/sensors.conf"; daemon
eq "$(st raw)|$(st scale)" "58.00|2.00" "ALS_SCALE=2 in sensors.conf"
setup 58; echo 'ALS_SCALE=3' > "$T/board.conf"; daemon
eq "$(st raw)" "87.00" "ALS_SCALE=3 in the board file"
setup 58; echo 'ALS_SCALE=3' > "$T/board.conf"; echo 'ALS_SCALE="2"' > "$T/sensors.conf"; daemon
eq "$(st raw)" "58.00" "ALS_SCALE of panel.conf wins over the board file"
setup 58; echo 'ALS_SCALE=5000' > "$T/sensors.conf"; daemon
eq "$(st raw)" "29.00" "ALS_SCALE out of range: 1"

echo "== AUTO_BRIGHTNESS =="
setup 58; echo 'AUTO_BRIGHTNESS="off"' > "$T/sensors.conf"; echo 3 > "$T/run/als-level"; daemon
eq "$(st auto)" "off" "off: als.state says off"
[ ! -e "$T/run/als-level" ] && ok "off: no als-level" || bad "off: als-level exists"
eq "$(st raw)" "29.00" "off: the light is still reported"
setup 58; echo 'AUTO_BRIGHTNESS="on"' > "$T/sensors.conf"; daemon
eq "$(st auto)" "on" "on: als.state says on"
# the default is on: the key is unset (a fresh panel.conf), empty, or the file is missing
setup 58; : > "$T/sensors.conf"; daemon
eq "$(st auto)" "on" "default: sensors.conf without the key: on"
[ -s "$T/run/als-level" ] && ok "default: als-level is written" || bad "default: no als-level"
setup 58; echo 'AUTO_BRIGHTNESS=""' > "$T/sensors.conf"; daemon
eq "$(st auto)" "on" "default: an empty AUTO_BRIGHTNESS: on"
setup 58; rm -f "$T/sensors.conf"; daemon
eq "$(st auto)" "on" "default: no sensors.conf at all: on"
setup 58; printf 'PRESENCE_WAKE="off"\nALS_SCALE="2"\n' > "$T/sensors.conf"; daemon
eq "$(st auto)" "on" "default: other keys set, AUTO_BRIGHTNESS not: on"
setup 58; grep -q '^AUTO_BRIGHTNESS=' "$HERE/overlay/etc/tsx/panel-board.d/default.conf" \
	&& bad "default.conf sets AUTO_BRIGHTNESS (the user setting decides)" || ok "default.conf leaves AUTO_BRIGHTNESS to the user setting"

echo "== the backlight range =="
setup 4095; printf 'BACKLIGHT_MAX=2\nBACKLIGHT_MIN=1\nBRIGHTNESS_DAY=2\nBRIGHTNESS_NIGHT=1\n' > "$T/board.conf"; daemon
eq "$(lvl)" "2" "BACKLIGHT_MAX=2 in the board file: the top level is 2"
setup 4095; echo 9 > "$T/bl/backlight/bl0/max_brightness"; : > "$T/board.conf"; daemon
eq "$(lvl)" "9" "no board file: the top level is max_brightness of the device"
setup 4095; printf 'BACKLIGHT_MAX=20\nBRIGHTNESS_DAY=20\n' > "$T/board.conf"; daemon
eq "$(lvl)" "4" "the device limit wins over BACKLIGHT_MAX"
setup 4095; rm -rf "$T/bl/backlight/bl0/max_brightness"; : > "$T/board.conf"; daemon
eq "$(lvl)" "255" "no backlight device value: the 255 of the backlight curve"
setup 0; printf 'BACKLIGHT_MAX=4\nBACKLIGHT_MIN=2\nBRIGHTNESS_NIGHT=1\n' > "$T/board.conf"; daemon
eq "$(lvl)" "2" "BACKLIGHT_MIN is the floor"

echo "== the real default.conf: 256 levels, floor 16, the stock curve 16 to 255 =="
real() {   # COUNTS: the real board file with a 255 backlight
	setup "$1"; echo 255 > "$T/bl/backlight/bl0/max_brightness"; cp "$T/default.conf" "$T/board.conf"; LOOPS=${LOOPS:-30} daemon
}
real 4095; eq "$(lvl)" "255" "bright room: the stock top 255"
real 0; eq "$(lvl)" "16" "dark: the floor BACKLIGHT_MIN 16 (the stock 10 is below it)"
real 58; l=$(lvl); [ "$l" -gt 16 ] && [ "$l" -lt 255 ] && ok "116 lux: a level between the ends ($l)" || bad "116 lux: level $l"
real 1; l=$(lvl); [ "$l" -ge 16 ] && ok "2 lux: never below BACKLIGHT_MIN ($l)" || bad "2 lux: level $l"

echo "== the sensor is missing or gives no number =="
setup 58; rm -rf "$T/sys/iio:device0"; daemon; eq "$?" "0" "no device: exit 0"
grep -q 'nothing to do' "$T/out" && ok "no device: says so" || bad "no device: no message"
[ ! -e "$T/run/als.state" ] && ok "no device: no als.state" || bad "no device: als.state"
daemon --probe; eq "$?" "1" "--probe: exit 1 without the sensor"
setup 58; daemon --probe; eq "$?" "0" "--probe: exit 0 with the sensor"
setup 58; echo 'jsa1212x' > "$T/sys/iio:device0/name"; daemon --probe; eq "$?" "1" "another IIO name does not count"
setup ""; daemon; eq "$?" "0" "an empty reading: no crash"
[ ! -e "$T/run/als-level" ] && ok "an empty reading: no als-level" || bad "an empty reading: als-level $(lvl)"
setup abc; daemon; eq "$?" "0" "a reading that is no number: no crash"
[ ! -e "$T/run/als-level" ] && ok "a bad reading: no als-level" || bad "a bad reading: als-level"
daemon --bogus; eq "$?" "2" "a wrong argument: exit 2"

echo "== a reload with SIGHUP =="
setup 58; cp "$T/default.conf" "$T/board.conf"
env -i PATH="$PATH" PYTHONDONTWRITEBYTECODE=1 TSX_RUN_DIR="$T/run" TSX_SENSORS_CONF="$T/sensors.conf" TSX_KIOSK_CONF="$T/kiosk.conf" \
	TSX_PANEL_BOARD_CONF="$T/board.conf" TSX_IIO_DIR="$T/sys" TSX_BACKLIGHT_DIR="$T/bl/backlight" \
	TSX_LIB_DIR="${LIB:-$T/nolib}" TSX_LEARN_FILE="$T/learn.json" TSX_IDLED_STATE="$T/idled" \
	UC_PXX_ALS_TICK=0.05 python3 -I "$ALS" > "$T/bg.out" 2>&1 &
BG=$!
sleep 1
eq "$(st auto)|$(st raw)" "on|116.00" "the daemon runs: auto on, scale 4"
echo 'AUTO_BRIGHTNESS="off"' > "$T/sensors.conf"; echo 'ALS_SCALE="2"' >> "$T/sensors.conf"
kill -HUP $BG; sleep 1
eq "$(st auto)|$(st raw)" "off|58.00" "after SIGHUP: auto off, scale 2"
[ ! -e "$T/run/als-level" ] && ok "after SIGHUP: no als-level" || bad "after SIGHUP: als-level"
echo 'AUTO_BRIGHTNESS="on"' > "$T/sensors.conf"; echo 4095 > "$T/sys/iio:device0/in_illuminance_raw"
kill -HUP $BG; sleep 1
eq "$(st auto)|$(lvl)" "on|4" "after a second SIGHUP: auto on, the level is back"
kill -TERM $BG; wait $BG 2>/dev/null; BG=
[ ! -e "$T/run/als-level" ] && ok "SIGTERM removes als-level" || bad "SIGTERM left als-level"
}

echo "##### without tsx_brightness.py (plain light)"
LIB=
run_suite
if [ -n "$COMMON" ]; then
	echo "##### with tsx_brightness.py from $COMMON"
	LIB=$COMMON
	run_suite
else
	echo "SKIPPED: no tsx-linux-common checkout (set TSX_COMMON_DIR), the run with tsx_brightness.py"
fi

echo "== tsx-als =="
mkdir -p "$T/ctl"
cat > "$T/ctl/tsx-config" <<'S'
#!/bin/sh
echo "tsx-config $*" >> "$(dirname "$0")/calls"
S
chmod +x "$T/ctl/tsx-config"; : > "$T/ctl/calls"
TSX_CONFIG_BIN=$T/ctl/tsx-config sh "$TSXALS" auto off
TSX_CONFIG_BIN=$T/ctl/tsx-config sh "$TSXALS" auto on
eq "$(tr '\n' ';' < "$T/ctl/calls")" "tsx-config set AUTO_BRIGHTNESS off;tsx-config apply;tsx-config set AUTO_BRIGHTNESS on;tsx-config apply;" "auto on|off: set, then apply"
sh "$TSXALS" auto maybe 2>/dev/null; eq "$?" "2" "auto with a wrong word: exit 2"
sh "$TSXALS" bogus 2>/dev/null; eq "$?" "2" "a wrong command: exit 2"
mkdir -p "$T/run2"; printf 'raw 29.00\nauto on\n' > "$T/run2/als.state"
eq "$(TSX_RUN_DIR=$T/run2 sh "$TSXALS" status | head -n 1)" "raw 29.00" "status shows als.state"
TSX_RUN_DIR=$T/none sh "$TSXALS" status 2>/dev/null; eq "$?" "1" "status without the file: exit 1"

echo "$N passed, $F failed"
[ "$F" = 0 ]
