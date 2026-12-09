#!/bin/sh
# restore.sh - put the Kindle's USB back to stock. Safe to run any number of
# times, in any state. POSIX sh / busybox ash, no bashisms. Run from /tmp:
#     sh /tmp/restore.sh
#
# Order (from the plan; helper FIRST to avoid the ep0-poll/UDC-clear deadlock):
#   1. stop kusbtab (closing ep0 makes the kernel unbind the gadget), then
#      remove the touch FIFO /tmp/kusbtab.fifo if one is left (fifo mode)
#   2. echo "" > UDC           (only if the gadget dir exists and UDC is set)
#   3. umount /dev/ffs
#   4. remove config symlink, rmdir config strings, config, function,
#      gadget strings, gadget
#   5. usb_f_fs is left loaded on purpose (rmmod could crash; see step 5 below)
#   6. preventScreenSaver is left as is (the user's keep-alive toggle uses it)
#   7. load the stock gadget, ONLY while no cable is attached (waits <= 60 s),
#      only when no configfs gadget is left, and check it really got the UDC
#   8. stop the dead-man timer (only after step 7 succeeded)
# Charging (round 9, the plugin's USB-only charge limit may have paused it):
#   If the plugin's pause marker /tmp/kusbtab.charge_paused exists, "1" is
#   written to bd71827_bat/charging and the marker removed: first thing
#   (before the lock, so also when another restore runs) and again after
#   step 1 (helper gone). Without the marker the switch is left alone: the
#   driver's thermal cooling device also clears CHG_EN, and that pause must
#   not be overridden. The plugin writes the marker BEFORE it ever writes 0.
#   A missing switch file is skipped. The switch is NOT a cable sign: the
#   driver shows "charging" as (DCIN detect && CHG_EN), i.e. 0 with no
#   charger, and DCIN detect is what bd71827_ac/online already shows.
#   --arm-deadman and --feed-deadman never touch charging.
# If step 7 cannot be done (cable still in, gadget dir left, modprobe failed)
# it exits 1 and leaves a FRESH 300 s dead-man timer, so restore is retried
# by itself later (e.g. once the cable is out).
# volumd is never touched (it must stay stopped while KOReader runs).
#
# Other uses:
#   sh /tmp/restore.sh --arm-deadman [SECONDS]   (used by "setup.sh deadman")
#       stop the current dead-man timer (if any) and start a fresh one that
#       runs this script after SECONDS (default 600). Restores nothing.
#   sh /tmp/restore.sh --feed-deadman [SECONDS]  (used by the KOReader plugin)
#       like --arm-deadman, but ONLY if a live dead-man timer already runs,
#       no live restore holds the lock, the UDC state is exactly
#       "configured" and a kusbtab process (pid file + comm) runs. Otherwise
#       it changes nothing and exits 1. Never takes the restore lock. After
#       re-arming it checks again; if a restore now holds the lock, or the
#       helper AND the gadget dir are both gone (a restore finished), it
#       stops the timer it just started.
#
# Marker for the plugin (it pauses charging / feeds the dead-man only with a
# restore.sh that has it): usbtablet-charge-v2
#
# MANUAL OVERRIDE (off by default):
#   FORCE_STOCK=1 sh /tmp/restore.sh
#       skips the "cable attached" check in step 7. ONLY use it when you are
#       SURE the USB cable is unplugged but restore keeps refusing (e.g. the
#       UDC state stays "configured" after the helper was killed with the
#       cable in). Loading the stock gadget with a cable in is what the plan
#       forbids.
#
# Test hooks, for the PC only. They are IGNORED (with a warning) on the
# Kindle, i.e. whenever /lib/modules/4.9.77-lab126 exists:
#   KUSBTAB_TMP=dir        lock/pid/log/FIFO files in dir instead of /tmp
#   KUSBTAB_SYSROOT=dir    read sys/... and proc/... below dir; modprobe is
#                          then NOT run (dry run)
#   KUSBTAB_CABLE_WAIT=n   wait n s for the cable instead of 60
#
# All waits use whole seconds: the Kindle's busybox sleep rejects "0.1".
# No "set -e": every step is best effort so one failure never skips the rest.

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# On the real Kindle the test hooks must never weaken anything.
if [ -d /lib/modules/4.9.77-lab126 ]; then
	[ -n "${KUSBTAB_TMP+x}" ] && echo "restore.sh: WARNING: on the Kindle: KUSBTAB_TMP IGNORED"
	[ -n "${KUSBTAB_SYSROOT+x}" ] && echo "restore.sh: WARNING: on the Kindle: KUSBTAB_SYSROOT IGNORED"
	[ -n "${KUSBTAB_CABLE_WAIT+x}" ] && echo "restore.sh: WARNING: on the Kindle: KUSBTAB_CABLE_WAIT IGNORED"
	unset KUSBTAB_TMP KUSBTAB_SYSROOT KUSBTAB_CABLE_WAIT
fi

T=${KUSBTAB_TMP:-/tmp}
SYS=${KUSBTAB_SYSROOT:-}
CABLE_WAIT=${KUSBTAB_CABLE_WAIT:-60}
FORCE_STOCK=${FORCE_STOCK:-0}

G=$SYS/sys/kernel/config/usb_gadget/tab
LOCK=$T/kusbtab.restore.lock
PIDF=$T/kusbtab.pid
DEADF=$T/kusbtab.deadman.pid
LOG=$T/restore.log
RETRY_SECS=300              # dead-man left behind when restore must give up
CHG=$SYS/sys/class/power_supply/bd71827_bat/charging   # charger on/off switch
CHGM=$T/kusbtab.charge_paused   # the plugin's "I paused charging" marker
OUT_NEEDED=2                # "cable out" readings in a row (1 s apart) before modprobe
ME=$(basename "$0")         # "restore.sh": how a live restore is recognized
SELF=$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$ME
WHO=${1:-manual}            # who called us: manual / kusbtab / deadman

say() {
	echo "restore.sh: $*"
	# keep the log small: start over above 64 KB
	if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 65536 ]; then : > "$LOG"; fi
	echo "$(date '+%H:%M:%S') [$WHO] $*" >> "$LOG"
}

# one wait tick. Whole seconds only: the Kindle's busybox sleep says
# "invalid number '0.1'", so every loop below counts seconds.
nap() { sleep 1; }

# true if pid $1 is alive and its command line contains $2
pid_cmd_has() {
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
	tr '\000' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q -- "$2"
}

# ---------------------------------------------------------- dead-man timer --
# The timer is  sh -c '<script>' kusbtab-deadman ...  : "kusbtab-deadman" is
# its $0, so /proc/<pid>/cmdline identifies it (a recycled pid does not).
# When it fires it exec's this script, keeping its pid, and then it no longer
# counts as a timer (its command line is "sh .../restore.sh deadman").
is_deadman() { pid_cmd_has "$1" kusbtab-deadman; }

# stop a running dead-man timer (never ourselves) and drop its pid file
stop_deadman() {
	d=$(cat "$DEADF" 2>/dev/null)
	[ -n "$d" ] || return 0
	[ "$d" = "$$" ] && return 0
	if is_deadman "$d"; then
		kill "$d" 2>/dev/null && say "dead-man timer (pid $d) stopped"
		n=0
		while [ -d "/proc/$d" ] && [ $n -lt 3 ]; do nap; n=$((n + 1)); done
	fi
	# remove the pid file unless it meanwhile names something else
	[ "$(cat "$DEADF" 2>/dev/null)" = "$d" ] && rm -f "$DEADF"
	return 0
}

# start a fresh timer: after $1 seconds run this script as "deadman"
start_deadman() {
	secs=$1
	SETSID=""
	command -v setsid >/dev/null 2>&1 && SETSID=setsid
	# The timer ignores SIGHUP (ssh disconnect); on SIGTERM it also kills its
	# sleep and exits without restoring (that is how it is stopped).
	# FORCE_STOCK=0: a manual "FORCE_STOCK=1 sh restore.sh" that gives up
	# must NOT pass the override on to the automatic retry (the cable may be
	# plugged in by then). The prefix sets the timer's environment; the inner
	# unset is a second guard before the exec.
	# shellcheck disable=SC2016  # $$, $s, $1.. are for the inner shell
	FORCE_STOCK=0 $SETSID sh -c 'trap "" HUP
trap "kill \$s 2>/dev/null; exit 0" TERM INT
echo $$ > "$1"
sleep "$2" &
s=$!
wait $s
unset FORCE_STOCK
exec sh "$3" deadman' kusbtab-deadman "$DEADF" "$secs" "$SELF" \
		</dev/null >>"$T/deadman.log" 2>&1 &
	n=0
	while [ $n -lt 5 ]; do
		d=$(cat "$DEADF" 2>/dev/null)
		if [ "$d" != "$$" ] && is_deadman "$d"; then
			say "dead-man timer pid $d: runs sh $SELF in $secs s. Stop it early: kill $d"
			return 0
		fi
		nap
		n=$((n + 1))
	done
	say "ERROR: dead-man timer did not start"
	return 1
}

rearm_deadman() { stop_deadman; start_deadman "$1"; }

# ------------------------------------------------------------ cleanup trap --
# Runs on every exit: release the lock (only if it is ours) and, if we ARE
# the dead-man that fired (its pid file names us), remove that stale pid file.
LOCKED=0
# shellcheck disable=SC2329  # called from the traps below
cleanup() {
	if [ "$LOCKED" = 1 ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ]; then
		rm -rf "$LOCK"
	fi
	[ "$(cat "$DEADF" 2>/dev/null)" = "$$" ] && rm -f "$DEADF"
	return 0
}
trap cleanup EXIT
trap 'cleanup; exit 1' INT TERM   # dash/ash skip the EXIT trap on signals
# An ssh disconnect must not kill us half way.
trap '' HUP

# ---------------------------------------------------- --arm-deadman mode ----
if [ "$1" = "--arm-deadman" ]; then
	WHO=arm-deadman
	secs=${2:-600}
	case "$secs" in ''|*[!0-9]*) say "ERROR: bad seconds '$secs'"; exit 2 ;; esac
	rearm_deadman "$secs" || exit 1
	exit 0
fi

# ---------------------------------------------------- --feed-deadman mode ---
# The KOReader plugin calls this every few minutes while a tablet session is
# really in use, so a long session is not ended by the 600 s dead-man. Every
# condition must hold, or nothing changes. A dead KOReader, a hung KOReader
# (no more feeding), an unplug, a dead helper or a PC that suspends the bus
# (UDC not "configured") all leave the running timer to fire as before.
if [ "$1" = "--feed-deadman" ]; then
	WHO=feed-deadman
	secs=${2:-600}
	case "$secs" in ''|*[!0-9]*) say "ERROR: bad seconds '$secs'"; exit 2 ;; esac
	d=$(cat "$DEADF" 2>/dev/null)
	is_deadman "$d" || { say "no live dead-man timer: not feeding"; exit 1; }
	o=$(cat "$LOCK/pid" 2>/dev/null)
	if [ -d "$LOCK" ] && { [ -z "$o" ] || pid_cmd_has "$o" "$ME"; }; then
		say "a restore is running (lock $LOCK): not feeding"; exit 1
	fi
	st=$(cat "$SYS"/sys/class/udc/*/state 2>/dev/null | head -n 1)
	[ "$st" = "configured" ] || { say "UDC state '$st' is not 'configured': not feeding"; exit 1; }
	helper_up() {
		h=$(cat "$PIDF" 2>/dev/null)
		[ -n "$h" ] && kill -0 "$h" 2>/dev/null && [ "$(cat "/proc/$h/comm" 2>/dev/null)" = kusbtab ]
	}
	helper_up || { say "no running kusbtab (pid file '$h'): not feeding"; exit 1; }
	rearm_deadman "$secs" || exit 1
	# A restore may have started or finished while we re-armed. Then this
	# fresh timer must not outlive it. (Helper gone but gadget still there:
	# keep the timer, it is what restores then.)
	o=$(cat "$LOCK/pid" 2>/dev/null)
	if [ -d "$LOCK" ] && { [ -z "$o" ] || pid_cmd_has "$o" "$ME"; }; then
		say "a restore started meanwhile: stopping the timer just armed"; stop_deadman; exit 1
	fi
	if ! helper_up && [ ! -d "$G" ]; then
		say "helper and gadget gone meanwhile (a restore finished): stopping the timer just armed"; stop_deadman; exit 1
	fi
	exit 0
fi

# ---- charging back on (before anything else, and again after step 1) ----
# Only if the plugin's marker says it paused charging (it writes the marker
# BEFORE writing 0). Then "1" is written and the marker removed. A missing
# switch file (other model, PC test without a fake one) is skipped.
charge_on() {
	[ -e "$CHGM" ] || return 0
	if [ ! -f "$CHG" ]; then rm -f "$CHGM"; return 0; fi
	if { echo 1 > "$CHG"; } 2>/dev/null; then
		rm -f "$CHGM"
		say "charging switched back on ($1; the plugin had paused it)"
	else
		say "WARNING: could not write 1 to $CHG ($1); marker $CHGM kept"
	fi
	return 0
}
charge_on "restore start"

case "$(cd "$(dirname "$0")" 2>/dev/null && pwd)" in
	/tmp) ;;
	*) say "warning: not running from /tmp (continuing anyway)" ;;
esac

# ---- lock: only one restore at a time (kusbtab also checks this dir) ----
# A lock counts as held only if its pid is alive AND that process is a
# restore (cmdline contains "$ME"). restore writes its pid right after mkdir,
# so an empty pid file is read again after 1 s before calling it stale.
lock_owner_live() {
	o=$(cat "$LOCK/pid" 2>/dev/null)
	if [ -z "$o" ]; then sleep 1; o=$(cat "$LOCK/pid" 2>/dev/null); fi
	[ "$o" != "$$" ] && pid_cmd_has "$o" "$ME"
}
if ! mkdir "$LOCK" 2>/dev/null; then
	if lock_owner_live; then
		say "another restore is running (pid $o); exiting"
		exit 0
	fi
	say "stale lock found (pid '$o' is not a running restore), taking it over"
	rm -rf "$LOCK"
	if ! mkdir "$LOCK" 2>/dev/null; then
		say "another restore took the lock first; exiting"
		exit 0
	fi
fi
echo $$ > "$LOCK/pid"
LOCKED=1
say "start (pid $$)"

# ---- 1. stop the helper ----
# Only pids that really are kusbtab (a stale pid file may name a reused pid):
# the kernel's process name (/proc/<pid>/comm) must be "kusbtab".
is_helper() {
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null && [ "$(cat "/proc/$1/comm" 2>/dev/null)" = kusbtab ]
}
pids=""
[ -f "$PIDF" ] && pids=$(cat "$PIDF" 2>/dev/null)
pids="$pids $(pidof kusbtab 2>/dev/null)"
alive=""
for p in $pids; do
	[ "$p" = "$$" ] && continue
	[ "$p" = "$PPID" ] && continue
	case " $alive " in *" $p "*) continue ;; esac
	if is_helper "$p"; then
		kill -TERM "$p" 2>/dev/null && say "sent SIGTERM to kusbtab pid $p"
		alive="$alive $p"
	fi
done
# wait up to 5 s for them to exit, then SIGKILL, then 2 s more
for p in $alive; do
	n=0
	while [ -d "/proc/$p" ] && [ $n -lt 5 ]; do nap; n=$((n + 1)); done
	if [ -d "/proc/$p" ]; then
		say "kusbtab pid $p did not exit, sending SIGKILL"
		kill -KILL "$p" 2>/dev/null
		n=0
		while [ -d "/proc/$p" ] && [ $n -lt 2 ]; do nap; n=$((n + 1)); done
		[ -d "/proc/$p" ] && say "WARNING: kusbtab pid $p still exists"
	fi
done
rm -f "$PIDF"

# ---- 1b. remove the touch FIFO (fifo mode) ----
# kusbtab removes it itself on every exit it controls; this covers SIGKILL.
# Only a FIFO is removed (never a regular file or symlink of that name).
FIFO=$T/kusbtab.fifo
if [ -p "$FIFO" ] && [ ! -L "$FIFO" ]; then
	if rm -f "$FIFO"; then say "removed $FIFO"; else say "WARNING: rm $FIFO failed"; fi
fi

# ---- 1c. charging on again: the helper and its FIFO are gone now, so the
# plugin can no longer pause it (it re-checks both right after every pause)
charge_on "helper stopped"

# ---- 2. unbind the gadget from the UDC (usually already done by step 1) ----
if [ -d "$G" ]; then
	udc=$(cat "$G/UDC" 2>/dev/null)
	if [ -n "$udc" ]; then
		if echo "" > "$G/UDC"; then say "UDC cleared (was $udc)"; else say "WARNING: clearing UDC failed"; fi
	else
		say "UDC already empty"
	fi
fi

# ---- 3. unmount FunctionFS ----
if grep -q ' /dev/ffs ' "$SYS/proc/mounts" 2>/dev/null; then
	if umount /dev/ffs; then say "unmounted /dev/ffs"; else say "WARNING: umount /dev/ffs failed"; fi
fi
if [ -z "$SYS" ] && [ -d /dev/ffs ] && ! grep -q ' /dev/ffs ' /proc/mounts 2>/dev/null; then
	rmdir /dev/ffs 2>/dev/null && say "removed /dev/ffs"
fi

# ---- 4. remove the configfs gadget (reverse order of creation) ----
if [ -d "$G" ]; then
	if [ -L "$G/configs/c.1/ffs.tab" ]; then
		if rm "$G/configs/c.1/ffs.tab"; then say "removed config link"; else say "WARNING: rm config link failed"; fi
	fi
	for d in "$G/configs/c.1/strings/0x409" "$G/configs/c.1" "$G/functions/ffs.tab" "$G/strings/0x409" "$G"; do
		if [ -d "$d" ]; then
			if rmdir "$d"; then say "rmdir $d"; else say "WARNING: rmdir $d failed"; fi
		fi
	done
fi

# ---- 5. usb_f_fs is deliberately LEFT LOADED ----
# Amazon's f_fs.c starts a self-rescheduling work item (the "ADB write
# monitor") on the first plain write() to an ep file, and never cancels it.
# rmmod of usb_f_fs after that would leave the work item in unloaded code
# (likely oops + auto reboot). Leaving the module loaded is harmless while
# idle, and a reboot clears it. kusbtab uses AIO, which avoids that path.
if grep -q '^usb_f_fs ' "$SYS/proc/modules" 2>/dev/null; then
	say "usb_f_fs left loaded on purpose (see comment); reboot clears it"
fi

# ---- 6. sleep flag: NOT touched ----
# kusbtab does not set preventScreenSaver yet (plan step 12), and the user's
# KOReader "keep alive" toggle uses that flag during testing, so clearing it
# here would switch the user's keep-alive off. Revisit when step 12 is built.
say "preventScreenSaver left as is"

# ---- 7. stock gadget back, but never while a cable is attached ----
# "Attached" if ANY of these says so:
#   - UDC state is anything other than "not attached" (or unreadable)
#   - charger input bd71827_ac/online is anything other than exactly 0
#     (seen: 1 with the cable in, 0 out; missing/unreadable/empty = attached)
#   - battery status is "Charging" or "Full"
# (with no gadget bound the UDC state may not reflect the cable at all, and
# the battery may say "Not charging"/"Discharging" with a cable in.)
# "Out" must be read OUT_NEEDED times in a row, 1 s apart.
# The charging switch bd71827_bat/charging is deliberately NOT used: the
# bd71827 driver shows it as (DCIN detect && CHG_EN), so it reads 0 with no
# charger, and its DCIN part is the same live bit bd71827_ac/online shows.
# A paused charger (CHG_EN 0) leaves bd71827_ac/online at 1 with a cable in.
# setup.sh has the same check (cable_out); keep the two in step.
cable_attached() {
	st=$(cat "$SYS"/sys/class/udc/*/state 2>/dev/null | head -n 1)
	ac=$(cat "$SYS/sys/class/power_supply/bd71827_ac/online" 2>/dev/null)
	bs=$(cat "$SYS/sys/class/power_supply/bd71827_bat/status" 2>/dev/null)
	[ "$st" = "not attached" ] || return 0
	[ "$ac" = "0" ] || return 0
	case "$bs" in Charging|Full) return 0 ;; esac
	return 1
}

# "modprobe ok" is not enough: if the UDC is taken, the kernel only puts the
# driver on a pending list and returns 0. The UDC's uevent file names the
# bound driver (udc/core.c usb_udc_uevent: USB_UDC_DRIVER=<driver function>,
# which is "g_mass_storage" for the stock gadget).
stock_bound() {
	grep -q '^USB_UDC_DRIVER=g_mass_storage$' "$SYS"/sys/class/udc/*/uevent 2>/dev/null
}

manual_help() {
	say "MANUAL FALLBACK: unplug the cable, then run:  sh /tmp/restore.sh"
	say "  (if it still refuses and you are SURE the cable is out: FORCE_STOCK=1 sh /tmp/restore.sh)"
	say "  (last resort: reboot the Kindle; the boot scripts load the stock gadget)"
}

# give up for now: leave a fresh dead-man so restore is retried by itself
give_up() {
	say "ERROR: $*"
	rearm_deadman "$RETRY_SECS" && say "restore will retry by itself in $RETRY_SECS s"
	manual_help
	exit 1
}

if grep -q '^g_mass_storage ' "$SYS/proc/modules" 2>/dev/null; then
	if stock_bound; then
		say "g_mass_storage already loaded and bound to the UDC"
	else
		give_up "g_mass_storage is loaded but NOT bound to the UDC (pending: something else holds the UDC; see $SYS/sys/class/udc/*/uevent and dmesg)"
	fi
else
	# a leftover configfs gadget would keep the UDC: modprobe would "succeed"
	# with the stock gadget only on the pending list
	if [ -d "$G" ]; then
		give_up "configfs gadget $G still exists (UDC='$(cat "$G/UDC" 2>/dev/null)'); stock gadget NOT loaded"
	fi
	if [ "$FORCE_STOCK" = "1" ]; then
		say "FORCE_STOCK=1: cable check SKIPPED on request (UDC '$(cat "$SYS"/sys/class/udc/*/state 2>/dev/null | head -n 1)')"
	else
		# "Out" must be read OUT_NEEDED times in a row, 1 s apart. A run of
		# "out" readings is always allowed to finish (even past CABLE_WAIT);
		# the timeout only ends waiting while it reads "attached".
		need=$OUT_NEEDED
		n=0; good=0; told=0
		while :; do
			if cable_attached; then
				good=0
				if [ $told = 0 ]; then
					told=1
					say "cable seems attached (UDC '$st', charger online '$ac', battery '$bs'): UNPLUG IT. Waiting up to $CABLE_WAIT s"
				fi
			else
				good=$((good + 1))
				[ $good -ge $need ] && break
			fi
			[ $good -eq 0 ] && [ $n -ge "$CABLE_WAIT" ] && break
			sleep 1
			n=$((n + 1))
		done
		if [ $good -lt $need ]; then
			give_up "cable still attached after $CABLE_WAIT s (UDC '$st', charger online '$ac', battery '$bs'). Stock gadget NOT loaded."
		fi
	fi
	if [ -n "$SYS" ]; then
		say "TEST (KUSBTAB_SYSROOT set): would run: modprobe g_mass_storage file=\"\" removable=1 idVendor=0x1949 idProduct=0x0324 stall=0"
		rc=0
	else
		modprobe g_mass_storage file="" removable=1 idVendor=0x1949 idProduct=0x0324 stall=0
		rc=$?
	fi
	if [ $rc -ne 0 ]; then
		give_up "modprobe g_mass_storage failed (rc $rc). Check dmesg."
	fi
	n=0
	while ! stock_bound && [ $n -lt 3 ]; do nap; n=$((n + 1)); done
	if ! stock_bound; then
		give_up "modprobe returned 0 but g_mass_storage is NOT bound to the UDC (pending list?). Check dmesg."
	fi
	say "stock g_mass_storage loaded and bound (idProduct param: $(cat "$SYS/sys/module/g_mass_storage/parameters/idProduct" 2>/dev/null))"
fi

# ---- 8. stop the dead-man timer (not if it is us) ----
stop_deadman

say "done. UDC state: $(cat "$SYS"/sys/class/udc/*/state 2>/dev/null | head -n 1)"
exit 0
