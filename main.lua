--[[--
USB tablet mode: forwards finger touches to the kusbtab helper.

Round 11 (new screens): the menu entry (Tools tab) opens a start screen with
the modes "Mouse & draw" (relative mouse + DRAW button), "Pen tablet"
(Windows pen, held sideways) and, under More, "Absolute mouse"; plus
Settings (mouse speed, DRAW button side, screen orientation for Mouse &
draw, monitor shape for the pen and the absolute mouse; a read-only line
with the Smart charge limit plugin's state).

While a session runs, KOReader's touch handler (Input.handleTouchEv) is
wrapped and the original is NEVER called: every touch is hit-tested here
(both panel contacts, against the screen's own buttons) and the one finger
on the pad goes to the FIFO /tmp/kusbtab.fifo as synthesised 96-byte frames
(see helper/kusbtab.c, the FIFO wire format):

    EV_MSC MSC_RAW 0x4B5400nn      (nn = 0x11 DRAW active, 0x10 not)
    EV_ABS ABS_MT_SLOT 0
    EV_ABS ABS_MT_TRACKING_ID id   (0..65535, -1 on lift)
    EV_ABS ABS_MT_POSITION_X x     (pixels inside the pad area)
    EV_ABS ABS_MT_POSITION_Y y
    EV_SYN SYN_REPORT 0

one write() per frame, each record 16 bytes (u32 sec, u32 usec, u16 type,
u16 code, s32 value, little endian = the armhf struct input_event).
A finger held still is repeated every 50 ms.

Right after opening the FIFO, one control frame is written: the mode
(0x4B54ssmm, m = 1 absolute mouse, 2 relative mouse, 3 pen; ss = speed in
10 % steps), then the pad area size (range records 0x30/0x38), then
SYN_REPORT. The buttons "Left" and (Pen) "Right" send one-shot commands
(0x20 click, 0x21 barrel click). Taps and gestures are interpreted by
kusbtab (--tap-click), not here.

The session ends on EXIT (two taps), Cancel, unplugging, suspend, close,
exit, restart, reboot and power off, on any FIFO error that means the
helper is gone, and on any Lua error in here. Ending it puts KOReader's
handler back, lifts the finger (no button or pen tip is ever left held),
closes the FIFO, puts the screen rotation back and starts
`sh /tmp/restore.sh` (only if that file exists).

Key events (power button, sleep cover) are never touched.

One-tap start (round 10): if no helper reads the FIFO, starting a mode sets
the USB side up itself, but only with the cable out: it copies
<plugin>/helper/{kusbtab,setup.sh,restore.sh} to /tmp (checked against
helper/helper.sha256), then runs the setup.sh stages one at a time in the
background, and finally shows "Plug in the cable now". Any failure, Cancel,
suspend, close or exit runs restore.sh (after the running stage has ended).
Nothing here runs at boot.

While a session runs, a 60 s session check feeds the dead-man (re-arms the
600 s dead-man every 4 minutes once the host has configured the gadget) and
ends the session when the helper is gone (no FIFO).

v0.5.0: the charge limit is no longer here. It is the separate Smart charge
limit plugin (smartchargelimit.koplugin, off by default), which checks about
every 60 s while KOReader is awake, sessions included. This plugin only asks
it for one check at session start (PluginShare.smartcharge.check, looked up
at use time; never hold()). With one-tap start the cable is still out then,
so that check rarely changes anything; Smart charge limit's own Charging
event and 60 s timer make the real decision once the cable is in.
For one release it still cleans up after older
versions: a pause marker left by v0.4.0 or older (settings dir or /tmp) means
"charging was paused by us": 1 is written and the markers removed, at plugin
start and in stop(); restore.sh does the same for the /tmp marker.
--]]--

local Device = require("device")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffi = require("ffi")
local bit = require("bit")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")

-- open/write/close/strerror (KOReader's own declarations; fallback for safety)
if not pcall(require, "ffi/posix_h") then
    pcall(ffi.cdef, [[
int open(const char *, int, ...);
long write(int, const void *, unsigned long);
int close(int);
char *strerror(int);
]])
end
local C = ffi.C

-- Linux values, the same on ARM and x86 (asm-generic and arm fcntl.h/errno.h)
local O_WRONLY   = 1
local O_NONBLOCK = 0x800        -- 04000
local O_CLOEXEC  = 0x80000      -- 02000000
-- O_NOFOLLOW differs: arm 0100000, x86/x86_64 0400000
local O_NOFOLLOW = (ffi.arch == "arm") and 0x8000
    or ((ffi.arch == "x64" or ffi.arch == "x86") and 0x20000 or 0)
local ENOENT, EINTR, ENXIO, EAGAIN, EPIPE = 2, 4, 6, 11, 32

local EV_SYN, EV_ABS = 0, 3
local SYN_REPORT, SYN_DROPPED = 0, 3
local ABS_MT_SLOT        = 0x2f
local ABS_MT_POSITION_X  = 0x35
local ABS_MT_POSITION_Y  = 0x36
local ABS_MT_TRACKING_ID = 0x39

-- touch frame: ink record + slot-0 frame = 6 records
local FRAME_BYTES = 96

-- Control records (kusbtab round 8/11): EV_MSC MSC_RAW 0x4B54ssmm.
-- mm 1..3 = mode; 0x10/0x11 = DRAW off/on for this frame; 0x20 = one left
-- click; 0x21 = one barrel click; 0x30+hi/ss = X range, 0x38+hi/ss = Y range.
local EV_MSC, MSC_RAW = 4, 3
local CTL_MAGIC = 0x4B540000
local CTL_INK_OFF, CTL_INK_ON = 0x10, 0x11
local CTL_CLICK, CTL_BARREL = 0x20, 0x21
local CTL_RANGE_X, CTL_RANGE_Y = 0x30, 0x38
-- internal mode names -> kusbtab mode value
local MODE_VALUE = { absmouse = 1, mousedraw = 2, pen = 3 }
-- round 8..10 names still accepted
local MODE_ALIAS = { mousepad = "mousedraw", tablet = "absmouse" }
local MODE_NAME = { mousedraw = _("Mouse & draw"), pen = _("Pen tablet"), absmouse = _("Absolute mouse") }

-- ------------------------------------------------------------ settings --
local function readSetting(k)
    return G_reader_settings and G_reader_settings.readSetting and G_reader_settings:readSetting(k)
end
local function saveSetting(k, v)
    if G_reader_settings and G_reader_settings.saveSetting then G_reader_settings:saveSetting(k, v) end
end

-- Mouse speed in percent, sent to the helper with the mode (bits 8..15 of
-- the control value, in steps of 10 %). The host's own settings apply on top.
local MOUSE_SPEEDS = { { 50, "0.5x" }, { 100, "1x" }, { 150, "1.5x" }, { 200, "2x" }, { 300, "3x" } }
local function mouseSpeed()
    local v = tonumber(readSetting("usbtablet_mouse_speed"))
    if v and v >= 30 and v <= 1000 then return v end
    return 100
end
local function drawSide()            -- "left" (default) or "right"
    return readSetting("usbtablet_draw_side") == "right" and "right" or "left"
end
local function orientation()         -- Mouse & draw: "portrait" (default) or "landscape"
    return readSetting("usbtablet_orientation") == "landscape" and "landscape" or "portrait"
end
local MONITORS = { "16:9", "16:10", "stretch" }
local function monitorShape()        -- Pen tablet / Absolute mouse
    local v = readSetting("usbtablet_monitor")
    if v == "16:10" or v == "stretch" then return v end
    return "16:9"
end

-- Paths and timings. Only the PC test harness changes these.
local CFG = {
    fifo = "/tmp/kusbtab.fifo",
    restore = "/tmp/restore.sh",
    -- restore.sh takes its log tag ("who called us") as $1; it logs to
    -- /tmp/restore.log itself, so its output is not redirected there.
    restore_cmd = "unset LD_LIBRARY_PATH LD_PRELOAD; if command -v setsid >/dev/null 2>&1; then setsid sh %s koplugin; else sh %s koplugin; fi </dev/null >/dev/null 2>&1 &",
    -- read before opening the FIFO: SIGPIPE must be ignored (see sigpipeIgnored)
    proc_status = "/proc/self/status",
    keepalive_s = 0.05,     -- resend a still finger every 50 ms
    activity_s = 1,         -- tell AutoSuspend about activity at most once a second
    -- round 11 screens
    session_poll_s = 1,     -- plugged in / unplugged / helper gone
    after_poll_s = 1,       -- "Unplug" -> "All done" screen
    exit_confirm_s = 3,     -- EXIT: the second tap must come within this
    draw_tap_ms = 300,      -- a shorter touch of DRAW (no pad finger) locks/unlocks it
    bar_px = 250,           -- the button bar at the bottom (at least)
    -- session check (dead-man feeding, helper gone) and old charge markers
    sys = "",               -- prefix for /sys paths (PC tests only)
    proc = "/proc",
    pidfile = "/tmp/kusbtab.pid",
    restore_lock = "/tmp/kusbtab.restore.lock",
    -- pause marker of v0.4.0 and older (restore.sh writes 1 only if it exists)
    charge_marker_tmp = "/tmp/kusbtab.charge_paused",
    restore_marker = "usbtablet-charge-v2",   -- restore.sh must contain this (has --feed-deadman)
    session_check_s = 60,   -- session check: every minute (and once at start)
    feed_every_s = 240,     -- re-arm the 600 s dead-man at most this often
    deadman_s = 600,
    feed_cmd = "if command -v setsid >/dev/null 2>&1; then setsid sh %s --feed-deadman %d; else sh %s --feed-deadman %d; fi </dev/null >/dev/null 2>&1 &",
    -- one-tap start (round 10): the helper files ship in <plugin>/helper/
    -- and are copied to tmp (/mnt/us is a fuse mount; nothing runs from it)
    tmp = "/tmp",
    helper_dir = nil,       -- set below from this file's own path
    helper_files = { "kusbtab", "setup.sh", "restore.sh" },
    helper_sums = "helper.sha256",
    gadget_dir = "/sys/kernel/config/usb_gadget/tab",
    setup_poll_s = 0.5,     -- check the running stage twice a second
    stage_timeout_s = 90,   -- a setup.sh stage takes at most ~15 s
    restore_timeout_s = 450, -- a cancel waiter (<= ~200 s) + restore.sh (60 s cable wait)
    cancel_wait_s = 90,     -- cancel: wait this long for the running stage
    input_prefix = "/dev/input/",  -- KOReader's input fds: close-on-exec
}
do
    local src = debug and debug.getinfo and debug.getinfo(1, "S")
    local dir = src and type(src.source) == "string" and src.source:match("^@(.*)/[^/]*$")
    -- KOReader dofile()s plugins by a path relative to its own directory:
    -- make it absolute (the setup shell commands change directory)
    if dir and dir:sub(1, 1) ~= "/" and lfs.currentdir then
        local cwd = lfs.currentdir()
        if cwd then dir = cwd .. "/" .. dir:gsub("^%./", "") end
    end
    CFG.helper_dir = (dir or ".") .. "/helper"
end
-- Crash marker of v0.4.0 and older: existed while that version had charging
-- paused. In KOReader's settings dir (survives a crash and a reboot); this
-- version never writes it, only switches charging back on if it is found.
do
    local ok, DataStorage = pcall(require, "datastorage")
    CFG.charge_marker = (ok and DataStorage and DataStorage.getSettingsDir
        and DataStorage:getSettingsDir() or "/tmp") .. "/usbtablet.charge_paused"
end

-- Session state. Module level, and kept in package.loaded, so the reader and
-- the file manager plugin instances (and a re-dofile of this file) share it:
-- switching UI can never leave a second wrapper behind.
local S = package.loaded["usbtablet_session_state"]
if type(S) ~= "table" then
    S = { active = false }
    package.loaded["usbtablet_session_state"] = S
end

local frame = ffi.new("int32_t[24]")   -- 6 records x 4 x 32 bit, little endian

local function u32(n)   -- store an unsigned 32-bit value in an int32 slot
    n = n % 4294967296
    if n >= 2147483648 then n = n - 4294967296 end
    return n
end

local function nowTime()
    -- wall clock, like the kernel's ev.time (CLOCK_REALTIME)
    local ok, time = pcall(require, "ui/time")
    if ok and time and time.realtime then
        local t = time.realtime()            -- fts = microseconds
        local sec = math.floor(t / 1000000)
        return sec, t - sec * 1000000
    end
    return os.time(), 0
end

local function evTime(ev)
    local tv = ev and ev.time
    if tv then
        local sec, usec = tonumber(tv.sec), tonumber(tv.usec)
        if sec and usec and sec > 0 and usec >= 0 and usec < 1000000 then
            return sec, usec
        end
    end
    return nowTime()
end

local stop  -- forward declaration
local inputFdsCloexec  -- forward declaration (one-tap start, below)

local function message(text)
    UIManager:nextTick(function()
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{ text = text })
    end)
end

local function closeFd()
    if S.fd and S.fd >= 0 then
        C.close(S.fd)
    end
    S.fd = nil
end

local function fillRecords(buf, recs, sec, usec)
    sec = u32(sec)
    for i = 0, #recs - 1 do
        local r = recs[i + 1]
        buf[i * 4] = sec
        buf[i * 4 + 1] = usec
        buf[i * 4 + 2] = r[1] + r[2] * 65536     -- u16 type, u16 code
        buf[i * 4 + 3] = r[3]
    end
end

-- A write() on S.fd failed: EAGAIN/EINTR = dropped (never block), EPIPE/ENXIO
-- = the helper is gone, else an error. Returns true if the session goes on.
local function writeFailed(n)
    local err = ffi.errno()
    if n and n < 0 and (err == EAGAIN or err == EINTR) then
        S.frames_dropped = (S.frames_dropped or 0) + 1   -- FIFO full: drop, never block
        return true
    end
    if n and n < 0 and (err == EPIPE or err == ENXIO) then
        stop("helper_gone")
    else
        stop("write_error", string.format("write() returned %s, errno %d", tostring(n), err or -1))
    end
    return false
end

-- One frame = one write(). Returns true if written or dropped (EAGAIN);
-- false if the session was stopped because of the error.
local function sendFrame(id, x, y, ink, sec, usec)
    if not S.fd then return false end
    fillRecords(frame, {
        { EV_MSC, MSC_RAW, CTL_MAGIC + (ink and CTL_INK_ON or CTL_INK_OFF) },
        { EV_ABS, ABS_MT_SLOT, 0 },
        { EV_ABS, ABS_MT_TRACKING_ID, id },
        { EV_ABS, ABS_MT_POSITION_X, x },
        { EV_ABS, ABS_MT_POSITION_Y, y },
        { EV_SYN, SYN_REPORT, 0 },
    }, sec, usec)
    local n = tonumber(C.write(S.fd, frame, FRAME_BYTES))
    if n == FRAME_BYTES then
        S.frames_sent = (S.frames_sent or 0) + 1
        return true
    end
    return writeFailed(n)
end

-- Control frame: MSC_RAW records with these values, then SYN_REPORT.
local ctl = ffi.new("int32_t[20]")
local function writeCtl(fd, values)
    local recs = {}
    for i, v in ipairs(values) do recs[i] = { EV_MSC, MSC_RAW, v } end
    recs[#recs + 1] = { EV_SYN, SYN_REPORT, 0 }
    local sec, usec = nowTime()
    fillRecords(ctl, recs, sec, usec)
    local bytes = 16 * #recs
    return tonumber(C.write(fd, ctl, bytes)), bytes
end

local function rangeValue(base, max)   -- 0x30/0x38 + bits 8..10 of max, ss = low 8 bits
    max = math.max(16, math.min(2047, math.floor(max)))
    return CTL_MAGIC + (max % 256) * 256 + base + math.floor(max / 256)
end

-- Tell kusbtab the mode and the pad area (one write, before any touch
-- frame). Returns true if the whole frame was written; anything else = the
-- helper may not know the mode, so the session must not start.
local function sendMode(fd, mode, xmax, ymax)
    local n, bytes = writeCtl(fd, {
        CTL_MAGIC + math.floor(mouseSpeed() / 10) * 256 + MODE_VALUE[mode],
        rangeValue(CTL_RANGE_X, xmax),
        rangeValue(CTL_RANGE_Y, ymax),
    })
    return n == bytes, ffi.errno()
end

-- One-shot button command (Left = click, Right = barrel). The frame also
-- carries the current DRAW level, so it never changes it.
local function sendCmd(cmd)
    if not S.fd then return false end
    local n, bytes = writeCtl(S.fd, { CTL_MAGIC + ((S.down and S.ink_sent) and CTL_INK_ON or CTL_INK_OFF), CTL_MAGIC + cmd })
    if n == bytes then
        S.cmds_sent = (S.cmds_sent or 0) + 1
        return true
    end
    return writeFailed(n)
end

-- ------------------------------------------------------------ keepalive --
local keepaliveTick
keepaliveTick = function()
    S.ka_scheduled = false
    if not S.active or not S.down then return end
    local ok, err = pcall(function()
        local sec, usec = nowTime()
        if sendFrame(S.last_id, S.last_x, S.last_y, S.ink_sent, sec, usec) and S.active and S.down then
            S.ka_scheduled = true
            UIManager:scheduleIn(CFG.keepalive_s, keepaliveTick)
        end
    end)
    if not ok then stop("lua_error", tostring(err)) end
end

local function armKeepalive()
    if not S.ka_scheduled then
        S.ka_scheduled = true
        UIManager:scheduleIn(CFG.keepalive_s, keepaliveTick)
    end
end

local function cancelKeepalive()
    UIManager:unschedule(keepaliveTick)
    S.ka_scheduled = false
end

-- AutoSuspend only sees input that reaches the UI; ours does not. Tell it.
local function noteActivity()
    local sec = os.time()
    if not S.last_activity or sec - S.last_activity >= CFG.activity_s then
        S.last_activity = sec
        if UIManager.event_hook and UIManager.event_hook.execute then
            pcall(UIManager.event_hook.execute, UIManager.event_hook, "InputEvent")
        end
    end
end

-- the pad finger: down/move (x, y inside the pad area), with the DRAW level
local function penDown(x, y, ink, sec, usec)
    if sendFrame(S.last_id, x, y, ink, sec, usec) then
        S.down, S.last_x, S.last_y, S.ink_sent = true, x, y, ink
        armKeepalive()
        noteActivity()
    end
end

-- the pad finger is gone: lift (never with ink)
local function penUp(sec, usec)
    cancelKeepalive()
    if S.down then
        S.down = false
        S.ink_sent = false
        sendFrame(-1, S.last_x, S.last_y, false, sec, usec)
    end
end

-- ------------------------------------- session check, old charge markers ---
-- The charge limit is the Smart charge limit plugin's job now (see the header).
-- What is left here:
-- - the session check (once at start, then every session_check_s): the
--   helper is gone (no FIFO) -> stop("helper_gone"); feeds the dead-man.
-- - clean-up after v0.4.0 and older, which paused charging itself and wrote
--   two markers before any 0: CFG.charge_marker (settings dir) and
--   CFG.charge_marker_tmp (/tmp, also read by restore.sh). A marker means
--   "paused by us": 1 is written over it (never over a 0 that is not ours:
--   thermal, Smart charge limit), and the markers are removed only after 1
--   was written. At plugin start and in stop().

local function readFile(p)
    local f = io.open(p, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function readTrim(p)
    local s = readFile(p)
    return s and s:match("^%s*(.-)%s*$")
end

local function writeFile(p, s)
    local f = io.open(p, "w")
    if not f then return false end
    local ok1 = f:write(s)
    local ok2 = f:close()       -- a sysfs write error shows up here
    return ok1 ~= nil and ok2 ~= nil and ok2 ~= false
end

local function psPath(rel) return CFG.sys .. "/sys/class/power_supply/" .. rel end
local function switchPath() return psPath("bd71827_bat/charging") end

local function udcState()
    local dir = CFG.sys .. "/sys/class/udc"
    local ok, iter, d = pcall(lfs.dir, dir)
    if not ok or not iter then return nil end
    for name in iter, d do
        if name ~= "." and name ~= ".." then
            return readTrim(dir .. "/" .. name .. "/state")
        end
    end
    return nil
end

-- The helper really runs: its FIFO, its pid (comm "kusbtab"), no restore.
local function helperAlive()
    if (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode") ~= "named pipe" then
        return false, "no FIFO"
    end
    if lfs.attributes(CFG.restore_lock, "mode") ~= nil then
        return false, "restore running"
    end
    local pid = tonumber((readFile(CFG.pidfile) or ""):match("^%s*(%d+)"))
    if not pid then return false, "no pid file" end
    if readTrim(CFG.proc .. "/" .. pid .. "/comm") ~= "kusbtab" then
        return false, "kusbtab not running"
    end
    return true
end

local function markersPresent()
    return lfs.attributes(CFG.charge_marker, "mode") ~= nil
        or lfs.attributes(CFG.charge_marker_tmp, "mode") ~= nil
end

-- /tmp/restore.sh is new enough (round 9+: --feed-deadman, charge_on)
local function restoreReady()
    local s = readFile(CFG.restore)
    return s ~= nil and s:find(CFG.restore_marker, 1, true) ~= nil
end

local function chargeOn(why)
    -- only an existing switch is written (never create a file of that name)
    local exists = lfs.attributes(switchPath(), "mode") == "file"
    local ok = exists and writeFile(switchPath(), "1")
    if ok or not exists then
        -- done (or nothing left to switch on): drop the markers
        os.remove(CFG.charge_marker)
        os.remove(CFG.charge_marker_tmp)
    end
    -- write failed: markers kept, so stop()/restore.sh/next start retry
    logger.info("usbtablet: charging switched on:", why, ok and "" or "(write failed)")
    return ok
end

local function feedDeadman()
    local now = os.time()
    if S.last_feed and now >= S.last_feed and now - S.last_feed < CFG.feed_every_s then return end
    if udcState() ~= "configured" or not helperAlive() or not restoreReady() then return end
    S.last_feed = now
    S.feeds = (S.feeds or 0) + 1
    pcall(inputFdsCloexec)   -- the dead-man timer must not inherit KOReader's input fds
    os.execute(string.format(CFG.feed_cmd, CFG.restore, CFG.deadman_s, CFG.restore, CFG.deadman_s))
end

-- The Smart charge limit plugin's API (PluginShare.smartcharge, api 1), or nil.
-- Looked up at every use (never rely on the plugin load order).
local function smartcharge()
    local ok, PS = pcall(require, "pluginshare")
    local sc = ok and type(PS) == "table" and PS.smartcharge or nil
    if type(sc) == "table" and sc.api == 1 then return sc end
    return nil
end

-- Once at session start: let Smart charge limit decide now instead of within
-- its next 60 s check. Never hold(): that would keep charging on to 100 %.
local function smartchargeCheck()
    local sc = smartcharge()
    if sc and type(sc.check) == "function" then pcall(sc.check, "usbtablet") end
end

local function sessionCheck()
    if udcState() == "configured" then S.ever_configured = true end
    -- kusbtab and restore.sh both remove the FIFO: the helper is gone
    if (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode") ~= "named pipe" then
        stop("helper_gone")
        return
    end
    if S.active then feedDeadman() end
end

local sessionTick
sessionTick = function()
    if not S.active then return end
    local ok, err = pcall(sessionCheck)
    if not ok then
        logger.err("usbtablet: session check failed:", err)
        stop("lua_error", "session check: " .. tostring(err))
        return
    end
    if S.active then UIManager:scheduleIn(CFG.session_check_s, sessionTick) end
end

-- stop(): synchronous, before restore.sh runs. Only an old version's pause.
local function chargeEnd()
    UIManager:unschedule(sessionTick)
    if markersPresent() then
        chargeOn("session end (pause marker of an older version)")
    end
end

-- ------------------------------------------------------- restore -------
local function runRestore()
    if lfs.attributes(CFG.restore, "mode") == "file" then
        local cmd = string.format(CFG.restore_cmd, CFG.restore, CFG.restore)
        logger.info("usbtablet: running", cmd)
        pcall(inputFdsCloexec)   -- restore.sh may re-arm a long-lived timer
        os.execute(cmd)
        return true
    end
    logger.info("usbtablet:", CFG.restore, "not found, nothing to restore")
    return false
end

-- A write() to a FIFO whose reader is gone raises SIGPIPE, which kills the
-- whole of KOReader unless it is ignored. KOReader ignores it (SigIgn 0x1004
-- on the device); check rather than assume. Bit 0x1000 = 1 << (13 - 1).
-- SigIgn is 16 hex digits (64 bits): only the low 4 are parsed, as a full
-- parse would not fit a double exactly. Any doubt = false.
local function sigpipeIgnored()
    local ok, res = pcall(function()
        local f = io.open(CFG.proc_status, "r")
        if not f then return false end
        local text = f:read("*a")
        f:close()
        local hex = text and text:match("\nSigIgn:%s*(%x+)")
        if not hex or #hex < 4 then return false end
        local low = tonumber(hex:sub(-4), 16)
        return low ~= nil and bit.band(low, 0x1000) ~= 0
    end)
    return ok and res == true
end

local function openFifo()
    local fd = tonumber(C.open(CFG.fifo, bit.bor(O_WRONLY, O_NONBLOCK, O_CLOEXEC, O_NOFOLLOW)))
    if fd >= 0 then return fd end
    return nil, ffi.errno()
end

-- ------------------------------------------------- one-tap start (r10) ---
-- No running helper: copy <plugin>/helper/{kusbtab,setup.sh,restore.sh} to
-- /tmp, check them against helper.sha256, then run the existing setup.sh
-- stages one by one, each in the background (setsid), polling for its exit
-- code, so KOReader's UI never waits on a stage. Every guard stays in
-- setup.sh; the plugin adds none of its own except "cable out" before it
-- starts anything (the same three readings setup.sh checks again).
-- Any failure: restore.sh. Cancel (tap), suspend, close, exit: wait for the
-- running stage to end (killed after CFG.cancel_wait_s), then restore.sh;
-- that waiter is a separate process, so it also runs if KOReader exits.
local SetupScreen
local cancelSetup   -- forward declaration
local setupPoll

pcall(ffi.cdef, [[
int fcntl(int, int, ...);
long readlink(const char *, char *, unsigned long);
]])

-- KOReader's /dev/input fds (event1 carries its EVIOCGRAB) must not leak
-- into the long-lived helper and timers started from here: mark them
-- close-on-exec (the fds keep working in KOReader itself).
inputFdsCloexec = function()
    local ok, iter, d = pcall(lfs.dir, "/proc/self/fd")
    if not ok or not iter then return end
    local fds = {}
    for name in iter, d do
        local n = tonumber(name)
        if n and n > 2 then fds[#fds + 1] = n end
    end
    local buf = ffi.new("char[512]")
    for _, n in ipairs(fds) do
        local len = tonumber(C.readlink("/proc/self/fd/" .. n, buf, 511))
        if len and len > 0 then
            local target = ffi.string(buf, len)
            if target:sub(1, #CFG.input_prefix) == CFG.input_prefix then
                local fl = tonumber(C.fcntl(n, 1))                -- F_GETFD
                if fl and fl >= 0 and bit.band(fl, 1) == 0 then
                    C.fcntl(n, 2, ffi.new("int", bit.bor(fl, 1)))  -- F_SETFD FD_CLOEXEC
                    logger.info("usbtablet: fd", n, target, "set close-on-exec")
                end
            end
        end
    end
end

local function shq(s)
    return "'" .. (tostring(s):gsub("'", "'\\''")) .. "'"
end

-- Stage files are per setup run (<tmp>/usbtablet.stage.<run>.*), so a
-- waiter of a cancelled run can never mistake a later run's files for its own.
local setup_runs = 0
local function newStageBase()
    setup_runs = setup_runs + 1
    return string.format("%s/usbtablet.stage.%d.%d", CFG.tmp, os.time(), setup_runs)
end

-- run cmd in its own session in the background; its exit code lands in
-- <base>.rc (written to .rc.tmp, then renamed), its output in <base>.out,
-- the pid of its session leader (= process group) in <base>.pid
local function launchStage(b, cmd)
    os.remove(b .. ".rc"); os.remove(b .. ".rc.tmp"); os.remove(b .. ".pid"); os.remove(b .. ".out")
    pcall(inputFdsCloexec)
    local inner = "echo $$ > " .. shq(b .. ".pid") .. "; unset LD_LIBRARY_PATH LD_PRELOAD; ( "
        .. cmd .. " ) > " .. shq(b .. ".out") .. " 2>&1 </dev/null; echo $? > " .. shq(b .. ".rc.tmp")
        .. "; mv -f " .. shq(b .. ".rc.tmp") .. " " .. shq(b .. ".rc")
    local line = "if command -v setsid >/dev/null 2>&1; then setsid sh -c " .. shq(inner)
        .. "; else sh -c " .. shq(inner) .. "; fi </dev/null >/dev/null 2>&1 &"
    logger.info("usbtablet: setup stage:", cmd)
    os.execute(line)
end

local function cancelDir() return CFG.tmp .. "/usbtablet.cancel" end

-- after a cancel or a timeout: wait for the running stage (after wait_s:
-- kill its process group and wait up to 30 s for it to be gone), THEN
-- restore.sh; never both at once. The cancel dir exists from now until that
-- restore has finished (created here, synchronously, so a Start right after
-- the cancel already sees it); it holds the waiter's pid, and the waiter
-- carries the marker "usbtablet-cancel" in its command line (setupSteps'
-- "clearing" step waits for it and removes a stale one).
local function launchCancelWaiter(b, wait_s)
    local cd = cancelDir()
    if not (lfs.mkdir and lfs.mkdir(cd)) then os.execute("mkdir " .. shq(cd) .. " 2>/dev/null") end
    local inner = "echo $$ > " .. shq(cd .. "/pid") .. "; unset LD_LIBRARY_PATH LD_PRELOAD; n=0; while [ ! -e " .. shq(b .. ".rc") .. " ] && [ $n -lt "
        .. math.floor(wait_s) .. " ]; do sleep 1; n=$((n + 1)); done; if [ ! -e " .. shq(b .. ".rc")
        .. " ]; then p=$(cat " .. shq(b .. ".pid") .. " 2>/dev/null); if [ -n \"$p\" ]; then kill -TERM -\"$p\" 2>/dev/null; n=0; "
        .. "while kill -0 -\"$p\" 2>/dev/null && [ $n -lt 30 ]; do sleep 1; n=$((n + 1)); done; fi; fi; [ -f "
        .. shq(CFG.restore) .. " ] && sh " .. shq(CFG.restore) .. " koplugin-cancel; rm -f " .. shq(b) .. ".*; rm -rf " .. shq(cd)
    pcall(inputFdsCloexec)
    os.execute("if command -v setsid >/dev/null 2>&1; then setsid sh -c " .. shq(inner)
        .. " usbtablet-cancel; else sh -c " .. shq(inner) .. " usbtablet-cancel; fi </dev/null >/dev/null 2>&1 &")
end

-- the cable is out: the same three readings as setup.sh/restore.sh
local function cableOut()
    local st = udcState()
    local ac = readTrim(psPath("bd71827_ac/online"))
    local bs = readTrim(psPath("bd71827_bat/status"))
    return st == "not attached" and ac == "0" and bs ~= "Charging" and bs ~= "Full", st, ac, bs
end

-- the stock gadget owns the UDC (setup.sh's preflight needs it; else restore first)
local function stockBound()
    local dir = CFG.sys .. "/sys/class/udc"
    local ok, iter, d = pcall(lfs.dir, dir)
    if not ok or not iter then return false end
    for name in iter, d do
        if name ~= "." and name ~= ".." then
            local u = readFile(dir .. "/" .. name .. "/uevent")
            return u ~= nil and (u:find("USB_UDC_DRIVER=g_mass_storage\n", 1, true) ~= nil
                or u:match("USB_UDC_DRIVER=g_mass_storage%s*$") ~= nil)
        end
    end
    return false
end

-- something of an earlier session is left: restore.sh runs first
local function setupDirty()
    if lfs.attributes(cancelDir(), "mode") ~= nil then return true, "cancel still running" end
    if lfs.attributes(CFG.gadget_dir, "mode") ~= nil then return true, "gadget dir" end
    if (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode") ~= nil then return true, "FIFO" end
    if lfs.attributes(CFG.restore_lock, "mode") ~= nil then return true, "restore lock" end
    local pid = tonumber((readFile(CFG.pidfile) or ""):match("^%s*(%d+)"))
    if pid and readTrim(CFG.proc .. "/" .. pid .. "/comm") == "kusbtab" then return true, "kusbtab" end
    if not stockBound() then return true, "stock gadget not bound" end
    return false
end

local function helperFilesPresent()
    for _, f in ipairs(CFG.helper_files) do
        if lfs.attributes(CFG.helper_dir .. "/" .. f, "mode") ~= "file" then return false, f end
    end
    if lfs.attributes(CFG.helper_dir .. "/" .. CFG.helper_sums, "mode") ~= "file" then
        return false, CFG.helper_sums
    end
    return true
end

-- copy to <name>.new, check the copies, then rename over the old files (a
-- running /tmp/kusbtab or a restore.sh being read by a timer keeps its old
-- inode); finally check the files in place
local function copyCmd()
    local H, T = CFG.helper_dir, CFG.tmp
    local names = table.concat(CFG.helper_files, " ")
    -- H is resolved to an absolute path in the shell (the commands cd to T)
    local sums = "\"$H\"/" .. shq(CFG.helper_sums)
    return "H=$(cd " .. shq(H) .. " && pwd) && cd \"$H\" || { echo \"ERROR: no helper folder\" " .. shq(H) .. "; exit 1; }; for f in " .. names .. "; do cp \"$f\" " .. shq(T) .. "/.usbtablet.new.\"$f\" || { echo \"ERROR: cannot copy $f to\" " .. shq(T) .. "; exit 1; }; done; "
        .. "cd " .. shq(T) .. " || exit 1; "
        .. "sed 's#  #  .usbtablet.new.#' " .. sums .. " > .usbtablet.new.sums && sha256sum -c .usbtablet.new.sums"
        .. " || { echo \"ERROR: the helper files in the plugin folder do not match " .. CFG.helper_sums .. " (reinstall the plugin)\"; rm -f .usbtablet.new.*; exit 1; }; "
        .. "chmod 755 .usbtablet.new.kusbtab; chmod 644 .usbtablet.new.setup.sh .usbtablet.new.restore.sh; "
        .. "for f in " .. names .. "; do mv -f .usbtablet.new.\"$f\" \"$f\" || { echo \"ERROR: cannot put $f in place\"; exit 1; }; done; "
        .. "rm -f .usbtablet.new.sums; sha256sum -c " .. sums
        .. " || { echo \"ERROR: the copies in\" " .. shq(T) .. " \"do not match " .. CFG.helper_sums .. "\"; exit 1; }"
end

-- ------------------------------------------------------------- layout ---
-- Every screen is a pure layout: a list of elements in screen pixels of the
-- current rotation (w x h), built from the mockups.
-- The same list is painted and hit-tested. Element fields:
--   id, x, y, w, h       rectangle (hit-testable if hit = true)
--   box = border px, r = corner radius, fill = "black" | "white"
--   icon = "x" | "plug" | "tick" | "check" (with state) | "corners" | "rule"
--   texts = { { t, x, y, px, bold, grey, a = "mm"|"lm"|"la", maxw, maxh } }
-- px are real screen pixels (Font sizes are converted). Every text has a
-- maxw (and maxh): painting shrinks it to fit, then cuts it with an ellipsis.
local function txt(t, x, y, px, o)
    o = o or {}
    return { t = t, x = math.floor(x), y = math.floor(y), px = px, bold = o.bold, grey = o.grey,
             a = o.a or "mm", maxw = math.floor(o.maxw), maxh = math.floor(o.maxh or px * 1.6) }
end

local function button(id, x, y, w, h, label, px, o)
    o = o or {}
    local e = { id = id, x = math.floor(x), y = math.floor(y), w = math.floor(w), h = math.floor(h),
                box = o.bw or 5, r = o.r or 22, hit = o.hit ~= false,
                fill = o.on and "black" or "white", inv = o.on, texts = {} }
    local cx, cy = e.x + e.w / 2, e.y + e.h / 2
    if o.sub then
        e.texts[1] = txt(label, cx, cy - 28 - math.max(0, px - 84) * 0.3, px,
            { bold = true, maxw = e.w - 24, maxh = e.h * 0.55, grey = o.grey })
        e.texts[2] = txt(o.sub, cx, cy + 42 + math.max(0, px - 84) * 1.1, o.subpx or 36,
            { maxw = e.w - 24, maxh = e.h * 0.3, grey = o.grey })
    else
        e.texts[1] = txt(label, cx, cy, px, { bold = true, maxw = e.w - 24, maxh = e.h - 16, grey = o.grey })
    end
    return e
end

local function closeButton(w)
    return { id = "close", x = w - 186, y = 60, w = 116, h = 110, box = 5, r = 22, hit = true, icon = "x", texts = {} }
end

local function rule(x, y, w, t)
    return { id = "rule", x = math.floor(x), y = math.floor(y), w = math.floor(w), h = t or 3, fill = "black", texts = {} }
end

local function tile(id, x, y, w, h, title, lines, land)
    local e = { id = id, x = x, y = y, w = w, h = h, box = 7, r = 22, hit = true, fill = "white", texts = {} }
    local cy = y + h / 2
    local lx, mw = x + 55, w - 110
    if land then
        e.texts[1] = txt(title, lx, cy - 130, 96, { bold = true, a = "lm", maxw = mw })
        for i, l in ipairs(lines) do e.texts[#e.texts + 1] = txt(l, lx, cy - 5 + 65 * i, 44, { a = "lm", maxw = mw }) end
    else
        e.texts[1] = txt(title, lx, cy - 80, 96, { bold = true, a = "lm", maxw = mw })
        for i, l in ipairs(lines) do e.texts[#e.texts + 1] = txt(l, lx, cy - 25 + 65 * i, 44, { a = "lm", maxw = mw }) end
    end
    return e
end

-- tile texts: portrait 2 lines, landscape 3 (the tiles are narrower)
local TILE_TEXT = {
    mousedraw = { _("Mouse & draw"), { _("Slide to move, tap to click."), _("Hold DRAW to draw.") },
                  { _("Slide to move,"), _("tap to click."), _("Hold DRAW to draw.") } },
    pen = { _("Pen tablet"), { _("Touch a spot, the pen goes to that"), _("spot on your monitor. Held sideways.") },
            { _("Touch a spot, the pen goes"), _("to that spot on your"), _("monitor. Held sideways.") } },
    absmouse = { _("Absolute mouse"), { _("Like Pen tablet, but acts as a mouse."), _("For apps that don't work well with a pen.") },
                 { _("Like Pen tablet, but acts"), _("as a mouse. For apps that"), _("don't work well with a pen.") } },
}
local function modeTile(mode, x, y, w, h, land)
    local t = TILE_TEXT[mode]
    return tile("tile:" .. mode, x, y, w, h, t[1], land and t[3] or t[2], land)
end

-- the settings rows: key, title, { option labels }, { option values },
-- current value, { description lines }, section ("mouse" | "pen")
local function settingRows()
    local speeds, sl = {}, {}
    for i, s in ipairs(MOUSE_SPEEDS) do speeds[i] = s[1]; sl[i] = s[2] end
    return {
        { "usbtablet_orientation", _("Screen"), { _("Portrait"), _("Landscape") }, { "portrait", "landscape" }, orientation(),
          { _("Hold the Kindle upright or sideways.") }, "mouse" },
        { "usbtablet_mouse_speed", _("Pointer speed"), sl, speeds, mouseSpeed(),
          { _("How far the pointer moves when you slide.") }, "mouse" },
        { "usbtablet_draw_side", _("DRAW button"), { _("Left"), _("Right") }, { "left", "right" }, drawSide(),
          { _("Side for your free hand, in both modes.") }, "mouse" },
        { "usbtablet_monitor", _("Monitor shape"), { "16:9", "16:10", _("Stretch") }, MONITORS, monitorShape(),
          { _("Match your monitor so circles stay round."), _("Stretch fills the Kindle but squashes shapes.") }, "pen" },
    }
end

-- Split a text into lines of about maxw px (the layout cannot measure:
-- estimated at 0.55 em a character). Breaks after ", " or before " › "
-- when one fits, else at the last space that fits. Painting still shrinks
-- a line that turns out too wide (fitText).
local function wrapText(s, px, maxw)
    local function len(t) local _, n = t:gsub("[^\128-\191]", ""); return n end
    local fits = function(t) return len(t) * px * 0.55 <= maxw end
    local lines = {}
    while not fits(s) do
        -- good: the last ", " / " ›" break that fits; even: the break that
        -- splits the most evenly into two lines that both fit; best: the last
        -- space that fits
        local best, good, even, diff
        for i = 2, #s - 1 do
            if s:sub(i, i) == " " and fits(s:sub(1, i - 1)) then
                local prev, rest = s:sub(i - 1, i - 1), s:sub(i + 1)
                if rest:sub(1, 1) ~= "%" then   -- never "80" / "%"
                    best = i
                    if prev == "," or rest:sub(1, 3) == "›" then good = i end
                    local d = math.abs(len(s:sub(1, i - 1)) - len(rest))
                    if fits(rest) and (not diff or d < diff) then even, diff = i, d end
                end
            end
        end
        local cut = good or even or best
        if not cut then break end
        lines[#lines + 1] = s:sub(1, cut - 1)
        s = s:sub(cut + 1)
    end
    lines[#lines + 1] = s
    return lines
end

local Layout = {}

-- start / settings / more. info = { battery = n or nil, cable = text } (start),
-- { charge = { line1, line2 } } (settings: the Smart charge limit state)
function Layout.menu(w, h, page, info)
    local land = w > h
    local L = { w = w, h = h, kind = "menu", page = page, els = {} }
    local E = L.els
    local title = page == "settings" and _("Settings") or page == "more" and _("More") or _("USB tablet")
    E[#E + 1] = { id = "title", x = 70, y = 60, w = w - 300, h = 120, texts = { txt(title, 70, 60, 84, { bold = true, a = "la", maxw = w - 300, maxh = 125 }) } }
    E[#E + 1] = closeButton(w)
    if page == "settings" then
        -- sections (grey caps header over a rule), then rows: a bold title,
        -- grey description lines, a row of option buttons
        -- (usb-tablet/mockups/settings-v2.png)
        local function section(id, x, y, cw, label)
            E[#E + 1] = { id = "section:" .. id, x = x, y = y, w = cw, h = 50,
                          texts = { txt(label, x, y, 38, { bold = true, grey = true, a = "la", maxw = cw, maxh = 57 }) } }
            E[#E + 1] = rule(x, y + 50, cw)
            return y + 72
        end
        local rows = settingRows()
        local function row(i, x, y, cw)
            local r = rows[i]
            local texts = { txt(r[2], x, y, 46, { bold = true, a = "la", maxw = cw, maxh = 69 }) }
            local yy = y + 58
            for _, l in ipairs(r[6]) do
                texts[#texts + 1] = txt(l, x, yy, 36, { grey = true, a = "la", maxw = cw, maxh = 54 })
                yy = yy + 44
            end
            local by = yy + 6
            E[#E + 1] = { id = "rowtitle:" .. r[1], x = x, y = y, w = cw, h = by - y, texts = texts }
            local n = #r[3]
            local bw = (cw - 20 * (n - 1)) / n
            for j = 1, n do
                local b = button("opt:" .. i .. ":" .. j, x + (j - 1) * (bw + 20), by, bw, 104, r[3][j], 42, { on = r[4][j] == r[5] })
                b.row = i
                E[#E + 1] = b
            end
            return by + 104 + 30
        end
        local function rowsOf(sec, x, y, cw)
            for i, r in ipairs(rows) do if r[7] == sec then y = row(i, x, y, cw) end end
            return y
        end
        -- the charge limit: read-only, from the Smart charge limit plugin.
        -- Its lines are wrapped to the column (landscape: narrow).
        local function charge(x, y, cw)
            local c = (info and info.charge) or {}
            E[#E + 1] = { id = "rowtitle:charge", x = x, y = y, w = cw, h = 66,
                          texts = { txt(_("Charge limit"), x, y, 46, { bold = true, a = "la", maxw = cw, maxh = 66 }) } }
            local texts, ly = {}, y + 66
            local l1 = wrapText(c[1] or "", 42, cw)
            for _, l in ipairs(l1) do
                texts[#texts + 1] = txt(l, x, ly, 42, { a = "la", maxw = cw, maxh = 62 })
                ly = ly + 52
            end
            ly = ly + 4 + 6 * (#l1 - 1)
            local bottom = ly
            if c[2] then
                for _, l in ipairs(wrapText(c[2], 36, cw)) do
                    texts[#texts + 1] = txt(l, x, ly, 36, { grey = true, a = "la", maxw = cw, maxh = 54 })
                    bottom = ly + 50
                    ly = ly + 46
                end
            end
            E[#E + 1] = { id = "charge", x = x, y = y + 66, w = cw, h = bottom - y - 66, texts = texts }
        end
        if land then
            local cw = 729
            rowsOf("mouse", 70, section("mouse", 70, 210, cw, _("MOUSE & DRAW")), cw)
            local y = rowsOf("pen", 849, section("pen", 849, 210, cw, _("PEN TABLET & ABSOLUTE MOUSE")), cw)
            charge(849, section("battery", 849, y + 10, cw, _("BATTERY")), cw)
        else
            local cw = w - 140
            local y = rowsOf("mouse", 70, section("mouse", 70, 200, cw, _("MOUSE & DRAW")), cw)
            y = rowsOf("pen", 70, section("pen", 70, y, cw, _("PEN TABLET & ABSOLUTE MOUSE")), cw)
            charge(70, section("battery", 70, y, cw, _("BATTERY")), cw)
        end
        return L
    end
    if page == "more" then
        if land then E[#E + 1] = modeTile("absmouse", 70, 270, 742, 520, true)
        else E[#E + 1] = modeTile("absmouse", 70, 280, w - 140, 400, false) end
        return L
    end
    local status = (info and info.battery) and string.format(_("Battery %d%%"), info.battery) or nil
    if info and info.cable then status = status and (status .. "  ·  " .. info.cable) or info.cable end
    E[#E + 1] = { id = "status", x = 72, y = 180, w = w - 144, h = 60,
                  texts = { txt(status or "", 72, 180, 40, { grey = true, a = "la", maxw = w - 144, maxh = 60 }) } }
    local foot
    if land then
        E[#E + 1] = modeTile("mousedraw", 70, 270, 742, 520, true)
        E[#E + 1] = modeTile("pen", 836, 270, 742, 520, true)
        E[#E + 1] = button("settings", 70, 830, 742, 150, _("Settings"), 52)
        E[#E + 1] = button("more", 836, 830, 742, 150, _("More…"), 52)
        foot = 1110
    else
        E[#E + 1] = modeTile("mousedraw", 70, 280, w - 140, 400, false)
        E[#E + 1] = modeTile("pen", 70, 720, w - 140, 400, false)
        E[#E + 1] = button("settings", 70, 1170, (w - 168) / 2, 150, _("Settings"), 52)
        E[#E + 1] = button("more", 70 + (w - 168) / 2 + 28, 1170, (w - 168) / 2, 150, _("More…"), 52)
        foot = 1470
    end
    E[#E + 1] = rule(70, foot - 70, w - 140)
    E[#E + 1] = { id = "footer", x = 70, y = foot - 40, w = w - 140, h = 80,
                  texts = { txt(_("Tap a mode, wait, then plug in the cable."), w / 2, foot, 44, { maxw = w - 140 }) } }
    return L
end

-- the setup checklist: rows = { label, state ("done" | "cur" | "todo") }
local SETUP_ROWS = { _("Checking battery and cable"), _("Starting the safety timer"), _("Switching off normal USB"),
                     _("Creating the tablet"), _("Starting the helper"), _("Switching it on") }
function Layout.setup(w, h, mode, cur_row)
    local land = w > h
    local L = { w = w, h = h, kind = "setup", els = {} }
    local E = L.els
    E[#E + 1] = { id = "title", x = 70, y = 80, w = w - 140, h = 115, texts = { txt(_("Getting ready…"), 70, 80, 80, { bold = true, a = "la", maxw = w - 140, maxh = 115 }) } }
    E[#E + 1] = { id = "sub", x = 72, y = 195, w = w - 144, h = 65,
                  texts = { txt((MODE_NAME[mode] or "") .. "  ·  " .. _("keep the cable unplugged"), 72, 195, 42, { grey = true, a = "la", maxw = w - 144, maxh = 65 }) } }
    for i, label in ipairs(SETUP_ROWS) do
        local x = land and (80 + 800 * math.floor((i - 1) / 3)) or 80
        local y = land and (350 + 170 * ((i - 1) % 3)) or (330 + 135 * (i - 1))
        local state = i < cur_row and "done" or i == cur_row and "cur" or "todo"
        local rw = land and 760 or (w - 140)
        E[#E + 1] = { id = "row:" .. i, x = x, y = y - 10, w = rw, h = 92, icon = "check", state = state, cbx = x, cby = y,
                      texts = { txt(label, x + 105, y + 36, 48, { bold = state == "cur", grey = state == "todo", a = "lm",
                                                                  maxw = rw - 115, maxh = 80 }) } }
    end
    E[#E + 1] = button("cancel", w / 2 - 300, h - 240, 600, 160, _("Cancel"), 60)
    return L
end

local function plugIcon(cx, top)
    return { id = "icon", x = math.floor(cx - 130), y = top, w = 260, h = 360, icon = "plug", texts = {} }
end

-- "Plug in the cable now" (session phase "plug"; hit-tested on raw touches)
function Layout.plug(w, h)
    local land = w > h
    local L = { w = w, h = h, kind = "plug", els = {} }
    local E = L.els
    local cx = w / 2
    local top = land and 80 or 160
    E[#E + 1] = plugIcon(cx, top)
    local y = top + (land and 460 or 540)
    if land then
        E[#E + 1] = { id = "head", x = 40, y = y - 60, w = w - 80, h = 160, texts = { txt(_("Plug in the cable now"), cx, y + 20, 108, { bold = true, maxw = w - 100 }) } }
        y = y + 150
    else
        E[#E + 1] = { id = "head", x = 40, y = y - 90, w = w - 80, h = 330, texts = {
            txt(_("Plug in"), cx, y, 130, { bold = true, maxw = w - 100 }),
            txt(_("the cable now"), cx, y + 150, 100, { bold = true, maxw = w - 100 }) } }
        y = y + 310
    end
    E[#E + 1] = { id = "lines", x = 40, y = y - 40, w = w - 80, h = 150, texts = {
        txt(_("Connect the Kindle to your computer."), cx, y, 46, { maxw = w - 100 }),
        txt(_("Waits 10 minutes, then switches back."), cx, y + 70, 42, { grey = true, maxw = w - 100 }) } }
    -- fallback if the UDC never reads "configured" (not seen on the device yet)
    E[#E + 1] = { id = "continue", x = 70, y = h - 345, w = w - 140, h = 90, hit = true, texts = {
        txt(_("Already connected? Tap here."), cx, h - 300, 38, { grey = true, maxw = w - 160 }) } }
    E[#E + 1] = button("cancel", cx - 300, h - 240, 600, 160, _("Cancel"), 60)
    return L
end

-- after the session: "unplug" | "wait" | "done"
function Layout.after(w, h, state)
    local land = w > h
    local L = { w = w, h = h, kind = "after", state = state, els = {} }
    local E = L.els
    local cx = w / 2
    local top = land and 60 or 180
    local ty = land and 560 or 760
    if state == "done" then
        E[#E + 1] = { id = "icon", x = math.floor(cx - 160), y = top + 80, w = 320, h = 320, icon = "tick", texts = {} }
    else
        E[#E + 1] = plugIcon(cx, top)
    end
    local t, l1, l2
    if state == "unplug" then
        t, l1, l2 = _("Unplug"), _("Take the cable out."), _("The Kindle then switches back.")
    elseif state == "wait" then
        t, l1, l2 = _("Switching back…"), _("Setting USB back to normal."), _("This takes a few seconds.")
    else
        t, l1, l2 = _("All done"), _("USB is back to normal."), _("You can plug in to charge.")
    end
    E[#E + 1] = { id = "msg", x = 40, y = ty - 80, w = w - 80, h = 320, texts = {
        txt(t, cx, ty, 96, { bold = true, maxw = w - 100 }),
        txt(l1, cx, ty + 140, 46, { maxw = w - 100 }),
        txt(l2, cx, ty + 215, 42, { grey = true, maxw = w - 100 }) } }
    E[#E + 1] = button("close", cx - 300, h - 240, 600, 160, _("Close"), 60)
    return L
end

-- Pen / absolute mouse: the pad area keeps the monitor's shape (letterbox
-- or pillarbox) above a bar of at least CFG.bar_px.
local function monitorArea(w, h, shape)
    local avail = h - CFG.bar_px
    if shape == "stretch" then return { x = 0, y = 0, w = w, h = avail } end
    local num, den = 16, (shape == "16:10" and 10 or 9)
    local ah = math.floor(w * den / num)
    if ah <= avail then return { x = 0, y = 0, w = w, h = ah } end
    local aw = math.floor(avail * num / den)
    return { x = math.floor((w - aw) / 2), y = 0, w = aw, h = avail }
end

local function corners(a)
    return { id = "corners", x = a.x + 8, y = a.y + 8, w = a.w - 16, h = a.h - 16, icon = "corners", texts = {} }
end

-- mirror the bar for "DRAW button side: Right"
local function mirror(L, from)
    for i = from, #L.els do
        local e = L.els[i]
        local nx = L.w - e.x - e.w
        local dx = nx - e.x
        e.x = nx
        for _, t in ipairs(e.texts) do
            if t.a == "mm" then t.x = t.x + dx else t.x = L.w - t.x - t.maxw end
        end
    end
end

-- The session screens. st = { mode, lock, exit_armed, battery, side, shape }
function Layout.pad(w, h, st)
    local L = { w = w, h = h, kind = "pad", mode = st.mode, els = {} }
    local E = L.els
    local cx = w / 2
    local exit_label, exit_sub = st.exit_armed and _("SURE?") or _("EXIT"), st.exit_armed and _("tap") or _("×2")
    if st.mode == "mousedraw" then
        local ah = h - CFG.bar_px
        L.zone = { x = 0, y = 0, w = w, h = ah }
        L.area = L.zone
        E[#E + 1] = corners(L.area)
        local cy = ah / 2
        local hint
        if st.lock then
            hint = { txt(_("Drawing is on"), cx, cy - 60, 76, { bold = true, grey = true, maxw = w - 80 }),
                     txt(_("Slide to draw"), cx, cy + 40, 48, { grey = true, maxw = w - 80 }),
                     txt(_("Hold the black button to move without drawing"), cx, cy + 110, 42, { grey = true, maxw = w - 80 }) }
        else
            hint = { txt(_("Slide to move"), cx, cy - 90, 76, { bold = true, grey = true, maxw = w - 80 }),
                     txt(_("Tap to click  ·  tap, then slide to drag"), cx, cy + 10, 46, { grey = true, maxw = w - 80 }),
                     txt(_("Hold DRAW and slide to draw"), cx, cy + 90, 46, { grey = true, maxw = w - 80 }) }
        end
        E[#E + 1] = { id = "hint", x = 40, y = math.floor(cy - 160), w = w - 80, h = 320, texts = hint }
        E[#E + 1] = rule(0, ah - 3, w, 6)
        local first = #E + 1
        local y, bh = ah + 20, CFG.bar_px - 40
        local land = w > h
        local dw, side = land and 700 or 520, land and 300 or 210
        E[#E + 1] = button("draw", 20, y, dw, bh, st.lock and _("DRAWING") or _("DRAW"), 80,
            { sub = st.lock and _("tap to stop") or _("hold  ·  tap to lock"), subpx = 34, on = st.lock })
        local x = dw + 40
        E[#E + 1] = button("left", x, y, side, bh, _("Left"), 54, { sub = _("click"), subpx = 34 })
        E[#E + 1] = button("right_later", x + side + 20, y, side, bh, _("Right"), 54, { sub = _("later"), subpx = 34, grey = true, bw = 3, hit = false })
        local ex = x + 2 * side + 40
        E[#E + 1] = button("exit", ex, y, w - 20 - ex, bh, exit_label, 46, { sub = exit_sub, subpx = 34, on = st.exit_armed })
        if st.side == "right" then mirror(L, first) end
        return L
    end
    -- pen / absolute mouse (landscape)
    local a = monitorArea(w, h, st.shape)
    L.area = a
    L.zone = { x = 0, y = 0, w = w, h = a.y + a.h }
    local ah = L.zone.h
    E[#E + 1] = corners(a)
    local shape_text = st.shape == "16:10" and _("16:10, nothing stretched") or st.shape == "stretch" and _("Stretched to fill")
        or _("16:9, nothing stretched")
    if st.mode == "pen" then
        E[#E + 1] = { id = "hint", x = a.x + 40, y = math.floor(ah / 2 - 110), w = a.w - 80, h = 200, texts = {
            txt(_("Your screen"), cx, ah / 2 - 40, 64, { bold = true, grey = true, maxw = a.w - 100 }),
            txt(shape_text, cx, ah / 2 + 45, 40, { grey = true, maxw = a.w - 100 }) } }
    else
        E[#E + 1] = { id = "hint", x = a.x + 40, y = math.floor(ah / 2 - 120), w = a.w - 80, h = 220, texts = {
            txt(_("Absolute mouse"), cx, ah / 2 - 50, 72, { bold = true, grey = true, maxw = a.w - 100 }),
            txt(_("Touch a spot to click that spot"), cx, ah / 2 + 50, 46, { grey = true, maxw = a.w - 100 }) } }
    end
    E[#E + 1] = rule(0, ah - 3, w, 6)
    local by = ah + 18
    local bh = h - ah - 36
    local batt = st.battery and string.format(_("Battery %d%%"), st.battery) or ""
    if st.mode == "pen" then
        local first = #E + 1
        E[#E + 1] = button("draw", 20, by, 470, bh, st.lock and _("DRAWING") or _("DRAW"), st.lock and 72 or 84,
            { sub = st.lock and _("tap to stop") or _("hold  ·  tap to lock"), on = st.lock })
        E[#E + 1] = button("right", 515, by, 330, bh, _("Right"), 58, { sub = _("click") })
        local mx, mw = 870, 1343 - 870
        E[#E + 1] = { id = "status", x = mx, y = by, w = mw, h = bh, texts = {
            txt(_("Pen"), mx + mw / 2, by + bh * 0.35, 54, { bold = true, maxw = mw - 10, maxh = bh * 0.3 }),
            txt(st.lock and _("Drawing is on") or _("Slide to aim"), mx + mw / 2, by + bh * 0.62, 36, { maxw = mw - 10, maxh = bh * 0.22 }),
            txt(batt, mx + mw / 2, by + bh * 0.82, 34, { grey = true, maxw = mw - 10, maxh = bh * 0.2 }) } }
        E[#E + 1] = button("exit", w - 280, by, 260, bh, exit_label, 58, { sub = st.exit_armed and _("tap") or _("tap twice"), on = st.exit_armed })
        if st.side == "right" then mirror(L, first) end
    else
        E[#E + 1] = { id = "status", x = 40, y = by, w = w - 360, h = bh, texts = {
            txt(batt, 60, by + bh / 2, 44, { grey = true, a = "lm", maxw = w - 420 }) } }
        E[#E + 1] = button("exit", w - 280, by, 260, bh, exit_label, 58, { sub = st.exit_armed and _("tap") or _("tap twice"), on = st.exit_armed })
    end
    return L
end

-- the id of the element at (x, y): a hit-testable element, else "pad" in
-- the pad zone, else nil
local function hitTest(L, x, y)
    if not L then return nil end
    for i = #L.els, 1, -1 do
        local e = L.els[i]
        if e.hit and x >= e.x and x < e.x + e.w and y >= e.y and y < e.y + e.h then return e.id end
    end
    local z = L.zone
    if z and x >= z.x and x < z.x + z.w and y >= z.y and y < z.y + z.h then return "pad" end
    return nil
end

local function findEl(L, id)
    if not L then return nil end
    for _, e in ipairs(L.els) do if e.id == id then return e end end
end

local function inEl(L, id, x, y)
    local e = findEl(L, id)
    return e ~= nil and x ~= nil and x >= e.x and x < e.x + e.w and y >= e.y and y < e.y + e.h
end

-- ------------------------------------------------------------- painting --
local Paint = {}
do
    local Blitbuffer, Font, TextWidget, Screen
    local function load()
        if Blitbuffer then return end
        Blitbuffer = require("ffi/blitbuffer")
        Font = require("ui/font")
        TextWidget = require("ui/widget/textwidget")
        Screen = Device.screen
    end
    -- Font:getFace() scales its size by the screen DPI; undo that, so px
    -- are real pixels whatever KOReader's scaling
    local function faceFor(bold, px)
        local k = 1
        if Screen and Screen.scaleBySize then
            local s = tonumber(Screen:scaleBySize(1000))
            if s and s > 0 then k = s / 1000 end
        end
        return Font:getFace(bold and "tfont" or "cfont", math.max(6, math.floor(px / k + 0.5)))
    end
    local function color(name)
        return name == "black" and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    end
    -- a TextWidget that fits maxw x maxh: shrink (down to half size), then
    -- cut with an ellipsis (max_width)
    function Paint.fitText(t, inv)
        load()
        local fg = inv and Blitbuffer.COLOR_WHITE or (t.grey and (Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK) or Blitbuffer.COLOR_BLACK)
        local px = t.px
        local floor_px = math.floor(t.px * 0.5)
        local tw
        for _ = 1, 6 do
            tw = TextWidget:new{ text = t.t, face = faceFor(t.bold, px), fgcolor = fg }
            local sz = tw:getSize()
            if (sz.w <= t.maxw and sz.h <= t.maxh) or px <= floor_px then break end
            local f = math.min(t.maxw / math.max(1, sz.w), t.maxh / math.max(1, sz.h), 1)
            tw:free()
            px = math.max(floor_px, math.floor(px * f * 0.98))
        end
        if tw:getSize().w > t.maxw then
            tw:free()
            tw = TextWidget:new{ text = t.t, face = faceFor(t.bold, px), fgcolor = fg, max_width = t.maxw }
        end
        return tw, px
    end
    local function rect(bb, x, y, w, h, c)
        if w > 0 and h > 0 then bb:paintRect(math.floor(x), math.floor(y), math.floor(w), math.floor(h), c) end
    end
    -- a thick straight line as small squares (diagonals of icons)
    local function line(bb, x1, y1, x2, y2, t, c)
        local n = math.max(math.abs(x2 - x1), math.abs(y2 - y1), 1)
        for i = 0, n, 2 do
            rect(bb, x1 + (x2 - x1) * i / n - t / 2, y1 + (y2 - y1) * i / n - t / 2, t, t, c)
        end
    end
    local function icon(bb, ox, oy, e)
        local B, W = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
        local x, y = ox + e.x, oy + e.y
        if e.icon == "x" then
            line(bb, x + 36, y + 33, x + 80, y + 77, 8, B)
            line(bb, x + 80, y + 33, x + 36, y + 77, 8, B)
        elseif e.icon == "corners" then
            local s, t = 70, 8
            for _, c in ipairs({ { x, y, 1, 1 }, { x + e.w, y, -1, 1 }, { x, y + e.h, 1, -1 }, { x + e.w, y + e.h, -1, -1 } }) do
                local px, py, dx, dy = c[1], c[2], c[3], c[4]
                rect(bb, dx > 0 and px or px - s, dy > 0 and py or py - t, s, t, B)
                rect(bb, dx > 0 and px or px - t, dy > 0 and py or py - s, t, s, B)
            end
        elseif e.icon == "plug" then
            local cx = x + e.w / 2
            rect(bb, cx - 75, y, 50, 70, B)
            rect(bb, cx + 25, y, 50, 70, B)
            bb:paintBorder(math.floor(cx - 130), y + 70, 260, 190, 10, B, 30)
            rect(bb, cx - 13, y + 260, 26, 100, B)
        elseif e.icon == "tick" then
            bb:paintBorder(x, y, e.w, e.h, 18, B, math.floor(e.w / 2))
            local cx, cy = x + e.w / 2, y + e.h / 2
            line(bb, cx - 80, cy + 5, cx - 20, cy + 70, 26, B)
            line(bb, cx - 20, cy + 70, cx + 90, cy - 65, 26, B)
        elseif e.icon == "check" then
            local bx, by = ox + e.cbx, oy + e.cby
            if e.state == "done" then
                bb:paintRoundedRect(bx, by, 72, 72, B, 14)
                line(bb, bx + 17, by + 38, bx + 31, by + 53, 9, W)
                line(bb, bx + 31, by + 53, bx + 57, by + 20, 9, W)
            else
                bb:paintBorder(bx, by, 72, 72, 5, B, 14)
                if e.state == "cur" then bb:paintRoundedRect(bx + 23, by + 23, 26, 26, B, 13) end
            end
        end
    end
    function Paint.layout(bb, ox, oy, L)
        load()
        bb:paintRect(ox, oy, L.w, L.h, Blitbuffer.COLOR_WHITE)
        for _, e in ipairs(L.els) do
            local x, y = ox + e.x, oy + e.y
            if e.fill then
                if (e.r or 0) > 0 then bb:paintRoundedRect(x, y, e.w, e.h, color(e.fill), e.r)
                else rect(bb, x, y, e.w, e.h, color(e.fill)) end
            end
            if e.box then bb:paintBorder(x, y, e.w, e.h, e.box, Blitbuffer.COLOR_BLACK, e.r or 0) end
            if e.icon then icon(bb, ox, oy, e) end
            for _, t in ipairs(e.texts) do
                local tw = Paint.fitText(t, e.inv)
                local sz = tw:getSize()
                local tx = (t.a == "mm") and (t.x - sz.w / 2) or t.x
                local ty = (t.a == "la") and t.y or (t.y - sz.h / 2)
                tw:paintTo(bb, ox + math.floor(tx), oy + math.floor(ty))
                tw:free()
            end
        end
    end
end

-- A full-screen widget that paints a layout. Subclasses: the session
-- screen (raw touches), the menu/setup/after screens (KOReader gestures).
local function canvasMethods(cls)
    function cls:paintTo(bb, x, y)
        if self.dimen then self.dimen.x, self.dimen.y = x, y end
        if self.lay then Paint.layout(bb, x, y, self.lay) end
    end
    -- refresh only these elements' rectangles (e-ink: never the whole
    -- screen). With old_lay (the layout before a change), each rectangle
    -- also covers where the element was, so nothing old stays visible
    -- (review D4: the plug icon is taller than the tick).
    function cls:refreshEls(ids, old_lay)
        local Geom = require("ui/geometry")
        for _, id in ipairs(ids) do
            local e, o = findEl(self.lay, id), old_lay and findEl(old_lay, id)
            if e and o then
                local x0, y0 = math.min(e.x, o.x), math.min(e.y, o.y)
                local x1, y1 = math.max(e.x + e.w, o.x + o.w), math.max(e.y + e.h, o.y + o.h)
                e = { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
            else
                e = e or o
            end
            if e then UIManager:setDirty(self, "ui", Geom:new{ x = e.x, y = e.y, w = e.w, h = e.h }) end
        end
    end
    function cls:refreshAll(kind)
        UIManager:setDirty(self, kind or "ui")
    end
end

-- ------------------------------------------------------ the session -----
local TabletScreen
local sessionPoll, exitDisarm   -- forward declarations

local function batteryPct()
    return tonumber((readFile(psPath("bd71827_bat/capacity")) or ""):match("%d+"))
end

local function padState()
    return { mode = S.mode, lock = S.ink_lock, exit_armed = S.exit_armed, battery = S.battery,
             side = drawSide(), shape = monitorShape() }
end

-- (re)build the session layout for the current phase and rotation
local function buildLayout()
    if S.phase == "plug" then
        S.lay = Layout.plug(S.sw, S.sh)
    else
        S.lay = Layout.pad(S.sw, S.sh, padState())
    end
    if S.widget then S.widget.lay = S.lay end
end

local function buildScreenClass()
    if TabletScreen then return TabletScreen end
    local Geom = require("ui/geometry")
    TabletScreen = WidgetContainer:extend{
        name = "usbtablet_screen",
        covers_fullscreen = true,
    }
    canvasMethods(TabletScreen)
    function TabletScreen:init()
        self.dimen = Geom:new{ x = 0, y = 0, w = S.sw, h = S.sh }
        self.lay = S.lay
    end
    -- None of these return true: the event must reach everyone else too.
    function TabletScreen:onSuspend() stop("suspend") end
    function TabletScreen:onClose() stop("close") end
    function TabletScreen:onExit() stop("exit_koreader") end
    function TabletScreen:onRestart() stop("restart") end
    function TabletScreen:onReboot() stop("reboot") end
    function TabletScreen:onPowerOff() stop("poweroff") end
    -- Only the session's own screen may end it: a late close of an older
    -- screen must not stop a newer session. stop() clears S.widget before it
    -- closes the screen, so its own close lands here as a no-op.
    function TabletScreen:onCloseWidget()
        if S.widget == self then
            S.widget = nil
            stop("widget_closed")
        end
    end
    return TabletScreen
end

-- Raw panel position -> screen position in the current rotation: the same
-- translation as KOReader's GestureDetector (getTouchRotation).
local function rawToScreen(x, y)
    local r, W, H = S.touch_rot, S.sw, S.sh
    local sx, sy
    if r == S.rot_cw then sx, sy = W - y, x
    elseif r == S.rot_ccw then sx, sy = y, H - x
    elseif r == S.rot_ud then sx, sy = W - x, H - y
    else sx, sy = x, y end
    sx = math.max(0, math.min(W - 1, sx))
    sy = math.max(0, math.min(H - 1, sy))
    return sx, sy
end

-- raw position -> pixels inside the pad area (clamped: the pillarbox and
-- letterbox margins count as the nearest edge)
local function toArea(x, y)
    local sx, sy = rawToScreen(x, y)
    local a = S.area
    return math.max(0, math.min(a.w - 1, sx - a.x)), math.max(0, math.min(a.h - 1, sy - a.y))
end

local function inkLevel()
    return (S.ink_lock and true or false) ~= (S.draw_slot ~= nil)
end

-- the DRAW level changed with no pad move: tell kusbtab at once
local function sendInk()
    if S.active and S.down then
        local ink = inkLevel()
        if ink ~= S.ink_sent then
            local sec, usec = nowTime()
            penDown(S.last_x, S.last_y, ink, sec, usec)
        end
    end
end

local function goActive()
    if not S.active or S.phase == "active" then return end
    S.phase = "active"
    buildLayout()
    if S.widget then S.widget:refreshAll("full") end
    logger.info("usbtablet: plugged in, pad screen shown")
end

local function exitTap()
    if S.exit_armed then
        stop("exit")
        return
    end
    S.exit_armed = true
    buildLayout()
    if S.widget then S.widget:refreshEls({ "exit" }) end
    UIManager:unschedule(exitDisarm)
    UIManager:scheduleIn(CFG.exit_confirm_s, exitDisarm)
end

exitDisarm = function()
    if not S.active or not S.exit_armed then return end
    S.exit_armed = false
    buildLayout()
    if S.widget then S.widget:refreshEls({ "exit" }) end
end

local function doAction(a)
    if a == "lock" then
        S.ink_lock = not S.ink_lock
        buildLayout()
        if S.widget then S.widget:refreshEls({ "draw", "hint", "status" }) end
        sendInk()
    elseif a == "left" then
        sendCmd(CTL_CLICK)
    elseif a == "right" then
        if S.mode == "pen" then sendCmd(CTL_BARREL) end
    elseif a == "exit" then
        exitTap()
    elseif a == "cancel" then
        stop("cancel")
    elseif a == "continue" then
        goActive()
    end
end

-- ------------------------------------------------- raw event processing --
-- Every contact gets a role when it lands (fixed until it lifts): the
-- first finger on the pad is "pad" (forwarded as kusbtab's slot 0; a second
-- pad finger is ignored), "draw" holds DRAW, the buttons act on lift inside
-- them. Both panel contacts are hit-tested, in either landing order.
local function slot(n)
    local s = S.slots[n]
    if not s then
        s = { id = -1 }
        S.slots[n] = s
    end
    return s
end

local function assignRole(n, s, tms)
    local sx, sy = rawToScreen(s.x, s.y)
    local id = hitTest(S.lay, sx, sy)
    s.t0 = tms
    if id == "pad" then
        if S.phase == "active" and S.pad_slot == nil then
            S.pad_slot = n
            S.pad_new = true
            s.role = "pad"
            local d = S.draw_slot and S.slots[S.draw_slot]
            if d then d.pad_during = true end
        else
            s.role = "none"
        end
    elseif id == "draw" then
        if S.draw_slot == nil then
            S.draw_slot = n
            s.role = "draw"
            s.pad_during = S.pad_slot ~= nil
        else
            s.role = "none"
        end
    else
        s.role = id or "none"     -- left / right / exit / cancel / continue
    end
    noteActivity()
end

local function endContact(n, s, tms, acts)
    local role = s.role
    s.role = nil
    if role == "pad" then
        if S.pad_slot == n then S.pad_slot = nil end
    elseif role == "draw" then
        if S.draw_slot == n then S.draw_slot = nil end
        -- a quick touch with no pad finger meanwhile: lock / unlock
        if not s.pad_during and tms - (s.t0 or tms) < CFG.draw_tap_ms then acts[#acts + 1] = "lock" end
    elseif role and role ~= "none" and role ~= "pending" then
        local ex, ey = s.end_x or s.x, s.end_y or s.y
        if ex and ey then
            ex, ey = rawToScreen(ex, ey)
            if inEl(S.lay, role, ex, ey) then acts[#acts + 1] = role end
        end
    end
end

local function commitFrame(ev)
    local sec, usec = evTime(ev)
    local tms = sec * 1000 + math.floor(usec / 1000)
    local acts = {}
    local order = {}
    for n in pairs(S.touched) do order[#order + 1] = n end
    table.sort(order)
    for _, n in ipairs(order) do
        local s = S.touched[n]
        if s.ended then endContact(n, s, tms, acts) end
        if s.began then
            if s.x and s.y then assignRole(n, s, tms) else s.role = "pending" end
            if s.id < 0 then
                -- review D5: landed and lifted within this one frame. A pad
                -- touch is not forwarded (it never moved); a button touch
                -- ends at once (a real, very short tap); nothing stays held.
                if s.role == "pad" then
                    if S.pad_slot == n then S.pad_slot, S.pad_new = nil, false end
                    s.role = nil
                else
                    endContact(n, s, tms, acts)
                end
                s.role = nil
            end
        elseif s.id >= 0 and s.role == "pending" and s.x and s.y then
            assignRole(n, s, tms)      -- its position came late
        elseif s.id >= 0 and s.role == "pad" and S.pad_slot == nil and s.x and s.y then
            S.pad_slot = n             -- released by SYN_DROPPED: a new stroke
            S.pad_new = true
        end
        s.began, s.ended, s.end_x, s.end_y = false, false, nil, nil
    end
    S.touched = {}
    -- the pad finger, with the DRAW level (lock XOR DRAW held)
    local ink = inkLevel()
    if S.pad_new and S.down then penUp(sec, usec) end    -- id replaced: lift first
    if not S.active then return end
    local ps = S.pad_slot and S.slots[S.pad_slot]
    if ps and ps.x and ps.y then
        local ax, ay = toArea(ps.x, ps.y)
        if S.pad_new or not S.down then
            S.pad_new = false
            S.tid = (S.tid + 1) % 65536
            S.last_id = S.tid
            penDown(ax, ay, ink, sec, usec)
        elseif ax ~= S.last_x or ay ~= S.last_y or ink ~= S.ink_sent then
            penDown(ax, ay, ink, sec, usec)
        end
        -- position and DRAW unchanged (pressure/size only): nothing; keepalive repeats it
    elseif S.down then
        penUp(sec, usec)
    end
    for _, a in ipairs(acts) do
        if not S.active then return end
        doAction(a)
    end
end

-- SYN_DROPPED: the kernel lost events; release everything now (the pad
-- finger lifts, DRAW counts as released, the lock stays). A pad contact
-- that goes on is taken up again as a new stroke; other contacts are
-- ignored until they lift.
local function dropAll(ev)
    local sec, usec = evTime(ev)
    penUp(sec, usec)
    S.pad_slot, S.pad_new, S.draw_slot = nil, false, nil
    for _, s in pairs(S.slots) do
        if s.role ~= "pad" and s.role ~= nil then s.role = "none" end
    end
end

local function processEvent(ev)
    if ev.type == EV_SYN then
        if ev.code == SYN_REPORT then
            if S.dropping then
                -- end of a dropped stretch: state is unreliable, start over
                S.dropping = false
                for _, s in pairs(S.touched) do
                    s.began, s.ended, s.end_x, s.end_y = false, false, nil, nil
                end
                S.touched = {}
                return
            end
            commitFrame(ev)
        elseif ev.code == SYN_DROPPED then
            S.dropping = true
            dropAll(ev)
        end
        return
    end
    if ev.type ~= EV_ABS or S.dropping then return end
    local code, value = ev.code, ev.value
    if code == ABS_MT_SLOT then
        S.cur_slot = value
        return
    end
    local s = slot(S.cur_slot)
    if code == ABS_MT_TRACKING_ID then
        if s.id >= 0 and value ~= s.id then
            s.ended = true
            s.end_x, s.end_y = s.x, s.y
        end
        if value >= 0 and value ~= s.id then
            s.began = true
        end
        s.id = value
        S.touched[S.cur_slot] = s
    elseif code == ABS_MT_POSITION_X then
        s.x = value
        S.touched[S.cur_slot] = s
    elseif code == ABS_MT_POSITION_Y then
        s.y = value
        S.touched[S.cur_slot] = s
    end
    -- everything else (pressure, touch major, tool type, ABS_X/Y...) is ignored
end

-- ------------------------------------------------------- handler wrap ----
-- Install where KOReader's touch handler currently lives: on the Input itself,
-- or held aside in _abs_ev_handler while input is inhibited (Input:inhibitInput).
local function install(input)
    local h = { input = input, dead = false }
    local held = rawget(input, "_abs_ev_handler")
    if held ~= nil then
        h.field = "_abs_ev_handler"
        h.orig = held
    else
        h.field = "handleTouchEv"
        h.orig = input.handleTouchEv
        h.own_raw = rawget(input, "handleTouchEv")   -- nil = the class method
    end
    h.wrapper = function(this, ev)
        if h.dead or not S.active or S.handle ~= h then
            -- left in a chain after stop: pass through
            return h.orig(this, ev)
        end
        local ok, err = pcall(processEvent, ev)
        if not ok then
            logger.err("usbtablet: error in touch handler:", err)
            stop("lua_error", tostring(err))
        end
        return nil   -- never hand the event to KOReader while active
    end
    input[h.field] = h.wrapper
    S.handle = h
end

local function uninstall()
    local h = S.handle
    if not h then return end
    S.handle = nil
    h.dead = true
    local input = h.input
    if rawget(input, "handleTouchEv") == h.wrapper then
        if h.field == "handleTouchEv" then
            input.handleTouchEv = h.own_raw
        else
            input.handleTouchEv = h.orig
        end
    end
    if rawget(input, "_abs_ev_handler") == h.wrapper then
        input._abs_ev_handler = h.orig    -- never nil, or inhibitInput(false) would not restore
    end
    -- someone wrapped on top of us: leave them; our dead wrapper passes through
end

-- ------------------------------------------------------- rotation -------
-- The session sets the rotation it needs and puts KOReader's back on every
-- way out. During suspend the screensaver owns the rotation: if it saved
-- one to restore on wake (Device.orig_rotation_mode), ours replaces it;
-- in any case it is also applied on Resume / OutOfScreenSaver.
local function targetRotation(mode, prev)
    local screen = Device.screen
    local land = mode ~= "mousedraw" or orientation() == "landscape"
    if land then
        if prev % 2 == 1 then return prev end
        return screen.DEVICE_ROTATED_CLOCKWISE or 1
    end
    if prev % 2 == 0 then return prev end
    return screen.DEVICE_ROTATED_UPRIGHT or 0
end

local function setRotation(mode)
    local screen = Device.screen
    if screen:getRotationMode() ~= mode then
        screen:setRotationMode(mode)
        UIManager:setDirty("all", "full")
    end
end

local function applyPendingRotation(force)
    local prev = S.pending_rotation
    if prev == nil or S.active or (Device.screen_saver_mode and not force) then return end
    S.pending_rotation = nil
    pcall(setRotation, prev)
end

-- Review D2: Resume and OutOfScreenSaver are broadcast while
-- Device.screen_saver_mode is still true (ScreenSaverWidget closes first,
-- the flag is cleared after). So: OutOfScreenSaver applies on the next
-- tick whatever the flag says (the screensaver is going away); Resume
-- retries for up to 10 s until the flag is cleared (never rotates under
-- a screensaver that is still showing).
local function pendingAfterScreensaver()
    if S.pending_rotation == nil then return end
    UIManager:nextTick(function() applyPendingRotation(true) end)
end

local function pendingAfterResume(tries)
    if S.pending_rotation == nil or S.active then return end
    tries = tries or 20
    if Device.screen_saver_mode then
        -- still showing (e.g. "tap to exit"): OutOfScreenSaver will apply it
        if tries > 0 then UIManager:scheduleIn(0.5, function() pendingAfterResume(tries - 1) end) end
        return
    end
    applyPendingRotation()
end

local function restoreRotation()
    local prev = S.prev_rotation
    S.prev_rotation = nil
    if prev == nil then return end
    if Device.screen_saver_mode then
        if Device.orig_rotation_mode ~= nil then Device.orig_rotation_mode = prev end
        S.pending_rotation = prev
        return
    end
    setRotation(prev)
end

-- ---------------------------------------------------- after a session ---
-- "Unplug" (cable in) -> "Switching back…" (restore still busy) -> "All
-- done". Read-only polling; closes on Close, suspend and close.
local AfterScreen
local afterPoll

local function afterState()
    if not cableOut() then return "unplug" end
    if lfs.attributes(CFG.restore_lock, "mode") ~= nil or lfs.attributes(CFG.gadget_dir, "mode") ~= nil
        or lfs.attributes(cancelDir(), "mode") ~= nil or not stockBound() then
        return "wait"
    end
    return "done"
end

local function buildAfterClass()
    if AfterScreen then return AfterScreen end
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local InputContainer = require("ui/widget/container/inputcontainer")
    AfterScreen = InputContainer:extend{ name = "usbtablet_after", covers_fullscreen = true }
    canvasMethods(AfterScreen)
    function AfterScreen:init()
        local w, h = Device.screen:getWidth(), Device.screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        self.ges_events = { TapScreen = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        self.state = afterState()
        self.lay = Layout.after(w, h, self.state)
    end
    function AfterScreen:update()
        local st = afterState()
        if st ~= self.state then
            self.state = st
            local old = self.lay
            self.lay = Layout.after(self.dimen.w, self.dimen.h, st)
            self:refreshEls({ "icon", "msg" }, old)
        end
        return st
    end
    function AfterScreen:onTapScreen(_, ges)
        local p = ges and ges.pos
        if p and hitTest(self.lay, p.x, p.y) == "close" then UIManager:close(self) end
        return true
    end
    function AfterScreen:onSuspend() UIManager:close(self) end
    function AfterScreen:onCloseWidget()
        UIManager:unschedule(afterPoll)
        if S.after == self then S.after = nil end
    end
    return AfterScreen
end

afterPoll = function()
    local scr = S.after
    if not scr then return end
    local ok, st = pcall(scr.update, scr)
    if ok and st ~= "done" and S.after == scr then UIManager:scheduleIn(CFG.after_poll_s, afterPoll) end
end

local function showAfter()
    if S.active or S.setup then return end
    if S.after then UIManager:close(S.after) end
    local ok, err = pcall(function()
        S.after = buildAfterClass():new{}
        UIManager:show(S.after, "full")
        UIManager:scheduleIn(CFG.after_poll_s, afterPoll)
    end)
    if not ok then logger.err("usbtablet: after screen failed:", err) end
end

-- ------------------------------------------------------- start / stop ---
local QUIET = { suspend = true, close = true, exit_koreader = true, restart = true,
                reboot = true, poweroff = true, widget_closed = true, exit = true,
                plugin_stopped = true, cancel = true, unplugged = true }
local AFTER = { exit = true, cancel = true, unplugged = true }

stop = function(reason, detail)
    if not S.active then return end     -- idempotent
    S.active = false
    reason = reason or "stop"
    -- the helper went away after the PC had connected: that is an unplug
    if reason == "helper_gone" and S.ever_configured then reason = "unplugged" end
    logger.info("usbtablet: stopping:", reason, detail or "",
                "frames sent", S.frames_sent or 0, "dropped", S.frames_dropped or 0)
    -- synchronous part first: handler back, timers off, charging on, fd closed
    pcall(uninstall)
    pcall(cancelKeepalive)
    UIManager:unschedule(sessionPoll)
    UIManager:unschedule(exitDisarm)
    local cok, cerr = pcall(chargeEnd)
    if not cok then
        logger.err("usbtablet: session end (old charge markers) failed:", cerr)
        UIManager:unschedule(sessionTick)
        pcall(function()
            if markersPresent() and lfs.attributes(switchPath(), "mode") == "file" then
                writeFile(switchPath(), "1")
            end
        end)
    end
    if S.down and S.fd and reason ~= "helper_gone" and reason ~= "write_error" then
        -- lift the finger now (button up, pen tip up and out of range: the
        -- lift frame carries no DRAW) instead of waiting for kusbtab's
        -- writer-gone/watchdog. An error here calls stop() again, which
        -- returns at once: S.active is false.
        -- The mode record first: kusbtab aborts the gesture (buttons up, pen
        -- out) so the lift of a short touch is not taken as a tap = click.
        pcall(function()
            local sec, usec = nowTime()
            S.down = false
            if S.mode and S.area then sendMode(S.fd, S.mode, S.area.w - 1, S.area.h - 1) end
            sendFrame(-1, S.last_x or 0, S.last_y or 0, false, sec, usec)
        end)
    end
    S.down, S.ink_sent, S.ink_lock, S.pad_slot, S.draw_slot = false, false, false, nil, nil
    pcall(closeFd)
    if S.input and S.input.resetState then
        pcall(S.input.resetState, S.input)   -- clean gesture state for KOReader
    end
    S.input = nil
    pcall(runRestore)
    local widget = S.widget
    S.widget = nil
    -- Review D3: the pad screen is closed BEFORE the rotation is put back,
    -- so the full repaint after the rotation never draws the old
    -- (landscape) screen into the new orientation
    if widget then
        local cok2, cerr2 = pcall(function() UIManager:close(widget, "full") end)
        if not cok2 then logger.err("usbtablet: closing the screen failed:", cerr2) end
    end
    local rok, rerr = pcall(restoreRotation)
    if not rok then logger.err("usbtablet: rotation restore failed:", rerr) end
    if AFTER[reason] then
        UIManager:nextTick(showAfter)
    elseif not QUIET[reason] then
        local text
        if reason == "helper_gone" and S.from_setup and not S.ever_configured then
            -- one-tap session, the PC never configured the gadget: almost
            -- always the 10-minute safety timer (no cable plugged in)
            text = _("USB tablet: the PC never connected (no cable within 10 minutes), so the safety timer set USB back to normal. Start again when you are ready to plug in.")
        elseif reason == "helper_gone" then
            text = _("USB tablet: the helper (kusbtab) is gone. Tablet mode stopped.")
        else
            text = _("USB tablet: stopped because of an error:") .. "\n" .. tostring(detail or reason)
        end
        message(text)
    end
end

sessionPoll = function()
    if not S.active then return end
    local ok, err = pcall(function()
        local st = udcState()
        if st == "configured" then S.ever_configured = true end
        -- kusbtab and restore.sh both remove the FIFO: the helper is gone
        if (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode") ~= "named pipe" then
            stop("helper_gone")
        elseif S.phase == "plug" and st == "configured" then
            goActive()
        elseif S.phase == "active" and S.ever_configured and st == "not attached" then
            stop("unplugged")
        end
        -- the battery line of the pen / absolute mouse bar, once a minute
        S.poll_n = (S.poll_n or 0) + 1
        if S.active and S.phase == "active" and S.poll_n % 60 == 0 then
            local p = batteryPct()
            if p and p ~= S.battery then
                S.battery = p
                buildLayout()
                if S.widget then S.widget:refreshEls({ "status" }) end
            end
        end
    end)
    if not ok then
        logger.err("usbtablet: session poll failed:", err)
        stop("lua_error", "session poll: " .. tostring(err))
        return
    end
    if S.active then UIManager:scheduleIn(CFG.session_poll_s, sessionPoll) end
end

-- A FIFO with a reader is open (fd): start the session on it. true = started.
local function openSession(mode, fd)
    local screen = Device.screen
    local prev = screen:getRotationMode()
    local want = targetRotation(mode, prev)
    local w, h = screen:getWidth(), screen:getHeight()
    if want % 2 ~= prev % 2 then w, h = h, w end
    -- the pad area of this mode, in the rotation it will have
    local area = Layout.pad(w, h, { mode = mode, side = drawSide(), shape = monitorShape() }).area
    local sent, serr = sendMode(fd, mode, area.w - 1, area.h - 1)
    if not sent then
        C.close(fd)
        if serr == EPIPE or serr == ENXIO then
            message(_("USB tablet: helper not running (nobody reads /tmp/kusbtab.fifo)."))
        else
            message(_("USB tablet: could not tell the helper the mode:") .. " " .. ffi.string(C.strerror(serr)))
        end
        return false
    end
    local input = Device.input
    -- fresh session
    S.mode = mode
    S.fd = fd
    S.input = input
    S.slots = {}
    -- The kernel does not resend an axis that did not change, so the first
    -- contact may arrive without X/Y. Seed slot 0 with the last position
    -- KOReader saw (raw panel values: handleTouchEv stores ev.value as is,
    -- no touch adjust hook on this device, rotation is applied later in the
    -- gesture detector). Must happen before resetState(), which wipes it.
    local evs0 = type(input.ev_slots) == "table" and input.ev_slots[0]
    if type(evs0) == "table" then
        local x0, y0 = tonumber(evs0.x), tonumber(evs0.y)
        if x0 and y0 then
            S.slots[0] = { id = -1, x = x0, y = y0 }
        end
    end
    S.touched = {}
    S.cur_slot = tonumber(input.cur_slot) or 0
    S.tid = 0
    S.last_id, S.last_x, S.last_y = nil, nil, nil
    S.down, S.ink_sent, S.ink_lock, S.exit_armed = false, false, false, false
    S.pad_slot, S.draw_slot, S.pad_new = nil, nil, false
    S.dropping = false
    S.ka_scheduled = false
    S.frames_sent, S.frames_dropped, S.cmds_sent = 0, 0, 0
    S.last_activity = nil
    S.last_feed, S.feeds = nil, 0
    S.ever_configured = false
    S.area = area
    S.battery = batteryPct()
    -- a one-tap session waits for the cable; a helper that already ran: the pad at once
    S.phase = (S.from_setup and udcState() ~= "configured") and "plug" or "active"
    S.pending_rotation = nil
    S.prev_rotation = prev
    S.active = true
    local ok, err = pcall(function()
        install(input)
        if input.resetState then input:resetState() end
        if want ~= prev then screen:setRotationMode(want) end
        S.sw, S.sh = screen:getWidth(), screen:getHeight()
        S.touch_rot = (screen.getTouchRotation and screen:getTouchRotation()) or screen:getRotationMode()
        S.rot_cw = screen.DEVICE_ROTATED_CLOCKWISE or 1
        S.rot_ud = screen.DEVICE_ROTATED_UPSIDE_DOWN or 2
        S.rot_ccw = screen.DEVICE_ROTATED_COUNTER_CLOCKWISE or 3
        buildLayout()
        local Screen = buildScreenClass()
        S.widget = Screen:new{}
        UIManager:show(S.widget, "full")
        -- session check (dead-man feeding, helper gone): once now, then every minute
        UIManager:unschedule(sessionTick)
        UIManager:nextTick(sessionTick)
        UIManager:unschedule(sessionPoll)
        UIManager:scheduleIn(CFG.session_poll_s, sessionPoll)
    end)
    if not ok then
        logger.err("usbtablet: start failed:", err)
        stop("start_failed", tostring(err))
        return false
    end
    -- the charge limit is Smart charge limit's (if installed): one check now
    smartchargeCheck()
    logger.info("usbtablet: session on (", mode, "), fd", fd, "rotation", prev, "->", want,
                "area", area.w, "x", area.h, "phase", S.phase)
    return true
end

-- ------------------------------------------------- one-tap start (r10) ---
local function setupSteps(dirty)
    local setup = "sh " .. shq(CFG.tmp .. "/setup.sh") .. " "
    local lock = shq(CFG.restore_lock)
    local steps = {}
    -- row = the line of the checklist this stage belongs to
    local function add(row, label, cmd, timeout)
        steps[#steps + 1] = { row = row, label = label, cmd = cmd, timeout = timeout or CFG.stage_timeout_s }
    end
    add(1, _("copying the helper to /tmp"), copyCmd())
    if dirty then
        -- an earlier session is left over. First wait for the waiter of a
        -- cancelled run (it ends with its own restore): only while its pid
        -- is a live "usbtablet-cancel" process (no pid after 10 s, a dead
        -- pid, or 240 s = stale: removed). Then restore.sh, and wait for any
        -- restore (also one started by an earlier EXIT) to finish.
        local cd = shq(cancelDir())
        add(1, _("clearing the last session"), "n=0; while [ -d " .. cd .. " ] && [ $n -lt 240 ]; do p=$(cat " .. cd
            .. "/pid 2>/dev/null); if [ -n \"$p\" ]; then tr '\\000' ' ' < /proc/\"$p\"/cmdline 2>/dev/null | grep -q usbtablet-cancel || break; "
            .. "elif [ $n -ge 10 ]; then break; fi; sleep 1; n=$((n + 1)); done; rm -rf " .. cd .. "; "
            .. "sh " .. shq(CFG.restore) .. " koplugin-setup; n=0; while [ -d " .. lock
            .. " ] && [ $n -lt 150 ]; do sleep 1; n=$((n + 1)); done; [ ! -d " .. lock .. " ]", CFG.restore_timeout_s)
    end
    add(1, _("checking (preflight)"), setup .. "preflight")
    add(2, _("starting the 10-minute safety timer"), setup .. "deadman")
    add(3, _("mounting configfs"), setup .. "configfs")
    add(3, _("loading the USB function driver"), setup .. "ffsmod")
    add(3, _("unloading the stock USB drive"), setup .. "stockout")
    add(4, _("creating the tablet gadget"), setup .. "gadget")
    add(5, _("starting the helper"), setup .. "helper fifo")
    add(6, _("connecting the gadget to USB"), setup .. "bind")
    add(6, _("restarting the safety timer"), setup .. "deadman")
    return steps
end

local function buildSetupScreenClass()
    if SetupScreen then return SetupScreen end
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local InputContainer = require("ui/widget/container/inputcontainer")
    SetupScreen = InputContainer:extend{ name = "usbtablet_setup", covers_fullscreen = true, row = 1 }
    canvasMethods(SetupScreen)
    function SetupScreen:init()
        local w, h = Device.screen:getWidth(), Device.screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        self.ges_events = { TapScreen = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        self.lay = Layout.setup(w, h, self.mode, self.row)
    end
    -- the checklist moved on: refresh only the rows that changed
    function SetupScreen:setRow(row)
        if row == self.row then return end
        local old = self.row
        self.row = row
        self.lay = Layout.setup(self.dimen.w, self.dimen.h, self.mode, row)
        local ids = {}
        for i = math.min(old, row), math.max(old, row) do ids[#ids + 1] = "row:" .. i end
        self:refreshEls(ids)
    end
    function SetupScreen:onTapScreen(_, ges)
        local p = ges and ges.pos
        if p and hitTest(self.lay, p.x, p.y) == "cancel" then cancelSetup("cancel") end
        return true
    end
    function SetupScreen:onTapCancel() cancelSetup("cancel"); return true end
    -- none of these return true: the event must reach everyone else too
    function SetupScreen:onSuspend() cancelSetup("suspend") end
    function SetupScreen:onClose() cancelSetup("close") end
    function SetupScreen:onCloseWidget()
        if S.setup and S.setup.screen == self then
            S.setup.screen = nil
            cancelSetup("widget_closed")
        end
    end
    return SetupScreen
end

local function closeSetupScreen(st)
    local scr = st.screen
    st.screen = nil
    if scr then UIManager:close(scr, "full") end
end

-- first ERROR line of the stage's output, in plain words
local function stageError(st)
    local out = readFile(st.base .. ".out") or ""
    local line = out:match("ERROR:%s*([^\n]+)")
    if not line then
        for l in out:gmatch("[^\n]+") do line = l end
    end
    return line
end

local function setupEnd(st)
    st.done = true
    if S.setup == st then S.setup = nil end
    UIManager:unschedule(setupPoll)
    closeSetupScreen(st)
end

local function setupFail(st, why, timed_out)
    local step = st.steps[st.i] or {}
    setupEnd(st)
    if timed_out then
        launchCancelWaiter(st.base, 0)   -- kill the stage first, then restore.sh
    else
        pcall(runRestore)          -- the stage has ended
        for _, e in ipairs({ ".rc", ".out", ".pid" }) do os.remove(st.base .. e) end
    end
    logger.warn("usbtablet: setup failed at", step.label, ":", why)
    if why and why:lower():find("unplug", 1, true) then
        message(_("USB tablet: a USB cable seems to be plugged in. Unplug the cable, then tap again."))
        return
    end
    message(string.format(_("USB tablet: setup failed at step %d of %d (%s):"), st.i, #st.steps, step.label or "?")
        .. "\n" .. tostring(why or "?") .. "\n\n" .. _("USB is being set back to normal."))
end

local function runStep(st)
    st.polls = 0   -- the timeout counts polls (no wall clock: it may jump)
    if st.screen then st.screen:setRow(st.steps[st.i].row) end
    launchStage(st.base, st.steps[st.i].cmd)
    UIManager:scheduleIn(CFG.setup_poll_s, setupPoll)
end

local function setupDone(st)
    setupEnd(st)
    for _, e in ipairs({ ".rc", ".out", ".pid" }) do os.remove(st.base .. e) end
    local fd, err = openFifo()
    if not fd then
        pcall(runRestore)
        message(_("USB tablet: setup finished, but the helper's FIFO cannot be opened:") .. " "
            .. ffi.string(C.strerror(err or 0)) .. "\n\n" .. _("USB is being set back to normal."))
        return
    end
    S.from_setup = true
    if not openSession(st.mode, fd) then
        S.from_setup = false
        pcall(runRestore)
    end
end

setupPoll = function()
    local st = S.setup
    if not st or st.done then return end
    local ok, err = pcall(function()
        local rc = readTrim(st.base .. ".rc")
        if rc == nil or rc == "" then
            local step = st.steps[st.i]
            st.polls = st.polls + 1
            if st.polls * CFG.setup_poll_s > step.timeout then
                setupFail(st, string.format(_("it did not finish within %d s"), step.timeout), true)
            else
                UIManager:scheduleIn(CFG.setup_poll_s, setupPoll)
            end
            return
        end
        if tonumber(rc) ~= 0 then
            setupFail(st, stageError(st) or ("exit code " .. rc), false)
            return
        end
        st.i = st.i + 1
        if st.i > #st.steps then
            setupDone(st)
        else
            runStep(st)
        end
    end)
    if not ok then
        logger.err("usbtablet: setup poll failed:", err)
        if S.setup == st and not st.done then setupFail(st, "Lua error: " .. tostring(err), true) end
    end
end

cancelSetup = function(reason)
    local st = S.setup
    if not st or st.done then return end
    setupEnd(st)
    launchCancelWaiter(st.base, CFG.cancel_wait_s)
    logger.info("usbtablet: setup cancelled:", reason)
    if reason == "cancel" then
        message(_("USB tablet: setup cancelled. USB is being set back to normal."))
    end
end

local function beginSetup(mode)
    local present, missing = helperFilesPresent()
    if not present then
        message(string.format(_("USB tablet: the helper files are missing from the plugin folder (%s/%s). Install the whole usbtablet.koplugin folder, including helper/."),
            CFG.helper_dir, tostring(missing)))
        return
    end
    if not cableOut() then
        message(_("USB tablet: a USB cable seems to be plugged in (or the Kindle is charging). Unplug the cable, then tap again."))
        return
    end
    local dirty, why = setupDirty()
    local st = { mode = mode, steps = setupSteps(dirty), i = 1, base = newStageBase() }
    logger.info("usbtablet: one-tap setup for", mode, dirty and ("(restore first: " .. why .. ")") or "")
    S.setup = st
    local ok, err = pcall(function()
        local Screen = buildSetupScreenClass()
        st.screen = Screen:new{ mode = mode, row = 1 }
        UIManager:show(st.screen, "full")
        runStep(st)
    end)
    if not ok then
        logger.err("usbtablet: setup start failed:", err)
        if not st.done then setupFail(st, "Lua error: " .. tostring(err), true) end
    end
end

local function normMode(mode)
    mode = MODE_ALIAS[mode] or mode
    if not MODE_VALUE[mode] then mode = "mousedraw" end   -- unknown/missing: Mouse & draw
    return mode
end

local function start(mode)
    if S.active or S.setup then return end   -- no double start
    mode = normMode(mode)
    if S.after then UIManager:close(S.after) end
    local lmode = (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode")
    if lmode ~= nil and lmode ~= "named pipe" then
        message(_("USB tablet: /tmp/kusbtab.fifo is not a FIFO. Not using it."))
        return
    end
    if not sigpipeIgnored() then
        message(_("USB tablet: SIGPIPE is not ignored in KOReader, so a stopped helper could crash it. Not starting."))
        return
    end
    if lmode == "named pipe" then
        local fd, err = openFifo()
        if fd then
            -- the helper already runs (set up earlier): just start the session
            S.from_setup = false
            openSession(mode, fd)
            return
        end
        if err ~= ENXIO and err ~= ENOENT then
            message(_("USB tablet: cannot open the FIFO:") .. " " .. ffi.string(C.strerror(err)))
            return
        end
    end
    -- no running helper: one-tap setup
    beginSetup(mode)
end

-- ------------------------------------------- start / settings / more ----
local MenuScreen

local function menuInfo()
    local pct = batteryPct()
    local out = cableOut()
    return { battery = pct, cable = out and _("cable unplugged") or _("cable plugged in") }
end

-- The Smart charge limit plugin's state for the Settings screen (two lines).
local function chargeInfo()
    local sc = smartcharge()
    if not sc then
        return { _("Install the Smart charge limit plugin."), _("The charge limit is now a separate plugin.") }
    end
    local st
    if type(sc.status) == "function" then
        local ok, r = pcall(sc.status)
        if ok then st = r end
    end
    local where = _("Change it in Settings › Device › Smart charge limit.")
    if type(st) ~= "table" then return { _("Unknown (Smart charge limit)"), where } end
    if not st.enabled then return { _("Off (Smart charge limit)"), where } end
    if st.active == false then return { _("On, but not working right now"), _("See Settings › Device › Smart charge limit.") } end
    local stop_, resume = tonumber(st.stop), tonumber(st.resume)
    if not (stop_ and resume) then return { _("On (Smart charge limit)"), where } end
    return { string.format(_("On: pause at %d %%, resume at %d %%"), stop_, resume), where }
end

local function buildMenuClass()
    if MenuScreen then return MenuScreen end
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local InputContainer = require("ui/widget/container/inputcontainer")
    MenuScreen = InputContainer:extend{ name = "usbtablet_menu", covers_fullscreen = true, page = "start" }
    canvasMethods(MenuScreen)
    function MenuScreen:init()
        local w, h = Device.screen:getWidth(), Device.screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        self.ges_events = { TapScreen = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        self:relayout()
    end
    function MenuScreen:relayout()
        local info
        if self.page == "start" then info = menuInfo()
        elseif self.page == "settings" then info = { charge = chargeInfo() } end
        self.lay = Layout.menu(self.dimen.w, self.dimen.h, self.page, info)
    end
    function MenuScreen:goPage(page)
        self.page = page
        self:relayout()
        self:refreshAll("ui")
    end
    function MenuScreen:tap(id)
        if not id then return end
        local mode = id:match("^tile:(.+)$")
        if mode then
            UIManager:close(self)
            UIManager:nextTick(function() start(mode) end)
        elseif id == "settings" or id == "more" then
            self:goPage(id)
        elseif id == "close" then
            if self.page == "start" then UIManager:close(self) else self:goPage("start") end
        else
            local i, j = id:match("^opt:(%d+):(%d+)$")
            i, j = tonumber(i), tonumber(j)
            local row = i and settingRows()[i]
            if row and row[4][j] ~= nil then
                saveSetting(row[1], row[4][j])
                self:relayout()
                local ids = {}
                for k = 1, #row[3] do ids[#ids + 1] = "opt:" .. i .. ":" .. k end
                self:refreshEls(ids)
            end
        end
    end
    function MenuScreen:onTapScreen(_, ges)
        local p = ges and ges.pos
        if p then self:tap(hitTest(self.lay, p.x, p.y)) end
        return true
    end
    function MenuScreen:onClose() UIManager:close(self); return true end
    function MenuScreen:onCloseWidget() if S.menu == self then S.menu = nil end end
    return MenuScreen
end

local function showMenu()
    if S.active or S.setup then return end
    if S.menu then UIManager:close(S.menu) end
    if S.after then UIManager:close(S.after) end
    S.menu = buildMenuClass():new{}
    UIManager:show(S.menu, "full")
end

-- ------------------------------------------------------- the plugin -----
local UsbTablet = WidgetContainer:extend{
    name = "usbtablet",
    is_doc_only = false,
}

-- After a crash (KOReader died with charging paused by us, no stop()):
-- switch it back on, but only if our own marker says we paused it.
local function chargeRecover()
    if not S.active and markersPresent() then
        chargeOn("left paused by an earlier session (crash recovery)")
    end
end

function UsbTablet:init()
    pcall(chargeRecover)
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function UsbTablet:addToMainMenu(menu_items)
    -- sorting_hint "tools": the root of the Tools tab (appended after
    -- "More tools"), in both the reader and the file manager menu
    -- (MenuSorter attaches an item not in the menu order to the menu whose
    -- id is its sorting_hint; "tools" is a tab id in both orders).
    menu_items.usb_tablet = {
        text = _("USB tablet"),
        sorting_hint = "tools",
        -- no checked_func: TouchMenu then closes itself after the callback
        -- (touchmenu.lua onMenuSelect), and the start screen opens after that
        callback = function()
            UIManager:nextTick(showMenu)
        end,
    }
end

-- None of these return true (that would stop the event for other modules).
function UsbTablet:onSuspend() cancelSetup("suspend"); stop("suspend") end
function UsbTablet:onExit() cancelSetup("exit_koreader"); stop("exit_koreader") end
function UsbTablet:onRestart() cancelSetup("restart"); stop("restart") end
function UsbTablet:onReboot() cancelSetup("reboot"); stop("reboot") end
function UsbTablet:onPowerOff() cancelSetup("poweroff"); stop("poweroff") end
function UsbTablet:onCloseWidget() cancelSetup("close"); stop("close") end
function UsbTablet:stopPlugin() cancelSetup("plugin_stopped"); stop("plugin_stopped") end
function UsbTablet:onResume() pcall(pendingAfterResume) end
function UsbTablet:onOutOfScreenSaver() pcall(pendingAfterScreensaver) end

-- for the PC test harness only
UsbTablet._test = { S = S, CFG = CFG, start = start, stop = function(...) return stop(...) end,
                    screen_class = function() return buildScreenClass() end,
                    keepaliveTick = keepaliveTick, sessionTick = sessionTick,
                    helperAlive = helperAlive, chargeInfo = chargeInfo,
                    cancelSetup = function(...) return cancelSetup(...) end,
                    setupSteps = setupSteps, copyCmd = copyCmd,
                    Layout = Layout, hitTest = hitTest, monitorArea = monitorArea,
                    rawToScreen = rawToScreen, toArea = toArea, fitText = Paint.fitText,
                    paint = Paint.layout, showMenu = showMenu, showAfter = showAfter,
                    sessionPoll = function() return sessionPoll() end, afterPoll = function() return afterPoll() end,
                    afterState = afterState, applyPendingRotation = applyPendingRotation,
                    exitDisarm = function() return exitDisarm() end, normMode = normMode,
                    targetRotation = targetRotation, settingRows = settingRows,
                    openFifo = openFifo, openSession = openSession }

return UsbTablet
