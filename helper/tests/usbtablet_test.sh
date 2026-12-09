#!/bin/bash
# usbtablet_test.sh - PC test of usbtablet.koplugin against a real FIFO.
# Runs in WSL (needs luajit, perl, and a native kusbtab build).
# Usage: tests/usbtablet_test.sh <kusbtab-native> <plugin dir>
#   e.g. tests/usbtablet_test.sh ./build/kusbtab-native ..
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
chk "! grep -q 'raw(  9[01]0,' $o" "two fingers: slot 1 never reaches kusbtab"
chk "seq_ok 'DOWN $(r 300 500)' 'DOWN $(r 305 505)' 'up   $(r 305 505)'" "two fingers: slot 0 stroke intact"
chk "seq_ok 'DOWN $(r 320 520)' 'DOWN $(r 330 520)' 'up   $(r 330 520)'" "frame without ABS_MT_SLOT: applied to slot 0"
chk "[ \$(grep -c 'DOWN $(r 400 600)' $o) -ge 16 ]" "keepalive: finger held 1.5 s: $(grep -c "DOWN $(r 400 600)" "$o") frames"
chk "! grep -q 'silence watchdog' $o" "no pen-up by the 500 ms watchdog anywhere"
chk "seq_ok 'DOWN $(r 450 650)' 'up   $(r 450 650)' 'DOWN $(r 460 660)'" "id replaced in one frame: up, then new down"
chk "seq_ok 'DOWN $(r 470 670)' 'up   $(r 470 670)' 'DOWN $(r 480 680)' && ! grep -q 'raw(  999,' $o" "SYN_DROPPED: pen up, dropped values ignored, new stroke"
chk "! grep -q 'raw(  700,' $o" "contact starting in the EXIT strip: never forwarded"
chk "seq_ok 'DOWN $(r 720 900)' 'DOWN $(r 720 40)' 'up   $(r 720 40)'" "outside start, lift in the strip: forwarded"
chk "seq_ok 'DOWN $(r 740 1000)' 'up   $(r 740 1000)'" "EXIT by a 2nd finger while drawing: pen-up sent before close"
chk "! grep -q 'raw(  6[01]0,' $o" "EXIT strip taps (600,50)/(610,60): never forwarded"
chk "seq_ok 'DOWN $(r 800 1000)' 'up   $(r 800 1000)'" "suspend with finger down: pen-up sent"
chk "seq_ok 'DOWN $(r 1000 1200)' 'up   $(r 1000 1200)'" "inhibited at start: stroke forwarded after uninhibit"
chk "grep -q 'DOWN $(r 1235 1647) -> hid(32767,32767) report 01 01 ff 7f ff 7f' $o" "panel max -> hid 32767 (report bytes)"
chk "grep -q 'up   $(r 1230 1640)' $o" "stop with finger down: pen-up"
chk "seq_ok 'DOWN $(r 530 730)' 'up   $(r 530 730)'" "first contact without X/Y: sent at the seeded (530,730)"
chk "! grep -q 'writer gone' $o" "every stop lifted the pen itself (no 'writer gone' pen-ups)"
chk "grep -q 'SELFTEST FIFO done (0 resyncs, 0 bytes discarded, dropped 0 partial records' $W/err" "kusbtab: 0 resyncs, 0 garbage, 0 partial records: $(grep -o 'SELFTEST FIFO done.*' "$W/err")"
chk "[ \$(grep -c '^ran koplugin' $W/restore.marker) -ge 8 ]" "restore.sh started with tag 'koplugin' ($(grep -c '^ran koplugin' "$W/restore.marker") times)"
sed 's/^/    marker: /' "$W/restore.marker" | head -3
chk "awk '{ split(\$3, a, \"=\"); split(\$4, b, \"=\"); if (a[2] != b[2]) bad = 1 } END { exit bad }' $W/restore.marker" "restore.sh runs in its own session (setsid)"

echo "=== round 8: Start: Mousepad / Start: Tablet (reader: $BIN --selftest --touch-src --tap-click)"
"$BIN" --selftest --touch-src "$F" --tap-click --seconds 10 > "$W/mout" 2> "$W/merr" &
kp=$!
waitfifo
lua modes; rc=$?
kill -TERM $kp 2>/dev/null; wait $kp
chk '[ $rc -eq 0 ]' "lua modes scenario passed"
m=$W/mout
grep -vE '^(touch DOWN|mmove)' "$m" | sed 's/^/    /'
awk '/^mode tablet/ { exit } { print }' "$m" > "$W/m_mouse"
awk '/^mode tablet/ { t = 1; next } t && /^mode / { exit } t' "$m" > "$W/m_tab"
chk "grep -q '^mode mousepad' $W/m_mouse && grep -q '^mode tablet' $m" "kusbtab received both mode records"
chk "[ \$(grep -c '^mbutton DOWN' $W/m_mouse) -eq 1 ] && [ \$(grep -c '^mbutton up' $W/m_mouse) -eq 1 ] && ! grep -q '^button' $W/m_mouse" "mousepad: the tap is one relative click; no absolute button"
chk "[ -z \"\$(awk '/^mbutton/ { exit } /^mmove/ { print }' $W/m_mouse)\" ] && grep -q '^mmove (+' $W/m_mouse" "mousepad: the tap did not move the pointer; the slide moved it right"
chk "grep -q '^button DOWN hid(23878,17905) report 01 01 .*tap: click' $W/m_tab && grep -q '^button up   hid(23878,17905)' $W/m_tab && ! grep -q '^mbutton' $W/m_tab" "tablet: the tap is an absolute click at (900,900)"
chk "grep -q 'SELFTEST FIFO done (0 resyncs, 0 bytes discarded, dropped 0 partial records' $W/merr" "mode frames are not garbage: $(grep -o 'SELFTEST FIFO done.*' "$W/merr")"
grep -E "runtime error|Sanitizer" "$W/merr" && X=$((X+1))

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

rm -rf "$W"
echo "USBTABLET TEST RESULT: $P passed, $X failed"
[ $X -eq 0 ]
