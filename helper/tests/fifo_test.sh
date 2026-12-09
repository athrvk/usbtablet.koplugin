#!/bin/bash
# fifo_test.sh - PC-only integration test of `kusbtab --selftest --touch-src`.
# Usage: tests/fifo_test.sh "<kusbtab command>" <fifo_feed binary> [nocpu]
#   e.g. tests/fifo_test.sh ./build/kusbtab-native ./build/fifo_feed
#        tests/fifo_test.sh "qemu-arm ./build/kusbtab" ./build/fifo_feed nocpu
# Checks: scaled coordinates, partial writes, garbage resync (also with zero
# timestamps: the round-5 review case), pen-up when the writer dies
# mid-stroke, 500 ms silence watchdog, keepalive, no busy loop while no
# writer is connected (utime+stime over 3 s and 5 s), FIFO removed on exit
# (timeout and SIGTERM), refusal of a non-FIFO path, stale FIFO replaced,
# and (round 6) the reopen path: a symlink or regular file swapped in while
# running is refused (and left alone at exit), an unlinked FIFO is logged
# once (not every second) without a busy loop.
BIN=$1; FEED=$2; NOCPU=$3
W=$(mktemp -d /tmp/kusbtab-fifotest.XXXX)
F=$W/kusbtab.fifo
P=0; X=0
chk() { if eval "$1"; then P=$((P+1)); echo "PASS: $2"; else X=$((X+1)); echo "FAIL: $2  [$1]"; fi; }
ticks() { awk '{ print $14 + $15 }' "/proc/$1/stat" 2>/dev/null; }
waitfifo() { for i in $(seq 1 50); do [ -p "$F" ] && break; sleep 0.1; done; }

echo "=== main run: $BIN"
$BIN --selftest --touch-src "$F" --seconds 22 > "$W/out" 2> "$W/err" &
kp=$!
waitfifo
chk '[ -p "$F" ]' "FIFO created"
chk '[ "$(stat -c %a "$F")" = 600 ]' "FIFO mode 0600 ($(stat -c %a "$F" 2>/dev/null))"
# the process that does the work (for qemu-arm, the qemu process itself)
pid=$kp
if [ -z "$NOCPU" ]; then
	t0=$(ticks $pid); sleep 3; t1=$(ticks $pid)
	chk '[ $((t1 - t0)) -le 3 ]' "idle, no writer yet: $((t1 - t0)) ticks CPU in 3 s"
else
	sleep 1
fi
for s in stroke partial garbage die stall keepalive zerots stray; do
	echo "--- $s"; echo "#$s" >> "$W/marks"
	$FEED "$F" $s || echo "feeder $s failed"
	sleep 0.4
done
if [ -z "$NOCPU" ]; then
	t0=$(ticks $pid); sleep 5; t1=$(ticks $pid)
	chk '[ $((t1 - t0)) -le 3 ]' "idle after writers exited (reopened FIFO): $((t1 - t0)) ticks CPU in 5 s"
fi
wait $kp; rc=$?
cat "$W/out"
chk '[ $rc -eq 0 ]' "selftest exit 0"
chk '[ ! -e "$F" ]' "FIFO removed at the end"
o=$W/out
chk 'grep -q "DOWN raw(    0,    0) -> hid(    0,    0)" $o' "stroke: down at (0,0)"
chk 'grep -q "DOWN raw(  617,  823) -> hid(16370,16373)" $o' "stroke: (617,823) -> (16370,16373)"
chk 'grep -q "DOWN raw( 1235, 1647) -> hid(32767,32767) report 01 01 ff 7f ff 7f" $o' "stroke: max -> 32767 + report bytes"
chk 'grep -q "up   raw( 1235, 1647) -> hid(32767,32767) report 01 00 ff 7f ff 7f$" $o' "stroke: up frame"
chk 'grep -q "DOWN raw(  100, 1600) -> hid( 2653,31831)" $o' "partial: frame cut into 3 writes reassembled"
chk 'grep -q "up   raw(  100, 1600) -> hid( 2653,31831) report 01 00" $o' "partial: 1-byte writes reassembled"
chk 'grep -q "DOWN raw(  200,  200)" $o' "garbage: stream resynced"
chk 'grep -q "up   raw(  200,  200).*report 01 00" $o' "garbage: up after resync"
chk 'grep -q "up   raw(  310,  310).*FIFO writer gone" $o' "die: pen-up when the writer exits mid-stroke"
chk 'grep -q "up   raw(  400,  400).*silence watchdog (no FIFO record for 500 ms)" $o' "stall: pen-up by the 500 ms silence watchdog"
chk '[ $(grep -c "DOWN raw(  500,  500)" $o) -ge 9 ] && ! grep "(  500,  500)" $o | grep -q watchdog' "keepalive: 100 ms frames keep the pen down"
chk 'grep -q "up   raw(  500,  500).*report 01 00" $o' "keepalive: up"
chk '! grep -q "silence watchdog" <(grep -v "(  400,  400)" $o)' "watchdog fired only in the stall scenario"
chk 'grep -q "DOWN raw(  600,  600)" $o' "zerots: zero-timestamp frames accepted"
chk '[ $(grep -c "DOWN raw(  70[1-6],  700)" $o) -eq 6 ] && ! grep -q "DOWN raw(  700,  700)" $o' "zerots: 8 stray zero bytes: the frame they hit is lost, all 6 later strokes seen ($(grep -c "DOWN raw(  70[1-6],  700)" $o)/6)"
chk 'grep -q "DOWN raw(  810,  800)" $o && grep -q "DOWN raw(  820,  800)" $o && ! grep -q "DOWN raw(  800,  800)" $o' "stray: 3 stray bytes: next frame after the drain applied"
chk 'grep -q "SELFTEST FIFO done (3 resyncs, .* dropped 0 partial records" $W/err' "3 resyncs (garbage, zerots, stray), no partial dropped: $(grep -o 'SELFTEST FIFO done.*' $W/err)"
grep -E "ERROR|runtime error|Sanitizer" "$W/err" && X=$((X+1))

echo "=== round 8: --tap-click, Tablet then Mousepad (mode control frames)"
$BIN --selftest --touch-src "$F" --tap-click --seconds 12 > "$W/tout" 2> "$W/terr" &
kp=$!
waitfifo
$FEED "$F" tablet || echo "feeder tablet failed"
sleep 0.3
$FEED "$F" mousepad || echo "feeder mousepad failed"
wait $kp; rc=$?
o=$W/tout
sed 's/^/    /' "$o" | grep -v "^    touch DOWN" | grep -v "^    mmove" | head -60
echo "    ($(grep -c '^touch DOWN' "$o") 'touch DOWN' and $(grep -c '^mmove' "$o") 'mmove' lines not shown)"
chk '[ $rc -eq 0 ] && [ ! -e "$F" ]' "tap-click selftest: exit 0, FIFO removed"
# tablet part: lines between "mode tablet" and the next "mode mousepad"
sed -n '/^mode tablet/,/^mode mousepad/p' "$o" > "$W/tab"
awk '/^mode tablet/ { tab = 1 } tab && /^mode mousepad/ { m = 1 } m' "$o" > "$W/mouse"
chk '[ "$(head -n 1 "$o")" = "mode mousepad" ] || grep -q "^mode tablet" "$o"' "mode lines printed"
chk '[ $(grep -c "^button DOWN" "$W/tab") -eq 4 ] && [ $(grep -c "^button up" "$W/tab") -eq 4 ]' "tablet: 4 presses, 4 releases ($(grep -c '^button DOWN' "$W/tab")/$(grep -c '^button up' "$W/tab"))"
chk '[ $(grep "^button DOWN hid( 7959, 5968) report 01 01 17 1f 50 17" "$W/tab" | grep -c "<- tap: click") -eq 1 ]' "tablet tap: press at the landing point (300,300) -> hid(7959,5968), report bytes"
chk 'grep -q "^button DOWN hid( 7959, 5968).*double tap: click" "$W/tab"' "tablet double tap: 2nd click at the FIRST tap's point"
chk 'grep -q "^button DOWN hid(23878,17905).*tap-drag: button down" "$W/tab" && grep -q "^button up   hid(26531,17905).*drag end" "$W/tab"' "tablet tap-drag: down at (900,900), up at (1000,900)"
chk '! grep -q "^button DOWN hid(1[0-9]\{4\},11936)" "$W/tab"' "tablet slide (600..800,600): no button"
chk 'awk "/tap: click|double tap: click/ { getline; if (\$0 !~ /click: button up/) bad = 1 } END { exit bad }" "$W/tab"' "every tap press is followed by its release"
chk '[ $(grep -c "^button" "$W/mouse") -eq 0 ] && [ $(grep -c "^mbutton DOWN" "$W/mouse") -eq 4 ] && [ $(grep -c "^mbutton up" "$W/mouse") -eq 4 ]' "mousepad: 4 relative presses/releases, no absolute button"
chk '[ -z "$(awk "/^mbutton DOWN/ { exit } /^mmove/ { print }" "$W/mouse")" ]' "mousepad: tap and double tap did not move the pointer"
sx=$(awk '/^mmove .* button up/ { gsub(/[(),+]/, " "); s += $2 } END { print s + 0 }' "$W/mouse")
chk '[ "$sx" -ge 400 ] && [ "$sx" -le 600 ]' "mousepad slide 200 units right: $sx counts (gain 2, mild accel)"
chk 'grep -q "^mmove .* button DOWN" "$W/mouse"' "mousepad tap-drag: motion with the button down"
chk 'grep -q "SELFTEST tap-click: 6 clicks (2 of them double-tap clicks), 2 drags, 0 aborts, 2 mode records" "$W/terr"' "summary: $(grep -o 'SELFTEST tap-click.*' "$W/terr")"
grep -E "runtime error|Sanitizer" "$W/terr" && X=$((X+1))

echo "=== SIGTERM removes the FIFO"
$BIN --selftest --touch-src "$F" --seconds 30 > /dev/null 2>&1 &
kp=$!
waitfifo
kill -TERM $kp; wait $kp; rc=$?
chk '[ $rc -eq 0 ] && [ ! -e "$F" ]' "SIGTERM: exit 0, FIFO removed"

echo "=== refusals at start"
echo data > "$F"
$BIN --selftest --touch-src "$F" --seconds 1 > /dev/null 2> "$W/e2"; rc=$?
chk '[ $rc -ne 0 ] && [ -f "$F" ] && [ "$(cat "$F")" = data ] && grep -q "not a FIFO" "$W/e2"' "regular file: refused, untouched"
rm -f "$F"; ln -s /dev/null "$F"
$BIN --selftest --touch-src "$F" --seconds 1 > /dev/null 2> "$W/e2"; rc=$?
chk '[ $rc -ne 0 ] && [ -L "$F" ]' "symlink: refused, untouched"
rm -f "$F"; mkfifo -m 644 "$F"; ino=$(stat -c %i "$F")
$BIN --selftest --touch-src "$F" --seconds 1 > /dev/null 2> "$W/e2"; rc=$?
chk '[ $rc -eq 0 ] && grep -q "removed stale FIFO" "$W/e2" && [ ! -e "$F" ]' "stale FIFO replaced, then removed"

# The writer holds the FIFO (stall: 1 s), the path is swapped meanwhile, the
# writer exits -> hangup -> kusbtab reopens the PATH: that reopen must refuse.
swap_run() {   # $1 = what to put at the path
	rm -f "$F" "$W/other"
	$BIN --selftest --touch-src "$F" --seconds 6 > "$W/so" 2> "$W/se" &
	kp=$!
	waitfifo
	$FEED "$F" stall & fp=$!
	sleep 0.4
	rm -f "$F"
	case $1 in
	symlink) mkfifo -m 600 "$W/other"; ln -s "$W/other" "$F" ;;
	regular) echo data > "$F" ;;
	unlinked) : ;;
	esac
	wait $fp
	sleep 0.5
}
echo "=== reopen after a swap: symlink to another FIFO"
swap_run symlink
chk 'grep -q "open FIFO $F: is a symlink (refused)" "$W/se"' "symlink refused on reopen (O_NOFOLLOW)"
chk '! timeout 3 $FEED "$W/other" stroke 2>/dev/null' "the symlink target was NOT opened for reading (writer gets ENXIO)"
wait $kp
chk '[ -L "$F" ] && [ -p "$W/other" ]' "at exit: symlink and its target left alone"
echo "=== reopen after a swap: regular file"
swap_run regular
chk 'grep -q "open FIFO $F: is not a FIFO (refused)" "$W/se"' "regular file refused on reopen (fstat)"
wait $kp
chk '[ -f "$F" ] && [ "$(cat "$F")" = data ]' "at exit: regular file left alone, content intact"
echo "=== reopen after the FIFO was unlinked: rate-limited log, no busy loop"
swap_run unlinked
if [ -z "$NOCPU" ]; then t0=$(ticks $kp); fi
sleep 4
if [ -z "$NOCPU" ]; then
	t1=$(ticks $kp)
	chk '[ $((t1 - t0)) -le 3 ]' "retrying once a second costs $((t1 - t0)) ticks CPU in 4 s"
fi
wait $kp; rc=$?
n=$(grep -c "open FIFO $F: No such file or directory" "$W/se")
chk '[ "$n" -eq 1 ]' "about 5 s of failed reopens (one per second): logged $n time(s), at most every 30 s"
chk '[ $rc -eq 0 ] && grep -q "failed opens" "$W/se" && ! grep -q "giving up" "$W/se"' "selftest still ends normally; no give-up within 5 s (60 failures needed)"
grep -E "runtime error|Sanitizer" "$W/se" && X=$((X+1))

rm -rf "$W"
echo "FIFO TEST RESULT: $P passed, $X failed"
[ $X -eq 0 ]
