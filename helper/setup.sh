#!/bin/sh
# setup.sh - bring up the FunctionFS HID gadget ONE STEP AT A TIME.
# POSIX sh / busybox ash, no bashisms. Must be run from /tmp:
#     sh /tmp/setup.sh <stage>
#
# Stages (there is deliberately no "all"):
#   preflight  read-only checks (plan "Preflight before every Kindle step")
#   deadman    (re)start the 600 s dead-man timer: any old timer is stopped
#              and a fresh one runs sh /tmp/restore.sh after 600 s
#              (implemented by: sh /tmp/restore.sh --arm-deadman 600)
#   configfs   plan step 4: mount configfs on /sys/kernel/config
#   ffsmod     plan step 5: insmod the stock usb_f_fs.ko
#   rehearse   plan step 6: rmmod g_mass_storage, then IMMEDIATELY reload it
#   stockout   (prerequisite of step 7) rmmod g_mass_storage and leave it out
#   gadget     plan step 7a: create configfs gadget "tab" + mount functionfs
#   helper MODE  plan step 7b: start kusbtab, wait for /dev/ffs/ep1
#   bind       plan step 8: echo <udc> > UDC (cable must be OUT)
#   start MODE helper + bind in one go (as originally specified)
#   status     print the current state (read-only)
#
# MODE (required for helper and start; there is no default) picks kusbtab's
# touch source:
#   synthetic  no touch input: the pointer draws a slow square and clicks
#              every 5 s; kusbtab ends itself (and restores) 540 s after IT
#              started (so steps 7b..unplug must fit in 540 s), or as soon
#              as reader.lua (KOReader) is gone. Refused unless reader.lua
#              runs. For plan steps 4-10 (tests the USB side only).
#   fifo       touches come from a KOReader plugin through the FIFO
#              /tmp/kusbtab.fifo; kusbtab restores by itself if reader.lua
#              (KOReader) disappears. Round 8: with --tap-click (tap =
#              click, double tap = double click, tap then slide = drag;
#              sliding only moves). The plugin picks Mousepad (relative)
#              or Tablet (absolute) per session; no USB change needed.
#   event      reads /dev/input/event1 directly (the original design). NOT
#              usable while KOReader runs: KOReader grabs event1
#              (EVIOCGRAB), so kusbtab sees no touches at all.
#
# Every stage checks its preconditions, prints what it did, and exits non-zero
# on the first error WITHOUT continuing. Undo for anything: sh /tmp/restore.sh
#
# Test hooks, for the PC only. They are IGNORED (with a warning) on the
# Kindle, i.e. whenever /lib/modules/4.9.77-lab126 exists:
#   KUSBTAB_TMP=dir      use dir instead of /tmp for the checks of where the
#                        scripts live, the pid files, the restore lock and
#                        the restore.sh that "deadman" calls
#   KUSBTAB_SYSROOT=dir  READ the battery/UDC/charger files below dir/sys
#                        (writes are never redirected)
# FORCE_STOCK (restore.sh's manual override) has NO effect here: every stage
# always checks that no cable is attached.

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
# Never pass restore.sh's manual override on to what we start: kusbtab runs
# restore.sh on DISABLE (cable possibly still in) and "deadman" arms a timer.
unset FORCE_STOCK
# Nor kusbtab's PC test hook (it ignores it on the Kindle anyway).
unset KUSBTAB_PROCROOT

# On the real Kindle the test hooks must never weaken anything.
if [ -d /lib/modules/4.9.77-lab126 ]; then
	[ -n "${KUSBTAB_TMP+x}" ] && echo "setup.sh: WARNING: on the Kindle: KUSBTAB_TMP IGNORED"
	[ -n "${KUSBTAB_SYSROOT+x}" ] && echo "setup.sh: WARNING: on the Kindle: KUSBTAB_SYSROOT IGNORED"
	[ -n "${KUSBTAB_CABLE_WAIT+x}" ] && echo "setup.sh: WARNING: on the Kindle: KUSBTAB_CABLE_WAIT IGNORED"
	unset KUSBTAB_TMP KUSBTAB_SYSROOT KUSBTAB_CABLE_WAIT
fi
T=${KUSBTAB_TMP:-/tmp}
SYS=${KUSBTAB_SYSROOT:-}

STAGE=$1
MODE=$2
FIFO=/tmp/kusbtab.fifo
G=/sys/kernel/config/usb_gadget/tab
VID=0x1d6b                  # Linux Foundation  -- test-only pair,
PID=0x0104                  # "Multifunction Composite Gadget" (NOT 1949:0324)
FFS_KO=/lib/modules/4.9.77-lab126/kernel/drivers/usb/gadget/function/usb_f_fs.ko
BAT=$SYS/sys/class/power_supply/bd71827_bat/capacity
CHG=$SYS/sys/class/power_supply/bd71827_bat/charging   # read only here
DEADF=$T/kusbtab.deadman.pid
HPIDF=$T/kusbtab.pid
STOCK='modprobe g_mass_storage file="" removable=1 idVendor=0x1949 idProduct=0x0324 stall=0'

say() { echo "setup.sh $STAGE: $*"; }
die() { echo "setup.sh $STAGE: ERROR: $*" >&2; echo "setup.sh $STAGE: stopped. Undo anything with: sh /tmp/restore.sh" >&2; exit 1; }

# ---------------------------------------------------------------- checks ----
# shellcheck disable=SC2012  # UDC names are plain (e.g. mtu3)
udc_name()  { ls "$SYS/sys/class/udc" 2>/dev/null | head -n 1; }
udc_state() { cat "$SYS"/sys/class/udc/*/state 2>/dev/null | head -n 1; }
gms_loaded() { grep -q '^g_mass_storage ' /proc/modules; }
gms_refcount() { awk '$1 == "g_mass_storage" { print $3 }' /proc/modules; }
# The stock gadget really owns the UDC (not just "module loaded": a driver
# loaded while the UDC is taken only sits on udc-core's pending list).
# udc/core.c usb_udc_uevent() emits USB_UDC_DRIVER=<driver function>.
gms_bound() { grep -q '^USB_UDC_DRIVER=g_mass_storage$' "$SYS"/sys/class/udc/*/uevent 2>/dev/null; }
ffs_loaded() { grep -q '^usb_f_fs ' /proc/modules; }
configfs_mounted() { grep -q ' /sys/kernel/config configfs ' /proc/mounts; }
ffs_mounted() { grep -q ' /dev/ffs ' /proc/mounts; }
pid_alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
helper_pid() { cat "$HPIDF" 2>/dev/null; }
# a live dead-man timer: alive AND its command line carries the marker
# "kusbtab-deadman" (same test as in restore.sh; a recycled pid fails it)
is_deadman() {
	pid_alive "$1" || return 1
	tr '\000' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q -- kusbtab-deadman
}
deadman_pid() { cat "$DEADF" 2>/dev/null; }

check_in_tmp() {
	here=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
	[ "$here" = "$T" ] || die "run me from $T (I am in '$here')"
	[ -f "$T/kusbtab" ] || die "$T/kusbtab missing"
	[ -x "$T/kusbtab" ] || die "$T/kusbtab not executable (chmod +x $T/kusbtab)"
	[ -f "$T/restore.sh" ] || die "$T/restore.sh missing"
	grep -qF "$STOCK" "$T/restore.sh" || die "$T/restore.sh does not contain the exact stock line: $STOCK"
	grep -qF "usbtablet-charge-v2" "$T/restore.sh" || die "$T/restore.sh is older than round 9 (it cannot switch charging back on); copy the new one"
}

check_battery() {
	cap=$(cat "$BAT" 2>/dev/null)
	case "$cap" in ''|*[!0-9]*) die "cannot read battery capacity from $BAT" ;; esac
	[ "$cap" -ge 40 ] || die "battery $cap% < 40%"
	say "battery $cap% (>= 40) ok"
}

# No cable attached. Same rule as cable_attached() in restore.sh (keep the
# two in step). The cable counts as OUT only if ALL of these hold:
#   - the UDC state is exactly "not attached"
#   - bd71827_ac/online reads exactly 0 (missing/unreadable/empty: it may be
#     attached)
#   - the battery status is not Charging/Full
# The UDC state alone is not enough: after "stockout" no gadget is bound and
# it reads "not attached" even with a cable in.
# bd71827_bat/charging is NOT a cable sign: the driver shows it as (DCIN
# detect && CHG_EN), 0 with no charger; DCIN detect is bd71827_ac/online.
check_cable_out() {
	[ -n "$(udc_name)" ] || die "no UDC in $SYS/sys/class/udc"
	st=$(udc_state)
	ac=$(cat "$SYS/sys/class/power_supply/bd71827_ac/online" 2>/dev/null)
	bs=$(cat "$SYS/sys/class/power_supply/bd71827_bat/status" 2>/dev/null)
	[ "$st" = "not attached" ] || die "UDC state is '$st', need 'not attached' (unplug the cable)"
	[ "$ac" = "0" ] || die "charger online (bd71827_ac/online) is '$ac', need exactly 0: a cable may be attached (unplug it)"
	case "$bs" in Charging|Full) die "battery status is '$bs': a cable is attached (unplug it)" ;; esac
	[ -e "$T/kusbtab.charge_paused" ] && die "$T/kusbtab.charge_paused exists: the plugin's charge limit left charging paused. Run sh /tmp/restore.sh (it switches charging back on), then try again"
	say "no cable: UDC $(udc_name) 'not attached', charger online 0, battery '$bs' ok"
}

check_volumd_stopped() {
	vp=$(pidof volumd)
	[ -n "$vp" ] || die "volumd not running (KOReader must be running and keep it stopped)"
	for p in $vp; do
		vs=$(awk '/^State:/ { print $2 }' "/proc/$p/status" 2>/dev/null)
		[ "$vs" = "T" ] || die "volumd pid $p state '$vs', need 'T' (is KOReader running?)"
	done
	say "volumd state T ok"
}

check_gms_idle() {
	gms_loaded || die "g_mass_storage is not loaded (run sh /tmp/restore.sh first)"
	rc=$(gms_refcount)
	[ "$rc" = "0" ] || die "g_mass_storage refcount '$rc', need 0"
	gms_bound || die "g_mass_storage loaded but NOT bound to the UDC (no USB_UDC_DRIVER=g_mass_storage in /sys/class/udc/*/uevent); run sh /tmp/restore.sh"
	say "g_mass_storage loaded, bound to the UDC, refcount 0 ok"
}

check_deadman() {
	is_deadman "$(deadman_pid)" || die "no dead-man timer running: run 'sh /tmp/setup.sh deadman' first"
	say "dead-man timer pid $(deadman_pid) running ok"
}

# a leftover restore lock (restore.sh interrupted) means the last restore did
# not finish: finish it first
check_no_restore_lock() {
	[ -d "$T/kusbtab.restore.lock" ] && die "$T/kusbtab.restore.lock exists: a restore is running or was interrupted. Run sh /tmp/restore.sh (it clears a stale lock)"
	return 0
}

check_not_set_up() {
	[ -d "$G" ] && die "gadget $G already exists (run sh /tmp/restore.sh)"
	ffs_mounted && die "/dev/ffs already mounted (run sh /tmp/restore.sh)"
	[ -n "$(pidof kusbtab)" ] && die "kusbtab already running (run sh /tmp/restore.sh)"
	check_no_restore_lock
	say "not set up yet ok"
}

# all stages that change something run these first
basic_checks() {
	check_in_tmp
	check_battery
	check_cable_out
	check_volumd_stopped
	check_deadman
}

show_dmesg() { echo "---- dmesg (last 8 lines) ----"; dmesg | tail -n 8; echo "------------------------------"; }

# ------------------------------------------------------- helper modes ----
# Sets HARGS (kusbtab's touch-source arguments) from MODE, or refuses. Runs
# BEFORE any other check, so a missing/unknown mode never changes anything.
pick_mode() {
	case "$MODE" in
	synthetic) HARGS="--synthetic --synthetic-seconds 540 --synthetic-click-every 5 --exit-if-gone reader.lua" ;;
	fifo)      HARGS="--touch-src $FIFO --tap-click --exit-if-gone reader.lua" ;;
	event)     HARGS="--input /dev/input/event1" ;;
	*)
		[ -n "$MODE" ] && echo "setup.sh $STAGE: ERROR: unknown mode '$MODE'" >&2
		echo "setup.sh $STAGE: ERROR: a mode is required (there is no default):" >&2
		echo "  sh /tmp/setup.sh $STAGE synthetic   no touch input; pointer draws a square, clicks every 5 s, ends 540 s after the helper starts or when reader.lua exits (plan steps 4-10)" >&2
		echo "  sh /tmp/setup.sh $STAGE fifo        touches from the KOReader plugin via $FIFO, tap = click, Mousepad/Tablet chosen in KOReader; restores if reader.lua exits (T1/T2)" >&2
		echo "  sh /tmp/setup.sh $STAGE event       /dev/input/event1 directly; NOT usable while KOReader runs (it grabs event1)" >&2
		echo "setup.sh $STAGE: nothing was changed." >&2
		exit 2
		;;
	esac
}

# true if a process named $1 runs: /proc/<pid>/comm, or the basename of
# argv[0]/argv[1] (kusbtab --exit-if-gone uses the same name rule; it is
# stricter on top: it also needs a NAME process whose parent is not NAME,
# and refuses to start, running restore, if there is none)
proc_running() {
	for d in /proc/[0-9]*; do
		[ "$(cat "$d/comm" 2>/dev/null)" = "$1" ] && return 0
		tr '\000' '\n' 2>/dev/null < "$d/cmdline" | head -n 2 | sed 's#.*/##' | grep -qx -- "$1" && return 0
	done
	return 1
}

# extra checks of the chosen mode (after the common checks)
check_mode() {
	case "$MODE" in
	event)
		say "WARNING: mode 'event' reads /dev/input/event1, which KOReader grabs (EVIOCGRAB) while it runs: kusbtab will see NO touches. Use 'synthetic' (USB test) or 'fifo' (plugin) instead."
		;;
	fifo)
		proc_running reader.lua || die "no process 'reader.lua' (KOReader) running: in fifo mode kusbtab (--exit-if-gone reader.lua) would restore at once"
		if [ -e "$FIFO" ] && [ ! -p "$FIFO" ]; then
			die "$FIFO exists and is not a FIFO (kusbtab refuses it); look at it and remove it by hand"
		fi
		say "reader.lua (KOReader) running ok; FIFO $FIFO will be created by kusbtab"
		;;
	synthetic)
		proc_running reader.lua || die "no process 'reader.lua' (KOReader) running: in synthetic mode kusbtab (--exit-if-gone reader.lua) would restore at once; start KOReader first"
		say "reader.lua (KOReader) running ok"
		say "synthetic mode: no touch input is read; kusbtab ends itself (and runs restore) 540 s after it starts: steps 7b to unplug must fit in that time. If it ends with the cable still in, that is safe: restore waits for the unplug and retries every 300 s"
		;;
	esac
}

# plan step 7b: start the helper; it writes the descriptors, then ep1 appears
start_helper() {
	[ -e /dev/ffs/ep0 ] || die "/dev/ffs/ep0 missing (stage gadget)"
	[ -n "$(pidof kusbtab)" ] && die "kusbtab already running"
	[ -e /dev/ffs/ep1 ] && die "/dev/ffs/ep1 already exists (stale state; run sh /tmp/restore.sh)"
	check_no_restore_lock
	# setsid: own session, survives the ssh session; output to a file.
	SETSID=""
	command -v setsid >/dev/null 2>&1 && SETSID=setsid
	say "starting (mode $MODE): /tmp/kusbtab --ffs /dev/ffs $HARGS --power /dev/input/event0 --restore /tmp/restore.sh"
	# shellcheck disable=SC2086  # HARGS is a word list on purpose
	$SETSID /tmp/kusbtab --ffs /dev/ffs $HARGS --power /dev/input/event0 \
		--restore /tmp/restore.sh </dev/null >>/tmp/kusbtab.out 2>&1 &
	n=0
	while [ ! -e /dev/ffs/ep1 ] && [ $n -lt 10 ]; do sleep 1; n=$((n + 1)); done
	[ -e /dev/ffs/ep1 ] || die "no /dev/ffs/ep1 after 10 s (see /tmp/kusbtab.log: 'exit-if-gone ... refusing to start' = no usable reader.lua process tree, kusbtab ran restore; EINVAL = blob wrong)"
	sleep 1
	pid_alive "$(helper_pid)" || die "kusbtab not running (see /tmp/kusbtab.log)"
	say "kusbtab pid $(helper_pid) running, descriptors accepted, /dev/ffs/ep1 present"
}

# plan step 8: bind the gadget to the UDC, ONLY after the helper wrote the
# descriptors (ep1 exists) and with no cable attached
bind_udc() {
	[ -d "$G" ] || die "gadget $G missing (stage gadget)"
	[ -e /dev/ffs/ep1 ] || die "/dev/ffs/ep1 missing: helper has not written descriptors (stage helper)"
	pid_alive "$(helper_pid)" || die "kusbtab not running (stage helper)"
	gms_loaded && die "g_mass_storage loaded; the UDC is taken"
	[ -z "$(cat "$G/UDC" 2>/dev/null)" ] || die "UDC already set to '$(cat "$G/UDC")'"
	u=$(udc_name)
	echo "$u" > "$G/UDC" || die "echo $u > UDC failed (STOP per plan; then sh /tmp/restore.sh)"
	say "gadget bound to UDC $u; state now '$(udc_state)'"
	say "undo: echo \"\" > $G/UDC, then sh /tmp/restore.sh  (or just sh /tmp/restore.sh)"
}

# ---------------------------------------------------------------- stages ----
case "$STAGE" in

preflight)
	check_in_tmp
	check_battery
	check_cable_out
	check_volumd_stopped
	check_gms_idle
	check_not_set_up
	if configfs_mounted; then say "configfs: mounted"; else say "configfs: not mounted"; fi
	if ffs_loaded; then say "usb_f_fs: loaded"; else say "usb_f_fs: not loaded"; fi
	if is_deadman "$(deadman_pid)"; then say "dead-man: running"; else say "dead-man: NOT running"; fi
	say "PASS"
	;;

deadman)
	# ALWAYS a fresh 600 s: an old timer (maybe seconds from firing) is
	# stopped first, so the next step really has 10 minutes. One shared
	# implementation in restore.sh (it also re-arms itself when it has to
	# give up because a cable is still attached).
	check_in_tmp
	sh "$T/restore.sh" --arm-deadman 600 || die "could not (re)start the dead-man timer"
	check_deadman
	;;

configfs)
	basic_checks
	if configfs_mounted; then
		say "configfs already mounted, nothing to do"
	else
		mount -t configfs none /sys/kernel/config || die "mount -t configfs failed"
		say "mounted configfs on /sys/kernel/config"
	fi
	[ -d /sys/kernel/config/usb_gadget ] || die "no /sys/kernel/config/usb_gadget (STOP per plan)"
	say "usb_gadget dir present. Undo: umount /sys/kernel/config"
	show_dmesg
	;;

ffsmod)
	basic_checks
	configfs_mounted || die "configfs not mounted (run stage configfs)"
	if ffs_loaded; then
		say "usb_f_fs already loaded, nothing to do"
	else
		[ -f "$FFS_KO" ] || die "$FFS_KO not found"
		insmod "$FFS_KO" || die "insmod $FFS_KO failed"
		say "insmod usb_f_fs ok"
	fi
	# Only the module is checked here. The "functionfs" filesystem is NOT
	# registered at insmod: f_fs.c registers it in ffs_alloc_inst(), i.e.
	# when stage gadget does mkdir functions/ffs.tab (seen on the device:
	# insmod logs only "usb_function_register name=ffs").
	ffs_loaded || die "usb_f_fs not in /proc/modules after insmod (STOP per plan; check dmesg)"
	say "usb_f_fs loaded (functionfs itself appears in /proc/filesystems only after stage gadget's mkdir functions/ffs.tab). Undo: leave it loaded (harmless idle; reboot clears it; rmmod only if nothing ever wrote to an ep file). STOP if dmesg below shows any warning."
	show_dmesg
	;;

rehearse)
	basic_checks
	check_gms_idle
	[ -d "$G" ] && die "gadget dir exists; rehearse only with no custom gadget"
	say "rmmod g_mass_storage ..."
	rmmod g_mass_storage || die "rmmod g_mass_storage failed (nothing changed; STOP per plan)"
	say "restoring at once: $STOCK"
	modprobe g_mass_storage file="" removable=1 idVendor=0x1949 idProduct=0x0324 stall=0
	rc=$?
	[ $rc -eq 0 ] || die "modprobe failed (rc $rc)! Run: sh /tmp/restore.sh  and check dmesg"
	[ -n "$(udc_name)" ] || die "UDC node gone after reload (STOP per plan)"
	# modprobe returns 0 even when the driver only went on the pending list
	n=0
	while ! gms_bound && [ $n -lt 3 ]; do sleep 1; n=$((n + 1)); done
	gms_bound || die "g_mass_storage loaded but NOT bound to the UDC (pending list?) (STOP per plan; run sh /tmp/restore.sh, check dmesg)"
	ip=$(cat /sys/module/g_mass_storage/parameters/idProduct 2>/dev/null)
	say "g_mass_storage back; idProduct param '$ip' (expect 804 / 0x0324); UDC $(udc_name) state '$(udc_state)'"
	case "$ip" in 804|0x0324|0x324) ;; *) die "idProduct is '$ip', not 804 (STOP per plan)" ;; esac
	say "rehearsal ok (plan says: do it twice)"
	show_dmesg
	;;

stockout)
	basic_checks
	check_gms_idle
	configfs_mounted || die "configfs not mounted (stage configfs)"
	ffs_loaded || die "usb_f_fs not loaded (stage ffsmod)"
	rmmod g_mass_storage || die "rmmod g_mass_storage failed (nothing changed)"
	say "stock gadget is OUT. Keep the cable unplugged. Undo: sh /tmp/restore.sh"
	show_dmesg
	;;

gadget)
	basic_checks
	check_not_set_up
	configfs_mounted || die "configfs not mounted (stage configfs)"
	ffs_loaded || die "usb_f_fs not loaded (stage ffsmod)"
	gms_loaded && die "g_mass_storage still loaded (stage stockout first)"
	mkdir "$G" || die "mkdir $G"
	echo $VID > "$G/idVendor" || die "idVendor"
	echo $PID > "$G/idProduct" || die "idProduct"
	# round 10: new bcdDevice and serial, so Windows enumerates a fresh device
	# (new name, pen collection) instead of reusing its cache for kusbtab0001
	echo 0x0200 > "$G/bcdDevice" || die "bcdDevice"
	echo 0x0200 > "$G/bcdUSB" || die "bcdUSB"
	mkdir "$G/strings/0x409" || die "mkdir strings"
	echo "kusbtab0002" > "$G/strings/0x409/serialnumber" || die "serialnumber"
	echo "usbtablet" > "$G/strings/0x409/manufacturer" || die "manufacturer"
	echo "Kindle Tablet" > "$G/strings/0x409/product" || die "product"
	mkdir "$G/configs/c.1" || die "mkdir config"
	mkdir "$G/configs/c.1/strings/0x409" || die "mkdir config strings"
	echo "tablet" > "$G/configs/c.1/strings/0x409/configuration" || die "configuration"
	echo 500 > "$G/configs/c.1/MaxPower" || die "MaxPower"
	mkdir "$G/functions/ffs.tab" || die "mkdir functions/ffs.tab"
	ln -s "$G/functions/ffs.tab" "$G/configs/c.1/" || die "symlink function into config"
	# ffs_alloc_inst() (the mkdir above) registers the filesystem
	grep -q 'functionfs' /proc/filesystems || die "functionfs not in /proc/filesystems after mkdir functions/ffs.tab (STOP; run sh /tmp/restore.sh, check dmesg)"
	mkdir -p /dev/ffs || die "mkdir /dev/ffs"
	mount -t functionfs tab /dev/ffs || die "mount -t functionfs tab /dev/ffs"
	[ -e /dev/ffs/ep0 ] || die "/dev/ffs/ep0 missing after mount"
	say "gadget $VID:$PID created, functionfs mounted, /dev/ffs/ep0 present. Undo: sh /tmp/restore.sh"
	show_dmesg
	;;

helper)
	pick_mode
	basic_checks
	check_mode
	start_helper
	say "next: sh /tmp/setup.sh bind   (undo: sh /tmp/restore.sh)"
	show_dmesg
	;;

bind)
	basic_checks
	bind_udc
	show_dmesg
	;;

start)
	pick_mode
	basic_checks
	check_mode
	start_helper
	bind_udc
	show_dmesg
	;;

status)
	echo "UDC:        $(udc_name) state '$(udc_state)'"
	echo "battery:    $(cat "$BAT" 2>/dev/null)%, charging switch '$(cat "$CHG" 2>/dev/null)' (= charger online AND enabled), plugin pause marker $([ -e "$T/kusbtab.charge_paused" ] && echo PRESENT || echo absent)"
	echo "configfs:   $(configfs_mounted && echo mounted || echo 'not mounted')"
	echo "usb_f_fs:   $(ffs_loaded && echo loaded || echo 'not loaded')"
	echo "g_mass_st.: $(gms_loaded && echo "loaded, refcount $(gms_refcount), $(gms_bound && echo 'bound to UDC' || echo 'NOT bound to UDC')" || echo 'NOT loaded')"
	echo "gadget tab: $([ -d "$G" ] && echo "exists, UDC='$(cat "$G/UDC" 2>/dev/null)'" || echo absent)"
	# shellcheck disable=SC2012  # display only
	echo "/dev/ffs:   $(ffs_mounted && echo mounted || echo 'not mounted') $(ls /dev/ffs 2>/dev/null | tr '\n' ' ')"
	echo "kusbtab:    $(pidof kusbtab || echo 'not running')"
	for p in $(pidof kusbtab); do
		echo "  pid $p:  $(tr '\000' ' ' 2>/dev/null < "/proc/$p/cmdline")"
		case " $(tr '\000' ' ' 2>/dev/null < "/proc/$p/cmdline") " in
		*" --synthetic "*) echo "  mode:      synthetic" ;;
		*" --tap-click "*) echo "  mode:      fifo (tap-click; Mousepad/Tablet picked in KOReader)" ;;
		*" --touch-src "*) echo "  mode:      fifo" ;;
		*) echo "  mode:      event (no touches while KOReader grabs event1)" ;;
		esac
	done
	if [ -p "$FIFO" ]; then f="present (FIFO)"; elif [ -e "$FIFO" ]; then f="EXISTS BUT IS NOT A FIFO"; else f="absent"; fi
	echo "FIFO:       $FIFO $f"
	echo "KOReader:   $(proc_running reader.lua && echo 'reader.lua running' || echo 'reader.lua NOT running')"
	echo "dead-man:   $(is_deadman "$(deadman_pid)" && echo "pid $(deadman_pid)" || echo 'not running')"
	echo "volumd:     $(for p in $(pidof volumd); do awk '/^State:/ { print $2 }' "/proc/$p/status"; done)"
	;;

*)
	echo "usage: sh /tmp/setup.sh preflight|deadman|configfs|ffsmod|rehearse|stockout|gadget|helper MODE|bind|start MODE|status" >&2
	echo "       MODE (for helper and start, required): synthetic|fifo|event" >&2
	echo "(one stage at a time; there is no 'all')" >&2
	exit 2
	;;
esac
exit 0
