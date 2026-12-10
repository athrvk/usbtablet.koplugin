#!/bin/bash
# usbtablet_test.sh - PC test of usbtablet.koplugin against a real FIFO.
# Runs in WSL (needs luajit, perl, and a native kusbtab build).
# Usage: tests/usbtablet_test.sh <kusbtab-native> <plugin dir>
#   e.g. tests/usbtablet_test.sh ~/utplug/kusbtab-native ./usbtablet.koplugin
# The reader is `kusbtab --selftest --touch-src` (no USB); its printed
# coordinates are checked here, the plugin-side state by usbtablet_test.lua.
BIN=$1; PLUG=$(cd "$2" && pwd); HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d /tmp/usbtablet-test.XXXX)    # WSL /tmp: drvfs cannot mkfifo
F=$W/kusbtab.fifo
P=0; X=0
chk() { if eval "$1"; then P=$((P+1)); echo "PASS: $2"; else X=$((X+1)); echo "FAIL: $2  [$1]"; fi; }
waitfifo() { for _ in $(seq 1 50); do [ -p "$F" ] && break; sleep 0.1; done; }
cat > "$W/restore.sh" <<EOF
#!/bin/sh
echo "ran \$1 pid=\$\$ sid=\$(cut -d' ' -f6 /proc/\$\$/stat)" >> "$W/restore.marker"
EOF
lua() { luajit "$HERE/usbtablet_test.lua" "$PLUG" "$W" "$@"; }
r() { printf 'raw(%5d,%5d)' "$1" "$2"; }   # kusbtab's selftest format
rx() { r "$@" | sed 's/[()]/\\&/g'; }      # the same, as an extended regex

echo "=== syntax"
for f in "$PLUG/main.lua" "$PLUG/_meta.lua" "$HERE/usbtablet_test.lua"; do
	chk 'luajit -bl "$f" > /dev/null' "luajit -bl $(basename "$f")"
done

echo "=== main run (reader: $BIN --selftest --touch-src)"
"$BIN" --selftest --touch-src "$F" --seconds 25 > "$W/out" 2> "$W/err" &
kp=$!
waitfifo
lua main; rc=$?
chk '[ $rc -eq 0 ]' "lua main scenarios all passed"
kill -TERM $kp 2>/dev/null; wait $kp
o=$W/out
cat "$o" | grep -v "DOWN raw(  400,  600)" | sed 's/^/    /'
echo "    ... ($(grep -c "DOWN raw(  400,  600)" "$o") keepalive lines for (400,600) not shown)"
seq_ok() {  # lines appear in this order
	local last=0 n
	for pat in "$@"; do
		n=$(grep -nF -- "$pat" "$o" | awk -F: -v l=$last '$1 > l { print $1; exit }')
		[ -n "$n" ] || return 1
		last=$n
	done
}
chk "seq_ok 'DOWN $(r 100 300)' 'DOWN $(r 110 310)' 'DOWN $(r 120 320)' 'up   $(r 120 320)'" "stroke: down, 2 moves, up in order"
chk "! grep -qE 'raw\(  9[01][05],' $o" "two pad fingers: the second never reaches kusbtab (either landing order)"
chk "seq_ok 'DOWN $(r 300 500)' 'DOWN $(r 305 505)' 'up   $(r 305 505)'" "two fingers: the first finger's stroke intact"
chk "seq_ok 'DOWN $(r 340 540)' 'DOWN $(r 345 545)' 'up   $(r 345 545)'" "slot 1 landing first: its stroke is the one sent"
chk "seq_ok 'DOWN $(r 320 520)' 'DOWN $(r 330 520)' 'up   $(r 330 520)'" "frame without ABS_MT_SLOT: applied to slot 0"
chk "[ \$(grep -c 'DOWN $(r 400 600)' $o) -ge 16 ]" "keepalive: finger held 1.5 s: $(grep -c "DOWN $(r 400 600)" "$o") frames"
chk "! grep -q 'silence watchdog' $o" "no lift by the 500 ms watchdog anywhere"
chk "seq_ok 'DOWN $(r 450 650)' 'up   $(r 450 650)' 'DOWN $(r 460 660)'" "id replaced in one frame: up, then new down"
chk "seq_ok 'DOWN $(r 470 670)' 'up   $(r 470 670)' 'DOWN $(r 480 680)' && ! grep -q 'raw(  999,' $o" "SYN_DROPPED: lift, dropped values ignored, new stroke"
chk "seq_ok 'DOWN $(r 500 500)' 'DOWN $(r 520 500) -> hid' && grep -qE 'DOWN $(rx 520 500) -> hid\([ 0-9,]+\) report [0-9a-f ]+ ink' $o" "DRAW held: the pad stroke's frames carry ink"
chk "grep -qE 'DOWN $(rx 520 500) -> hid\([ 0-9,]+\) report [0-9a-f ]+\$' $o && seq_ok 'DOWN $(r 540 500)' 'up   $(r 540 500)'" "DRAW released mid-stroke: frames without ink at once"
chk "grep -qE 'DOWN $(rx 610 600) -> .* ink' $o && grep -qE 'DOWN $(rx 620 600) -> hid\([ 0-9,]+\) report [0-9a-f ]+\$' $o && grep -qE 'DOWN $(rx 630 600) -> .* ink' $o" "DRAW locked: ink; locked + DRAW held: no ink; let go: ink again"
chk "grep -qE 'up   raw\([ 0-9,]+\) .*report [0-9a-f ]+\$' $o && ! grep -qE '^fifo  up .* ink' $o" "a lift never carries ink"
chk "[ \$(grep -c '^command click' $o) -eq 1 ]" "Left: exactly one click command (lifted outside or Right: none)"
chk "! grep -q 'raw(  700,  800)' $o && ! grep -qE 'raw\( *[0-9]+, *(139[89]|1[4-9][0-9][0-9])\)' $o" "contacts that start on a button are never forwarded; nothing below the pad (y > 1397)"
chk "seq_ok 'DOWN $(r 720 900)' 'DOWN $(r 1118 1397)' 'up   $(r 1118 1397)'" "pad stroke ending on EXIT: forwarded, clamped to the pad's edge"
chk "seq_ok 'DOWN $(r 740 1000)' 'up   $(r 740 1000)'" "EXIT twice by a 2nd finger while drawing: lift sent before close"
chk "seq_ok 'DOWN $(r 800 1000)' 'up   $(r 800 1000)'" "suspend with finger down: lift sent"
chk "seq_ok 'DOWN $(r 1000 1200)' 'up   $(r 1000 1200)'" "inhibited at start: stroke forwarded after uninhibit"
chk "grep -q 'DOWN $(r 1235 1397) -> hid(32767,32767) report 01 01 ff 7f ff 7f' $o" "pad corner (1235,1397) -> hid 32767 (range records: area 1236 x 1398)"
chk "grep -q 'up   $(r 1230 1390)' $o" "stop with finger down: lift"
chk "seq_ok 'DOWN $(r 530 730)' 'up   $(r 530 730)'" "first contact without X/Y: sent at the seeded (530,730)"
chk "! grep -q 'writer gone' $o" "every stop lifted the pen itself (no 'writer gone' pen-ups)"
chk "grep -q 'SELFTEST FIFO done (0 resyncs, 0 bytes discarded, dropped 0 partial records' $W/err" "kusbtab: 0 resyncs, 0 garbage, 0 partial records: $(grep -o 'SELFTEST FIFO done.*' "$W/err")"
chk "[ \$(grep -c '^ran koplugin' $W/restore.marker) -ge 8 ]" "restore.sh started with tag 'koplugin' ($(grep -c '^ran koplugin' "$W/restore.marker") times)"
sed 's/^/    marker: /' "$W/restore.marker" | head -3
chk "awk '{ split(\$3, a, \"=\"); split(\$4, b, \"=\"); if (a[2] != b[2]) bad = 1 } END { exit bad }' $W/restore.marker" "restore.sh runs in its own session (setsid)"

echo "=== modes: Mouse & draw / Absolute mouse / Pen tablet (reader: $BIN --selftest --touch-src --tap-click)"
"$BIN" --selftest --touch-src "$F" --tap-click --seconds 20 > "$W/mout" 2> "$W/merr" &
kp=$!
waitfifo
lua modes; rc=$?
kill -TERM $kp 2>/dev/null; wait $kp
chk '[ $rc -eq 0 ]' "lua modes scenario passed"
m=$W/mout
grep -vE '^(touch DOWN|mmove|pmove)' "$m" | sed 's/^/    /'
awk '/^mode tablet/ { exit } { print }' "$m" > "$W/m_mouse"
awk '/^mode tablet/ { t = 1; next } t && /^mode / { exit } t' "$m" > "$W/m_tab"
awk '/^mode pen/ { t = 1; next } t && /^mode / { exit } t' "$m" > "$W/m_pen"
chk "grep -q '^mode mousepad' $W/m_mouse && grep -q '^mode tablet' $m && grep -q '^mode pen' $m" "kusbtab received the three mode records"
# Mouse & draw: tap = click; slide moves; DRAW held = button down for the stroke; Left = click
chk "[ \$(grep -c '^mbutton DOWN' $W/m_mouse) -eq 3 ] && [ \$(grep -c '^mbutton up' $W/m_mouse) -eq 3 ] && ! grep -q '^button' $W/m_mouse" "mouse & draw: 3 relative presses (tap, DRAW stroke, Left); no absolute button"
chk "[ -z \"\$(awk '/^mbutton/ { exit } /^mmove/ { print }' $W/m_mouse)\" ] && grep -q '^mmove (+' $W/m_mouse" "mouse & draw: the tap did not move the pointer; the slide moved it right"
chk "grep -q '^mbutton DOWN.*ink: button down' $W/m_mouse && awk '/ink: button down/ { d = 1; next } d && /^mmove/ { m = 1 } d && /^mbutton up/ { exit !m } END { }' $W/m_mouse" "mouse & draw: DRAW held: button down, moves while held, then up"
chk "grep -q '^mbutton DOWN.*Left button: click' $W/m_mouse" "mouse & draw: Left = a click"
X1=$(( 748 * 32767 / 1647 )); Y1=$(( 500 * 32767 / 926 ))
chk "grep -q \"^button DOWN hid(\$(printf '%5d,%5d' $X1 $Y1)) report 01 01 .*tap: click\" $W/m_tab && ! grep -q '^mbutton' $W/m_tab" "absolute mouse (sideways, 16:9 area): the tap clicks at screen (748,500) = hid($X1,$Y1)"
chk "grep -q 'raw(  748,  500)' $W/m_tab" "absolute mouse: area coordinates (rotation applied by the plugin)"
chk "! grep -qE '^(button|mbutton|mmove)' $W/m_pen" "pen: no mouse reports at all in Pen mode"
# pen: hover slide (no tip), tap = tip, DRAW stroke = tip + moves, Right = barrel click, stop = out
chk "awk '/^pen /{ print \$2 }' $W/m_pen | tr '\\n' ' ' | grep -q '^HOVER OUT HOVER TIP HOVER OUT HOVER TIP HOVER OUT HOVER BAR BTIP BAR HOVER OUT HOVER OUT \$'" "pen: slide hovers, tap clicks, DRAW draws, Right = barrel click, stop = out: $(awk '/^pen /{ print $2 }' $W/m_pen | tr '\n' ' ')"
PX=$(( 700 * 32767 / 1647 )); PY=$(( 400 * 32767 / 926 ))
chk "grep -q \"^pen TIP   hid(\$(printf '%5d,%5d' $PX $PY)).*pen tap\" $W/m_pen" "pen: the tap's tip at screen (700,400) = hid($PX,$PY)"
chk "awk '/^pen HOVER/ { h = 1 } /^pen OUT/ { h = 0 } /^pmove/ && h { n++ } END { exit !(n >= 5) }' $W/m_pen" "pen: the hover slide moved the pen with the tip up"
chk "awk '/^pen TIP .*ink/ { t = 1 } t && /^pmove/ { n++ } /^pen HOVER .*tip up/ && t { exit !(n >= 5) }' $W/m_pen" "pen: the DRAW stroke moved with the tip down"
chk "grep -qE '^pen TIP .*report 03 05 .. .. .. .. 00 02' $W/m_pen && grep -qE '^pen BTIP .*report 03 07 .. .. .. .. 00 02' $W/m_pen && grep -qE '^pen OUT .*report 03 00 .. .. .. .. 00 00' $W/m_pen" "pen: report bytes (tip+in-range 05, barrel+tip 07, pressure 512 only with the tip)"
chk "grep -q 'SELFTEST FIFO done (0 resyncs, 0 bytes discarded, dropped 0 partial records' $W/merr" "control and command frames are not garbage: $(grep -o 'SELFTEST FIFO done.*' "$W/merr")"
grep -E "runtime error|Sanitizer" "$W/merr" && X=$((X+1))

echo "=== ui: layouts, hit-tests, rotation, plug phase, menu (reader: --tap-click)"
"$BIN" --selftest --touch-src "$F" --tap-click --seconds 60 > "$W/uout" 2> "$W/uerr" &
kp=$!
waitfifo
LAYOUT_JSON=${LAYOUT_JSON:-} lua ui; rc=$?
kill -TERM $kp 2>/dev/null; wait $kp
chk '[ $rc -eq 0 ]' "lua ui scenario passed"
rm -rf "$W/sys"

echo "=== helper gone mid-stroke (kusbtab ends after 3 s)"
rm -f "$W/restore.marker"
"$BIN" --selftest --touch-src "$F" --seconds 3 > "$W/out2" 2> "$W/err2" &
kp=$!
waitfifo
lua gone; rc=$?
wait $kp
chk '[ $rc -eq 0 ]' "lua gone scenario passed"

echo "=== refusals"
rm -f "$F" "$W/restore.marker"
lua refuse nofifo; chk '[ $? -eq 0 ]' "no FIFO: refused"
mkfifo -m 600 "$F"
lua refuse noreader; chk '[ $? -eq 0 ]' "FIFO without reader (ENXIO): refused"
rm -f "$F"; echo data > "$F"
lua refuse regular; chk '[ $? -eq 0 ] && [ "$(cat "$F")" = data ]' "regular file: refused, untouched"
rm -f "$F"; mkfifo -m 600 "$W/other"; ln -s "$W/other" "$F"
lua refuse symlink; chk '[ $? -eq 0 ]' "symlink to a FIFO: refused"
rm -f "$F" "$W/other"

echo "=== EAGAIN: reader that never reads"
mkfifo -m 600 "$F"
perl -e 'use Fcntl; sysopen(my $f, $ARGV[0], O_RDONLY|O_NONBLOCK) or die "open: $!"; sleep 15' "$F" &
pp=$!
sleep 0.3
lua eagain; chk '[ $? -eq 0 ]' "lua eagain scenario passed"
kill $pp 2>/dev/null; wait $pp 2>/dev/null
rm -f "$F"

echo "=== round 9: USB-only charge limit and dead-man feeding (fake sysfs in $W/sys)"
cp "$BIN" "$W/kusbtab"                       # comm "kusbtab", as on the Kindle
cat > "$W/restore_c.sh" <<EOF
#!/bin/sh
# usbtablet-charge-v2 (fake round-9 restore.sh: only records how it was called)
echo "ran \$1 pid=\$\$" >> "$W/restore.marker"
EOF
rm -f "$W/restore.marker"
"$W/kusbtab" --selftest --touch-src "$F" --tap-click --seconds 60 > "$W/cout" 2> "$W/cerr" &
kp=$!
echo $kp > "$W/kusbtab.pid"
sh -c 'sleep 120; :' kusbtab-deadman &    # a fake live dead-man timer (cmdline marker)
dmp=$!
echo $dmp > "$W/kusbtab.deadman.pid"
waitfifo
lua charge; rc=$?
kill $dmp 2>/dev/null
chk '[ $rc -eq 0 ]' "lua charge scenario passed"
chk "grep -q '^ran --feed-deadman pid' $W/restore.marker" "the plugin called restore.sh --feed-deadman"
chk "! grep -qvE '^ran (koplugin|--feed-deadman) ' $W/restore.marker" "restore.sh only ever called as 'koplugin' or '--feed-deadman'"
kill -TERM $kp 2>/dev/null; wait $kp
grep -E "runtime error|Sanitizer" "$W/cerr" && X=$((X+1))

echo "=== round 10: one-tap start (fake setup.sh/restore.sh in $W/plug_helper)"
ot_prepare() {
	pkill -f "[k]usbtab --selftest --touch-src $W/" 2>/dev/null
	rm -rf "$W/plug_helper" "$W/fakeinput" "$W/sys" "$W/gadget" "$W/kusbtab.restore.lock" "$W/usbtablet.cancel"
	rm -f "$W/calls.log" "$W/fds.log" "$W/setup.sh" "$W/restore.sh" "$W/kusbtab" "$W/kusbtab.pid" "$F" "$W"/usbtablet.stage.* "$W"/.usbtablet.new.*
	mkdir -p "$W/plug_helper" "$W/fakeinput" "$W/sys/sys/class/udc/fake.usb" "$W/sys/sys/class/power_supply/bd71827_ac" "$W/sys/sys/class/power_supply/bd71827_bat"
	echo "not attached" > "$W/sys/sys/class/udc/fake.usb/state"
	printf "USB_UDC_NAME=fake.usb\nUSB_UDC_DRIVER=g_mass_storage\n" > "$W/sys/sys/class/udc/fake.usb/uevent"
	echo 0 > "$W/sys/sys/class/power_supply/bd71827_ac/online"
	echo Discharging > "$W/sys/sys/class/power_supply/bd71827_bat/status"
	: > "$W/fakeinput/event1"; : > "$W/notinput"
	cp "$BIN" "$W/plug_helper/kusbtab"
	cat > "$W/plug_helper/setup.sh" <<'EOF'
#!/bin/sh
# fake setup.sh for the one-tap tests: logs each stage, can fail/sleep
T=$(cd "$(dirname "$0")" && pwd)
st="$1${2:+ $2}"
echo "setup $st" >> "$T/calls.log"
ls -l /proc/$$/fd >> "$T/fds.log" 2>&1
n=$(grep -cx "setup $st" "$T/calls.log")
if [ "$OT_FAIL" = "$1" ] || [ "$OT_FAIL" = "$1#$n" ]; then
	echo "setup.sh $1: ERROR: ${OT_MSG:-fake failure at $1}" >&2
	echo "setup.sh $1: stopped. Undo anything with: sh /tmp/restore.sh" >&2
	exit 1
fi
[ "$OT_SLEEP" = "$1" ] && sleep "${OT_SLEEPS:-3}"
case "$1" in
helper)
	"$T/kusbtab" --selftest --touch-src "$T/kusbtab.fifo" --tap-click --seconds 40 > "$T/kout" 2> "$T/kerr" &
	echo $! > "$T/kusbtab.pid"
	n=0; while [ ! -p "$T/kusbtab.fifo" ] && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
	;;
esac
echo "setup $st-done" >> "$T/calls.log"
exit 0
EOF
	cat > "$W/plug_helper/restore.sh" <<'EOF'
#!/bin/sh
# usbtablet-charge-v2 (fake restore.sh for the one-tap tests)
T=$(cd "$(dirname "$0")" && pwd)
# feeding the dead-man (the plugin does it once the UDC reads configured): no restore
[ "$1" = "--feed-deadman" ] && { echo "feed $2" >> "$T/calls.log"; exit 0; }
echo "restore $1" >> "$T/calls.log"
p=$(cat "$T/kusbtab.pid" 2>/dev/null)
[ -n "$p" ] && kill -TERM "$p" 2>/dev/null
rm -f "$T/kusbtab.fifo" "$T/kusbtab.pid"
exit 0
EOF
	(cd "$W/plug_helper" && sha256sum kusbtab setup.sh restore.sh > helper.sha256)
}
otlua() { lua onetap "$1"; }
stages() { grep '^setup ' "$W/calls.log" 2>/dev/null | grep -v -- '-done$' | sed 's/^setup //' | tr '\n' ',' ; }
ALL="preflight,deadman,configfs,ffsmod,stockout,gadget,helper fifo,bind,deadman,"

ot_prepare; otlua ok; chk '[ $? -eq 0 ]' "onetap ok: lua passed"
chk '[ "$(stages)" = "$ALL" ]' "onetap ok: all 9 stages in order, once each (double tap ignored): $(stages)"
chk "! grep -q fakeinput $W/fds.log && grep -q notinput $W/fds.log" "onetap: KOReader's input fd is not inherited by the stages (a non-input fd is: the check works)"
chk "[ \"\$(grep '^restore' $W/calls.log | head -n 1)\" = 'restore koplugin-deadman' ]" "onetap ok: no restore before the dead-man's (the session end's restore comes after it)"
chk "[ -x $W/kusbtab ] && cmp -s $W/setup.sh $W/plug_helper/setup.sh && cmp -s $W/restore.sh $W/plug_helper/restore.sh && ! ls $W/.usbtablet.new.* >/dev/null 2>&1" "onetap ok: helper files copied to tmp, kusbtab executable, no temp copies left"

for fs in preflight deadman configfs ffsmod stockout gadget helper bind "deadman#2"; do
	ot_prepare; OT_FAIL="$fs" otlua fail; chk '[ $? -eq 0 ]' "onetap fail at $fs: lua passed"
	s=${fs%#2}
	last=$(stages | tr ',' '\n' | grep -v '^$' | tail -n 1)
	chk "[ \"$last\" = \"$s\" ] || [ \"$last\" = \"$s fifo\" ]" "onetap fail at $fs: no stage after it (last '$last')"
	chk "[ \"\$(tail -n 1 $W/calls.log)\" = 'restore koplugin' ]" "onetap fail at $fs: restore.sh ran after the failed stage"
done
ot_prepare; OT_FAIL=preflight OT_MSG="UDC state is 'configured', need 'not attached' (unplug the cable)" OT_WANT="Unplug the cable, then tap again" otlua fail
chk '[ $? -eq 0 ]' "onetap: preflight's cable error -> 'Unplug the cable, then tap again'"
ot_prepare; echo corrupt >> "$W/plug_helper/setup.sh"; OT_NORESTORE=1 OT_WANT="do not match helper.sha256" otlua fail
chk '[ $? -eq 0 ]' "onetap: a corrupt helper file is refused (checksum)"
chk '[ -z "$(stages)" ] && [ ! -e $W/setup.sh ]' "onetap: checksum failure: no stage ran, nothing put in place"

ot_prepare; echo 1 > "$W/sys/sys/class/power_supply/bd71827_ac/online"; otlua cable; chk '[ $? -eq 0 ]' "onetap: cable in -> refused before anything runs"

for c in cancel suspend; do
	ot_prepare; OT_SLEEP=configfs OT_SLEEPS=3 otlua $c; chk '[ $? -eq 0 ]' "onetap $c: lua passed"
	chk "awk '/^setup configfs-done/ { d = NR } /^restore koplugin-cancel/ { r = NR } END { exit !(d && r > d) }' $W/calls.log" "onetap $c: restore.sh only after the running stage ended"
	chk "! grep -q '^setup ffsmod' $W/calls.log" "onetap $c: no further stage"
done

ot_prepare; OT_SLEEP=ffsmod OT_SLEEPS=31 OT_TIMEOUT=2 otlua timeout; chk '[ $? -eq 0 ]' "onetap timeout: lua passed"
chk "! grep -q '^setup ffsmod-done' $W/calls.log && ! pgrep -f '^sleep 31\$' >/dev/null" "onetap timeout: the hung stage was killed (process group) before restore.sh"

ot_prepare; OT_SLEEP=configfs OT_SLEEPS=3 otlua recancel; chk '[ $? -eq 0 ]' "onetap recancel (cancel, then Start at once): lua passed"
chk "awk '/^setup configfs-done/ && !d { d = NR } /^restore koplugin-cancel/ { c = NR } /^restore koplugin-setup/ { s = NR } /^setup preflight\$/ { p[++np] = NR } END { exit !(d && c > d && s > c && np == 2 && p[2] > s) }' $W/calls.log" "onetap recancel: old stage ends, then the old waiter's restore, then the new run's restore, then its stages"
chk "! awk '/^setup preflight\$/ { n++ } n == 2 && !b && /^restore/ { bad = 1 } /^setup bind-done/ { b = 1 } END { exit !bad }' $W/calls.log" "onetap recancel: no restore runs during the second setup"
chk '[ ! -e $W/usbtablet.cancel ] && ! ls $W/usbtablet.stage.* >/dev/null 2>&1' "onetap recancel: cancel dir and stage files cleaned up"
ot_prepare; mkdir "$W/usbtablet.cancel"; echo 1 > "$W/usbtablet.cancel/pid"; otlua stalecancel; chk '[ $? -eq 0 ] && [ ! -e $W/usbtablet.cancel ]' "onetap: a stale cancel dir (pid 1 is no cancel waiter) is removed, not waited on"
ot_prepare; OT_SLEEP=configfs OT_SLEEPS=3 OT_TIMEOUT=10 otlua clock; chk '[ $? -eq 0 ]' "onetap: stage timeout counts polls, a wall-clock jump (+1 day) does not time a stage out"
ot_prepare; cp "$BIN" "$W/kusbtab"
"$W/kusbtab" --selftest --touch-src "$F" --tap-click --seconds 20 > "$W/rout" 2> "$W/rerr" &
rp=$!; waitfifo
otlua running; chk '[ $? -eq 0 ]' "onetap running: lua passed"
chk '[ ! -e $W/calls.log ]' "onetap running: no setup stage, no restore before stop"
kill $rp 2>/dev/null; wait $rp 2>/dev/null

for c in plug plugcancel plugcfg; do
	ot_prepare; otlua $c; chk '[ $? -eq 0 ]' "onetap $c: lua passed"
	chk '[ "$(stages)" = "$ALL" ] && [ "$(grep -c "^restore" $W/calls.log)" -eq 1 ]' "onetap $c: all stages, then one restore at the end"
done
ot_prepare; mkfifo -m 600 "$F"; otlua dirty; chk '[ $? -eq 0 ]' "onetap dirty: lua passed"
chk "[ \"\$(head -n 1 $W/calls.log)\" = 'restore koplugin-setup' ] && [ \"\$(stages)\" = \"$ALL\" ]" "onetap dirty (stale FIFO): restore.sh first, then all stages"
pkill -f "[k]usbtab --selftest --touch-src $W/" 2>/dev/null

ot_prepare; (cd "$W" && OT_REL=1 otlua ok); chk '[ $? -eq 0 ]' "onetap: relative helper dir (KOReader loads plugins by a relative path): lua passed"
chk '[ "$(stages)" = "$ALL" ]' "onetap relative dir: all 9 stages ran"
pkill -f "[k]usbtab --selftest --touch-src $W/" 2>/dev/null

# the same one-tap commands with busybox applets first on PATH (as on the
# Kindle: sh = ash, setsid, sha256sum, sed, cp, mv, kill builtin, ...)
if command -v busybox >/dev/null 2>&1; then
	echo "=== round 10: one-tap with busybox applets ($(busybox | head -n 1 | cut -c1-40))"
	BB="$W/bb"
	otbb() { PATH="$BB:$PATH" lua onetap "$1"; }
	bbprep() { ot_prepare; rm -rf "$BB"; mkdir -p "$BB"; for a in sh setsid sha256sum sed cp mv chmod sleep kill cat rm ls grep cmp tr head tail cut awk mkdir pwd dirname; do ln -s "$(command -v busybox)" "$BB/$a"; done; }
	bbprep; otbb ok; chk '[ $? -eq 0 ] && [ "$(stages)" = "$ALL" ]' "busybox: onetap ok, all stages"
	bbprep; OT_FAIL=gadget otbb fail; chk '[ $? -eq 0 ]' "busybox: failure at gadget -> restore, error shown"
	bbprep; echo corrupt >> "$W/plug_helper/kusbtab"; OT_NORESTORE=1 OT_WANT="do not match helper.sha256" otbb fail; chk '[ $? -eq 0 ]' "busybox: corrupt kusbtab refused by sha256sum -c"
	bbprep; OT_SLEEP=configfs OT_SLEEPS=3 otbb cancel; chk "[ \$? -eq 0 ] && awk '/^setup configfs-done/ { d = NR } /^restore koplugin-cancel/ { r = NR } END { exit !(d && r > d) }' $W/calls.log" "busybox: cancel waits for the stage, then restore"
	bbprep; OT_SLEEP=ffsmod OT_SLEEPS=31 OT_TIMEOUT=2 otbb timeout
	chk "[ \$? -eq 0 ] && ! grep -q '^setup ffsmod-done' $W/calls.log && ! pgrep -f '^sleep 31\$' >/dev/null" "busybox: timeout kills the stage's process group (kill -TERM -PGID in ash), then restore"
	pkill -f "[k]usbtab --selftest --touch-src $W/" 2>/dev/null
else
	echo "SKIP: no busybox for the busybox one-tap run"
fi

rm -rf "$W"
echo "USBTABLET TEST RESULT: $P passed, $X failed"
[ $X -eq 0 ]
