#!/bin/bash
# charge_test.sh - PC tests (WSL, normal user) of the round-9 charging and
# dead-man-feeding parts of restore.sh and setup.sh, on a fake sysfs.
# Nothing here can load modules: KUSBTAB_SYSROOT makes modprobe a dry run,
# and both scripts ignore every KUSBTAB_* hook on the Kindle.
# Usage: tests/charge_test.sh <usb-tablet dir>
SRC=$(cd "${1:-$(dirname "$0")/..}" && pwd)
W=$(mktemp -d /tmp/ktab-chg.XXXX)
P=0; X=0
chk() { if eval "$1"; then P=$((P+1)); echo "PASS: $2"; else X=$((X+1)); echo "FAIL: $2  [$1]"; fi; }

T=$W/state; mkdir -p "$T"
cp "$SRC/restore.sh" "$SRC/setup.sh" "$T/"
R="busybox ash $T/restore.sh"
export KUSBTAB_TMP=$T
DEADF=$T/kusbtab.deadman.pid
LOCK=$T/kusbtab.restore.lock
S=$W/sys
CHG=$S/sys/class/power_supply/bd71827_bat/charging

is_dm() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null && tr '\000' ' ' < "/proc/$1/cmdline" | grep -q kusbtab-deadman; }
kill_all_dm() { pkill -f "[k]usbtab-deadman" 2>/dev/null; sleep 0.3; rm -f "$DEADF"; }

# $1 udc state, $2 ac online, $3 bat status, $4 bound(0/1), $5 gms loaded(0/1),
# $6 CHG_EN (missing|0|1). The file shows what the driver shows:
# (DCIN detect && CHG_EN), DCIN detect = $2. Writes land in it as CHG_EN.
mk_sys() {
	rm -rf "$S"; mkdir -p "$S/sys/class/udc/11211000.usb" "$S/sys/class/power_supply/bd71827_ac" \
		"$S/sys/class/power_supply/bd71827_bat" "$S/proc"
	echo "$1" > "$S/sys/class/udc/11211000.usb/state"
	echo "$2" > "$S/sys/class/power_supply/bd71827_ac/online"
	echo "$3" > "$S/sys/class/power_supply/bd71827_bat/status"
	echo 85 > "$S/sys/class/power_supply/bd71827_bat/capacity"
	if [ "$6" != missing ]; then
		if [ "$2" = 1 ] && [ "$6" = 1 ]; then echo 1; else echo 0; fi > "$CHG"
	fi
	{ echo "USB_UDC_NAME=11211000.usb"; [ "$4" = 1 ] && echo "USB_UDC_DRIVER=g_mass_storage"; } \
		> "$S/sys/class/udc/11211000.usb/uevent"
	{ echo "usb_f_fs 20480 0 - Live 0x0"; [ "$5" = 1 ] && echo "g_mass_storage 16384 0 - Live 0x0"; } > "$S/proc/modules"
	: > "$S/proc/mounts"
}
rr() { KUSBTAB_SYSROOT=$S KUSBTAB_CABLE_WAIT=${CW:-1} $R "$@"; }
M=$T/kusbtab.charge_paused

echo "=== C1. no pause marker, cable out (switch reads 0 = no charger): switch untouched, no settle, success"
mk_sys "not attached" 0 Discharging 1 0 1
rr > $W/o 2>&1; rc=$?
chk '[ $rc -eq 0 ] && grep -q "would run: modprobe" $W/o && [ "$(cat $CHG)" = 0 ] && ! grep -q "charging switched" $W/o' "rc 0, modprobe, switch not written, quiet"
echo "--- C1b. same with CHG_EN 0 left by the thermal driver, no marker: not overridden"
mk_sys "not attached" 0 Discharging 1 0 0
rr > $W/o 2>&1; rc=$?
chk '[ $rc -eq 0 ] && [ "$(cat $CHG)" = 0 ] && ! grep -q "charging switched" $W/o' "switch left alone"
kill_all_dm

echo "=== C2. pause marker present: 1 written before the lock, marker removed"
mk_sys "not attached" 0 "Not charging" 1 0 0
: > "$M"
rr > $W/o 2>&1; rc=$?
sed 's/^/    /' $W/o
chk '[ $rc -eq 0 ] && [ "$(cat $CHG)" = 1 ] && [ ! -e "$M" ]' "rc 0, CHG_EN written 1, marker gone"
chk '[ $(grep -n "charging switched back on (restore start" $W/o | cut -d: -f1) -lt $(grep -n "start (pid" $W/o | cut -d: -f1) ]' "written before 'start (pid ...)' i.e. before the lock"
kill_all_dm

echo "=== C3. marker present, write fails: marker kept, warning; the cable verdict does not use the switch"
mk_sys "not attached" 0 Discharging 1 0 0
: > "$M"; chmod 444 "$CHG"
if ( echo 1 > "$CHG" ) 2>/dev/null; then
	echo "    (running as root: cannot make the file unwritable; C3 skipped)"
else
	rr > $W/o 2>&1; rc=$?
	chk '[ $rc -eq 0 ] && grep -q "WARNING: could not write 1" $W/o && [ -e "$M" ] && grep -q "would run: modprobe" $W/o' "warning, marker kept, restore goes on"
fi
chmod 644 "$CHG"; rm -f "$M"; kill_all_dm

echo "=== C4. marker present, no charging file: marker removed, no file created"
mk_sys "not attached" 0 Discharging 1 0 missing
: > "$M"
rr > $W/o 2>&1; rc=$?
chk '[ $rc -eq 0 ] && grep -q "would run: modprobe" $W/o && [ ! -e $CHG ] && [ ! -e "$M" ]' "rc 0, modprobe, no file, marker gone"
kill_all_dm

echo "=== C4b. 'out' must be read twice, 1 s apart (even with CABLE_WAIT 0)"
mk_sys "not attached" 0 Discharging 1 0 missing
t0=$(date +%s%N)
CW=0 rr > $W/o 2>&1; rc=$?
dt=$(( ($(date +%s%N) - t0) / 1000000 ))
chk '[ $rc -eq 0 ] && grep -q "would run: modprobe" $W/o && [ $dt -ge 1000 ]' "CABLE_WAIT 0: still two readings, modprobe after $dt ms"
mk_sys "not attached" 0 Discharging 1 0 missing
( sleep 0.4; echo 1 > "$S/sys/class/power_supply/bd71827_ac/online" ) &
CW=0 rr > $W/o 2>&1; rc=$?
wait
chk '[ $rc -eq 1 ] && ! grep -q "would run: modprobe" $W/o && grep -q "cable still attached" $W/o' "out, then charger online 0.4 s later: refused at the 2nd reading"
kill_all_dm

echo "=== C5. --arm-deadman and --feed-deadman never touch charging or the marker"
mk_sys configured 1 "Not charging" 0 0 0
: > "$M"
rr --arm-deadman 600 > $W/o 2>&1
chk '[ "$(cat $CHG)" = 0 ] && [ -e "$M" ] && is_dm "$(cat $DEADF)"' "--arm-deadman: switch 0, marker kept, timer running"
rr --feed-deadman 600 > $W/o 2>&1
chk '[ "$(cat $CHG)" = 0 ] && [ -e "$M" ]' "--feed-deadman: switch 0, marker kept"
rm -f "$M"; kill_all_dm
echo "=== C6. --feed-deadman conditions"
mk_sys configured 1 "Not charging" 0 0 1
cp "$(command -v bash)" "$W/kusbtab"           # comm "kusbtab"
"$W/kusbtab" -c "sleep 120; :" & kp=$!
echo $kp > $T/kusbtab.pid
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && grep -q "no live dead-man timer: not feeding" $W/o && [ ! -f $DEADF ]' "no timer: exit 1, nothing armed"
rr --arm-deadman 600 > /dev/null 2>&1; d0=$(cat $DEADF)
rr --feed-deadman 600 > $W/o 2>&1; rc=$?; d1=$(cat $DEADF)
chk '[ $rc -eq 0 ] && is_dm "$d1" && [ "$d1" != "$d0" ] && ! is_dm "$d0"' "all conditions hold: re-armed ($d0 -> $d1)"
echo suspended > "$S/sys/class/udc/11211000.usb/state"
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && grep -q "is not .configured." $W/o && [ "$(cat $DEADF)" = "$d1" ] && is_dm "$d1"' "UDC 'suspended': not fed, same timer"
echo configured > "$S/sys/class/udc/11211000.usb/state"
echo $$ > $T/kusbtab.pid
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && grep -q "no running kusbtab" $W/o && [ "$(cat $DEADF)" = "$d1" ]' "pid file names a non-kusbtab: not fed"
rm -f $T/kusbtab.pid
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && [ "$(cat $DEADF)" = "$d1" ]' "no pid file: not fed"
echo $kp > $T/kusbtab.pid
mkdir "$LOCK"
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && grep -q "a restore is running" $W/o && [ "$(cat $DEADF)" = "$d1" ]' "lock dir with empty pid: not fed"
sh -c 'sleep 30' restore.sh & lp=$!
echo $lp > "$LOCK/pid"
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && [ "$(cat $DEADF)" = "$d1" ]' "lock held by a live restore: not fed"
echo 999999 > "$LOCK/pid"
rr --feed-deadman 600 > $W/o 2>&1; rc=$?
chk '[ $rc -eq 0 ] && [ "$(cat $DEADF)" != "$d1" ]' "stale lock (dead pid): fed"
rr --feed-deadman abc > $W/o 2>&1; rc=$?
chk '[ $rc -eq 2 ]' "bad seconds: exit 2"
kill_all_dm
echo "--- C6b. re-check after re-arming (a restore finishing meanwhile must not leak a timer)"
kill $kp $lp 2>/dev/null; rm -rf "$LOCK"
mkdir -p "$S/sys/kernel/config/usb_gadget"
G=$S/sys/kernel/config/usb_gadget/tab
for case in gone_nogadget gone_gadget lock; do
	"$W/kusbtab" -c "sleep 120; :" & kp=$!
	echo $kp > $T/kusbtab.pid
	rm -rf "$G"; [ $case = gone_gadget ] && mkdir -p "$G"
	rr --arm-deadman 600 > /dev/null 2>&1; d0=$(cat $DEADF)
	# re-arming waits for the old timer to die (>= 1 s): act in that window
	if [ $case = lock ]; then ( sleep 0.3; mkdir "$LOCK" ) & else ( sleep 0.3; kill $kp ) & fi
	rr --feed-deadman 600 > $W/o 2>&1; rc=$?
	wait
	d1=$(cat $DEADF 2>/dev/null)
	case $case in
	gone_nogadget) chk '[ $rc -eq 1 ] && grep -q "helper and gadget gone meanwhile" $W/o && ! is_dm "$d1" && ! is_dm "$d0"' "helper + gadget gone during the feed: the new timer is stopped" ;;
	gone_gadget)   chk '[ $rc -eq 0 ] && is_dm "$d1" && [ "$d1" != "$d0" ]' "helper gone but gadget left: the timer is kept (it will restore)" ;;
	lock)          chk '[ $rc -eq 1 ] && grep -q "a restore started meanwhile" $W/o && ! is_dm "$d1"' "restore lock appears during the feed: the new timer is stopped" ;;
	esac
	kill $kp 2>/dev/null; rm -rf "$LOCK" "$G"; kill_all_dm
done
"$W/kusbtab" -c "sleep 120; :" & kp=$!
sh -c 'sleep 30' restore.sh & lp=$!

echo "=== C7. 'another restore is running' still switches charging on first (marker present)"
mk_sys "not attached" 1 "Not charging" 1 1 0
: > "$M"; mkdir -p "$LOCK"
echo $lp > "$LOCK/pid"
rr > $W/o 2>&1; rc=$?
chk '[ $rc -eq 0 ] && grep -q "another restore is running" $W/o && [ "$(cat $CHG)" = 1 ] && [ ! -e "$M" ]' "exit 0, switch 1, marker gone"
kill $lp 2>/dev/null; rm -rf "$LOCK"
kill $kp 2>/dev/null

echo "=== C8. restore with a fake kusbtab: a pause made during step 1 is undone at step 1c"
mk_sys "not attached" 0 Discharging 1 1 1
# a helper (comm "kusbtab") that ignores SIGTERM: restore waits 5 s, then SIGKILL
cp "$(command -v bash)" "$W/kusbtab"
"$W/kusbtab" -c 'trap "" TERM; while :; do sleep 1; done' & kp=$!
sleep 0.3
echo $kp > $T/kusbtab.pid
# the plugin's tick pauses (marker first, then 0) while restore waits for the helper
( sleep 1; : > "$M"; echo 0 > "$CHG" ) &
rr > $W/o 2>&1; rc=$?
sed 's/^/    /' $W/o
chk '[ "$(cat $CHG)" = 1 ] && [ ! -e "$M" ] && grep -q "charging switched back on (helper stopped" $W/o' "undone at step 1c, marker gone"
kill $kp 2>/dev/null; wait 2>/dev/null
kill_all_dm

echo "=== C9. setup.sh: the switch is not a cable sign; a leftover pause marker refuses; parity"
printf '#!/bin/sh\nexit 0\n' > $T/kusbtab; chmod +x $T/kusbtab
mk_sys "not attached" 0 Discharging 1 1 1
ACT='mounted configfs|insmod|rmmod|created|kusbtab pid|gadget bound|restoring at once|stock gadget is OUT'
KUSBTAB_SYSROOT=$S busybox ash $T/setup.sh configfs > $W/o 2>&1; rc=$?
chk 'grep -q "no cable:" $W/o && grep -q "ERROR: volumd not running" $W/o' "cable out, switch reads 0 (no charger): cable check passes (stops at volumd, none in WSL)"
: > "$M"
okc=0
for stg in preflight configfs ffsmod rehearse stockout gadget helper bind start; do
	KUSBTAB_SYSROOT=$S busybox ash $T/setup.sh $stg synthetic > $W/o 2>&1; rc=$?
	if [ $rc -eq 1 ] && grep -q "kusbtab.charge_paused exists" $W/o && ! grep -qE "$ACT" $W/o; then okc=$((okc+1)); else echo "    $stg: $(tr '\n' '|' < $W/o)"; fi
done
chk '[ $okc -eq 9 ]' "pause marker left: all 9 stages refuse ($okc/9)"
KUSBTAB_SYSROOT=$S busybox ash $T/setup.sh status > $W/o 2>&1
chk 'grep -q "charging switch .0." $W/o && grep -q "pause marker PRESENT" $W/o' "status shows the switch and the marker"
rm -f "$M"
grep -v usbtablet-charge-v2 $T/restore.sh > $W/old_restore.sh
cp $T/restore.sh $W/new_restore.sh; cp $W/old_restore.sh $T/restore.sh
KUSBTAB_SYSROOT=$S busybox ash $T/setup.sh configfs > $W/o 2>&1; rc=$?
chk '[ $rc -eq 1 ] && grep -q "older than round 9" $W/o' "setup.sh refuses a restore.sh without the round-9 marker"
cp $W/new_restore.sh $T/restore.sh
par=0; npar=0
for st in "not attached" configured; do for ac in 0 1; do for bs in Discharging "Not charging" Charging; do for en in 0 1 missing; do
	mk_sys "$st" "$ac" "$bs" 1 1 "$en"
	KUSBTAB_SYSROOT=$S busybox ash $T/setup.sh preflight > $W/o 2>&1
	if grep -q "no cable:" $W/o; then sv=out; else sv=in; fi
	echo 'usb_f_fs 20480 0 - Live 0x0' > $S/proc/modules
	KUSBTAB_SYSROOT=$S KUSBTAB_CABLE_WAIT=0 $R > $W/o2 2>&1
	if grep -q "would run: modprobe" $W/o2; then rv=out; else rv=in; fi
	kill_all_dm
	npar=$((npar+1))
	exp=in; [ "$st" = "not attached" ] && [ $ac = 0 ] && [ "$bs" != Charging ] && exp=out
	if [ $sv = $rv ] && [ $sv = $exp ]; then par=$((par+1)); else echo "    mismatch: st='$st' ac=$ac bs=$bs en=$en setup=$sv restore=$rv expected=$exp"; fi
done; done; done; done
chk '[ $par -eq $npar ] && [ $npar -eq 36 ]' "setup.sh and restore.sh agree (and are right) in $par/$npar cases; the switch never changes the verdict"
echo "=== C10. static: whole-second sleeps, shell syntax"
chk '! grep -nE "sleep +[0-9]*\.[0-9]" $SRC/setup.sh $SRC/restore.sh' "no fractional sleep"
for f in setup.sh restore.sh; do
	chk 'busybox ash -n $SRC/$f && dash -n $SRC/$f' "$f: ash -n and dash -n"
	if command -v shellcheck >/dev/null; then chk 'shellcheck -s sh $SRC/$f' "$f: shellcheck -s sh"; fi
done

pkill -f "[k]usbtab-deadman" 2>/dev/null
rm -rf "$W"
echo "CHARGE TEST RESULT: $P passed, $X failed"
[ $X -eq 0 ]
