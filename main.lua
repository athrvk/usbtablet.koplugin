--[[--
USB tablet mode: forwards finger touches to the kusbtab helper.

While tablet mode is on, KOReader's touch handler (Input.handleTouchEv) is
wrapped and the original is NEVER called: every touch goes to the FIFO
/tmp/kusbtab.fifo instead, as synthesised 80-byte frames (see
helper/kusbtab.c, the FIFO wire format):

    EV_ABS ABS_MT_SLOT 0
    EV_ABS ABS_MT_TRACKING_ID id   (0..65535, -1 on lift)
    EV_ABS ABS_MT_POSITION_X x     (raw panel value)
    EV_ABS ABS_MT_POSITION_Y y
    EV_SYN SYN_REPORT 0

one write() per frame, each record 16 bytes (u32 sec, u32 usec, u16 type,
u16 code, s32 value, little endian = the armhf struct input_event).
Only slot 0 is forwarded. A finger held still is repeated every 50 ms.

Before any touch frame, right after opening the FIFO, one 32-byte mode
control frame is written: EV_MSC MSC_RAW 0x4B54000m, EV_SYN SYN_REPORT
(m = 1 Tablet = absolute pointer, 2 Mousepad = relative like a touchpad,
3 Pen = Windows pen digitizer, finger = pen tip; round 10).
The menu entry (Tools tab) has "Start: Mousepad", "Start: Tablet" and
"Start: Pen".
Taps and gestures are interpreted by kusbtab (--tap-click), not here.

A contact that starts inside the EXIT strip (top of the screen) is never
forwarded; lifting it inside the strip ends tablet mode. Tablet mode also
ends on suspend, close, exit, restart, reboot and power off, on any
FIFO error that means the helper is gone, and on any Lua error in here.
Ending it puts KOReader's handler back, closes the FIFO and starts
`sh /tmp/restore.sh` (only if that file exists).

Key events (power button, sleep cover) are never touched.

One-tap start (round 10): if no helper reads the FIFO, "Start: ..." sets the
USB side up itself, but only with the cable out: it copies
<plugin>/helper/{kusbtab,setup.sh,restore.sh} to /tmp (checked against
helper/helper.sha256), then runs the setup.sh stages one at a time in the
background (preflight, deadman, configfs, ffsmod, stockout, gadget,
helper fifo, bind, deadman), and finally shows "plug in the cable now".
Any failure, a cancel tap, suspend, close or exit runs restore.sh (after the
running stage has ended). Nothing here runs at boot.

Round 9, while a session runs (see "charge limit" below and the README):
- USB-only charge limit (menu toggle, default on): on a USB charger, charging
  is paused at 80 % and switched back on at 40 %. Every way out switches it
  back on (stop(), restore.sh, next plugin start after a crash).
- Dead-man feeding: once the host has configured the gadget (UDC state
  "configured") and kusbtab runs, `sh /tmp/restore.sh --feed-deadman 600`
  re-arms the 600 s dead-man every 4 minutes, so a long session is not cut
  off. If KOReader dies or hangs, feeding stops and the timer fires as before.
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

local FRAME_BYTES = 80

-- Mode control frame (kusbtab round 8): EV_MSC MSC_RAW 0x4B54000m + SYN_REPORT,
-- sent once right after the FIFO is opened. m = 1 Tablet, 2 Mousepad, 3 Pen.
local EV_MSC, MSC_RAW = 4, 3
local CTL_MAGIC = 0x4B540000
local MODE_VALUE = { tablet = 1, mousepad = 2, pen = 3 }
local CTL_BYTES = 32

-- Mousepad speed in percent, sent to the helper with the mode (bits 8..15 of
-- the control value, in steps of 10 %). The host's own settings apply on top.
local MOUSE_SPEEDS = { { 50, "0.5x" }, { 100, "1x" }, { 150, "1.5x" }, { 200, "2x" }, { 300, "3x" } }
local function mouseSpeed()
    local v = G_reader_settings and G_reader_settings.readSetting
        and tonumber(G_reader_settings:readSetting("usbtablet_mouse_speed"))
    if v and v >= 30 and v <= 1000 then return v end
    return 100
end

-- Paths and timings. Only the PC test harness changes these.
local CFG = {
    fifo = "/tmp/kusbtab.fifo",
    restore = "/tmp/restore.sh",
    -- restore.sh takes its log tag ("who called us") as $1; it logs to
    -- /tmp/restore.log itself, so its output is not redirected there.
    restore_cmd = "unset LD_LIBRARY_PATH LD_PRELOAD; if command -v setsid >/dev/null 2>&1; then setsid sh %s koplugin; else sh %s koplugin; fi </dev/null >/dev/null 2>&1 &",
    strip_frac = 0.12,      -- EXIT strip: top 12% of the screen (197 px of 1648)
    -- read before opening the FIFO: SIGPIPE must be ignored (see sigpipeIgnored)
    proc_status = "/proc/self/status",
    keepalive_s = 0.05,     -- resend a still finger every 50 ms
    activity_s = 1,         -- tell AutoSuspend about activity at most once a second
    -- charge limit (round 9) and dead-man feeding
    sys = "",               -- prefix for /sys paths (PC tests only)
    proc = "/proc",
    pidfile = "/tmp/kusbtab.pid",
    restore_lock = "/tmp/kusbtab.restore.lock",
    deadman_pidfile = "/tmp/kusbtab.deadman.pid",
    -- pause marker for restore.sh (it writes 1 only if this exists)
    charge_marker_tmp = "/tmp/kusbtab.charge_paused",
    restore_marker = "usbtablet-charge-v2",   -- restore.sh must contain this
    charge_stop = 80,       -- pause charging at >= this % (USB charger only)
    charge_resume = 40,     -- switch it back on at <= this %
    charge_check_s = 60,    -- check every minute (and once at start)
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
-- Crash marker: exists while this plugin has charging paused. In KOReader's
-- settings dir (survives a KOReader crash and a reboot), so the next start
-- switches charging back on (only if this marker says it was us).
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

local frame = ffi.new("int32_t[20]")   -- 5 records x 4 x 32 bit, little endian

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

-- One frame = one write(). Returns true if written or dropped (EAGAIN);
-- false if tablet mode was stopped because of the error.
local function sendFrame(id, x, y, sec, usec)
    if not S.fd then return false end
    local t = EV_ABS
    sec, usec = u32(sec), usec
    local recs = {
        { t, ABS_MT_SLOT, 0 },
        { t, ABS_MT_TRACKING_ID, id },
        { t, ABS_MT_POSITION_X, x },
        { t, ABS_MT_POSITION_Y, y },
        { EV_SYN, SYN_REPORT, 0 },
    }
    for i = 0, 4 do
        local r = recs[i + 1]
        frame[i * 4] = sec
        frame[i * 4 + 1] = usec
        frame[i * 4 + 2] = r[1] + r[2] * 65536     -- u16 type, u16 code
        frame[i * 4 + 3] = r[3]
    end
    local n = tonumber(C.write(S.fd, frame, FRAME_BYTES))
    if n == FRAME_BYTES then
        S.frames_sent = (S.frames_sent or 0) + 1
        return true
    end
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

-- Tell kusbtab the mode (one write, before any touch frame). Returns true if
-- the whole frame was written; anything else = the helper may not know the
-- mode, so the session must not start.
local ctl = ffi.new("int32_t[8]")
local function sendMode(fd, mode)
    local sec, usec = nowTime()
    local recs = {
        { EV_MSC, MSC_RAW, CTL_MAGIC + math.floor(mouseSpeed() / 10) * 256 + MODE_VALUE[mode] },
        { EV_SYN, SYN_REPORT, 0 },
    }
    for i = 0, 1 do
        local r = recs[i + 1]
        ctl[i * 4] = u32(sec)
        ctl[i * 4 + 1] = usec
        ctl[i * 4 + 2] = r[1] + r[2] * 65536
        ctl[i * 4 + 3] = r[3]
    end
    local n = tonumber(C.write(fd, ctl, CTL_BYTES))
    return n == CTL_BYTES, ffi.errno()
end

-- ------------------------------------------------------------ keepalive --
local keepaliveTick
keepaliveTick = function()
    S.ka_scheduled = false
    if not S.active or not S.down then return end
    local ok, err = pcall(function()
        local sec, usec = nowTime()
        if sendFrame(S.last_id, S.last_x, S.last_y, sec, usec) and S.active and S.down then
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

local function penDown(x, y, sec, usec)
    if sendFrame(S.last_id, x, y, sec, usec) then
        S.down, S.last_x, S.last_y = true, x, y
        armKeepalive()
        noteActivity()
    end
end

local function penUp(sec, usec)
    cancelKeepalive()
    if S.down then
        S.down = false
        sendFrame(-1, S.last_x, S.last_y, sec, usec)
    end
end

-- ------------------------------------------------- raw event processing --
local function slot(n)
    local s = S.slots[n]
    if not s then
        s = { id = -1 }
        S.slots[n] = s
    end
    return s
end

local function inStrip(y)
    return y ~= nil and y < S.strip_h
end

local function commitFrame(ev)
    local sec, usec = evTime(ev)
    local exit_now = false
    for n, s in pairs(S.touched) do
        if s.ended then
            -- a contact ended (id -1, or replaced by a new id)
            if s.exit then
                if inStrip(s.end_y) then exit_now = true end
                s.exit = false
            elseif n == 0 then
                penUp(sec, usec)
            end
        end
        if s.began then
            s.exit = inStrip(s.y)
            if n == 0 and not s.exit and s.x and s.y then
                S.tid = (S.tid + 1) % 65536
                S.last_id = S.tid
                penDown(s.x, s.y, sec, usec)
            end
        elseif n == 0 and s.id >= 0 and not s.exit and s.x and s.y then
            if not S.down then
                -- contact whose start we did not forward (e.g. after SYN_DROPPED)
                S.tid = (S.tid + 1) % 65536
                S.last_id = S.tid
                penDown(s.x, s.y, sec, usec)
            elseif s.x ~= S.last_x or s.y ~= S.last_y then
                penDown(s.x, s.y, sec, usec)
            end
            -- position unchanged (pressure/size only): nothing; keepalive repeats it
        end
        s.began, s.ended, s.end_y = false, false, nil
        if not S.active then return end
    end
    S.touched = {}
    if exit_now and S.active then stop("exit") end
end

local function processEvent(ev)
    if ev.type == EV_SYN then
        if ev.code == SYN_REPORT then
            if S.dropping then
                -- end of a dropped stretch: state is unreliable, start over
                S.dropping = false
                for _, s in pairs(S.touched) do
                    s.began, s.ended, s.end_y = false, false, nil
                end
                S.touched = {}
                return
            end
            commitFrame(ev)
        elseif ev.code == SYN_DROPPED then
            S.dropping = true
            local sec, usec = evTime(ev)
            penUp(sec, usec)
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
            s.end_y = s.y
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

-- ------------------------------------------------- charge limit (USB) ---
-- While a session runs on a USB charger (bd71827_ac/online exactly 1, no Qi
-- supply online): charging is paused (bd71827_bat/charging = 0) at
-- >= charge_stop % and switched back on only at <= charge_resume %.
-- A 0 that something else (Amazon's battstressd) flips back to 1 is written
-- again. Checked once at start and every charge_check_s.
-- The driver (bd71827-power.c) shows "charging" as (DCIN detect && CHG_EN):
-- it reads 0 with no charger, so a 0 alone never means "paused". This plugin
-- only ever writes 1 over a pause it made itself (S.chg_paused or its
-- markers): the driver's thermal cooling device also clears CHG_EN.
-- Two markers are written BEFORE any 0, and no 0 is written if either write
-- fails: CFG.charge_marker (settings dir: the next plugin start writes 1 after
-- a crash) and CFG.charge_marker_tmp (/tmp: restore.sh writes 1 if it
-- exists). They are removed only after 1 was written successfully.
-- Pausing needs: limit on, a restore.sh with CFG.restore_marker (an older
-- one never switches charging back on), the switch file, a running kusbtab
-- (pid file + comm), its FIFO, a live dead-man timer, and no restore
-- running. The helper checks are read again right after writing 0; if one
-- fails by then, 1 is written back.
-- While paused, "USB" is not required any more (bd71827_ac/online is the
-- live DCIN detect; a real unplug ends the session through kusbtab DISABLE
-- -> restore.sh), so the flag can never make it flap.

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

local function chargeLimitOn()
    if G_reader_settings and G_reader_settings.nilOrTrue then
        return G_reader_settings:nilOrTrue("usbtablet_charge_limit")
    end
    return true
end

local QI_SUPPLIES = { "Wireless", "idt_wireless_power", "wireless" }
-- true if a Qi supply is (or may be) online: present and not exactly "0"
local function qiOnline()
    for _, n in ipairs(QI_SUPPLIES) do
        local p = psPath(n .. "/online")
        if lfs.attributes(p, "mode") ~= nil and readTrim(p) ~= "0" then
            return true
        end
    end
    return false
end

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

-- a live dead-man timer (restore.sh's marker "kusbtab-deadman" in its cmdline)
local function deadmanAlive()
    local pid = tonumber((readFile(CFG.deadman_pidfile) or ""):match("^%s*(%d+)"))
    if not pid then return false end
    local cmd = readFile(CFG.proc .. "/" .. pid .. "/cmdline")
    return cmd ~= nil and cmd:find("kusbtab-deadman", 1, true) ~= nil
end

local function markersPresent()
    return lfs.attributes(CFG.charge_marker, "mode") ~= nil
        or lfs.attributes(CFG.charge_marker_tmp, "mode") ~= nil
end

-- /tmp/restore.sh is new enough to switch charging back on
local function restoreReady()
    local s = readFile(CFG.restore)
    return s ~= nil and s:find(CFG.restore_marker, 1, true) ~= nil
end

-- Hysteresis (pure; exported for the PC tests). Returns true = keep/pause.
local function chargeWant(paused, pct, usb, qi, limit_on)
    if not limit_on or qi or pct == nil then return false end
    if paused then return pct > CFG.charge_resume end
    return usb and pct >= CFG.charge_stop
end

local function chargeOn(why)
    -- only an existing switch is written (never create a file of that name)
    local exists = lfs.attributes(switchPath(), "mode") == "file"
    local ok = exists and writeFile(switchPath(), "1")
    if ok or not exists then
        -- done (or nothing left to switch on): drop the markers
        os.remove(CFG.charge_marker)
        os.remove(CFG.charge_marker_tmp)
        S.chg_paused = false
        S.chg_wrote = false
    end
    -- write failed: markers kept, so stop()/restore.sh/next start retry
    logger.info("usbtablet: charging switched on:", why, ok and "" or "(write failed)")
    return ok
end

local function chargePause(why)
    -- markers first, so a crash or restore.sh still finds them; no 0 without both
    if not (writeFile(CFG.charge_marker, "1\n") and writeFile(CFG.charge_marker_tmp, "1\n")) then
        os.remove(CFG.charge_marker)
        os.remove(CFG.charge_marker_tmp)
        logger.warn("usbtablet: cannot write the charge markers; not pausing")
        return false
    end
    S.chg_wrote = true
    local ok = writeFile(switchPath(), "0")
    local alive, whynot = helperAlive()
    if not alive then
        -- restore may have started meanwhile: never leave a 0 behind it
        chargeOn("helper went away during the pause (" .. tostring(whynot) .. ")")
        return false
    end
    S.chg_paused = ok
    -- a failed 0: markers and S.chg_wrote kept, so stop() still writes 1
    logger.info("usbtablet: charging paused:", why, ok and "" or "(write failed)")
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

local function chargeCheck()
    if udcState() == "configured" then S.ever_configured = true end
    -- kusbtab and restore.sh both remove the FIFO: the helper is gone
    if (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode") ~= "named pipe" then
        stop("helper_gone")
        return
    end
    local limit_on = chargeLimitOn()
    local pct = tonumber((readFile(psPath("bd71827_bat/capacity")) or ""):match("%d+"))
    local usb = readTrim(psPath("bd71827_ac/online")) == "1"
    local qi = qiOnline()
    local sw = readTrim(switchPath())
    S.chg_pct = pct
    local want = chargeWant(S.chg_paused, pct, usb, qi, limit_on)
    if want and not (sw and restoreReady() and helperAlive() and deadmanAlive()) then want = false end
    if want then
        if not S.chg_paused then
            chargePause(string.format("at %d%% on USB", pct))
        elseif sw ~= "0" then
            chargePause(string.format("switched back on by something else (at %d%%)", pct))
        end
    elseif S.chg_paused then   -- never a 0 we did not write (thermal, other plugins)
        chargeOn(string.format("at %s%% (usb %s, qi %s, limit %s)", tostring(pct),
            tostring(usb), tostring(qi), tostring(limit_on)))
    end
    if S.active then feedDeadman() end
end

local chargeTick
chargeTick = function()
    if not S.active then return end
    local ok, err = pcall(chargeCheck)
    if not ok then
        logger.err("usbtablet: charge check failed:", err)
        stop("lua_error", "charge limit: " .. tostring(err))
        return
    end
    if S.active then UIManager:scheduleIn(CFG.charge_check_s, chargeTick) end
end

-- stop(): synchronous, before restore.sh runs
local function chargeEnd()
    UIManager:unschedule(chargeTick)
    if S.chg_paused or S.chg_wrote or markersPresent() then
        chargeOn("session end")
    end
    S.chg_wrote = false
end

-- ------------------------------------------------------- the screen -----
local TabletScreen

local function buildScreenClass()
    if TabletScreen then return TabletScreen end
    local Blitbuffer = require("ffi/blitbuffer")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local Font = require("ui/font")
    local Geom = require("ui/geometry")
    local Size = require("ui/size")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local TextWidget = require("ui/widget/textwidget")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")

    TabletScreen = WidgetContainer:extend{
        name = "usbtablet_screen",
        covers_fullscreen = true,
    }

    function TabletScreen:init()
        local w, h = Device.screen:getWidth(), Device.screen:getHeight()
        local strip_h = S.strip_h
        local border = Size.border.thick * 3
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        local exit_box = FrameContainer:new{
            bordersize = border,
            padding = 0,
            margin = 0,
            background = Blitbuffer.COLOR_LIGHT_GRAY,
            CenterContainer:new{
                dimen = Geom:new{ w = w - 2 * border, h = strip_h - 2 * border },
                TextWidget:new{
                    text = _("EXIT  (tap here)"),
                    face = Font:getFace("tfont", 36),
                },
            },
        }
        local body_w = math.floor(w * 0.85)
        local body = VerticalGroup:new{
            align = "center",
            TextWidget:new{
                text = S.mode == "tablet" and _("USB tablet: Tablet mode")
                    or S.mode == "pen" and _("USB tablet: Pen mode")
                    or _("USB tablet: Mousepad mode"),
                face = Font:getFace("tfont", 40),
            },
            VerticalSpan:new{ width = Size.span.vertical_large * 4 },
            TextBoxWidget:new{
                text = (S.plug_hint and (_("Ready. Now plug the USB cable into the PC.") .. "\n\n") or "")
                    .. (S.mode == "pen"
                    and _("The PC sees a pen (Windows Ink). Your finger is the pen tip, at the same place on the PC screen (below the EXIT bar).\n\nTouch = pen down, slide = draw, lift = pen up. A quick tap is a pen tap (click). Holding still may give a right-click in Windows.")
                    or ((S.mode == "tablet"
                        and _("The PC pointer goes where your finger is on this screen (below the EXIT bar).")
                        or _("Slide one finger to move the PC pointer, like a laptop touchpad."))
                        .. "\n\n"
                        .. _("Tap = click. Double tap = double click.\nTap, then touch again and slide = drag (select text, draw).")))
                    .. "\n\n"
                    .. _("A second finger is ignored.\n\nTo stop: tap EXIT at the top, or press the power button.")
                    -- static (no redraws): the setting as it was at start
                    .. (not chargeLimitOn() and ""
                        or (restoreReady() and lfs.attributes(switchPath(), "mode") == "file")
                            and ("\n\n" .. string.format(_("Charge limit on: on a USB charger, charging pauses at %d %% and resumes at %d %%."),
                                CFG.charge_stop, CFG.charge_resume))
                        or ("\n\n" .. _("Charge limit inactive: it needs the round-9 /tmp/restore.sh and the charger switch."))),
                face = Font:getFace("cfont", 24),
                width = body_w,
                alignment = "center",
            },
        }
        self[1] = FrameContainer:new{
            bordersize = 0,
            padding = 0,
            margin = 0,
            background = Blitbuffer.COLOR_WHITE,
            dimen = Geom:new{ x = 0, y = 0, w = w, h = h },
            VerticalGroup:new{
                align = "center",
                exit_box,
                CenterContainer:new{
                    dimen = Geom:new{ w = w, h = h - strip_h },
                    body,
                },
            },
        }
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

-- ------------------------------------------------------- start / stop ---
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

local QUIET = { suspend = true, close = true, exit_koreader = true, restart = true,
                reboot = true, poweroff = true, widget_closed = true, exit = true,
                plugin_stopped = true }

stop = function(reason, detail)
    if not S.active then return end     -- idempotent
    S.active = false
    reason = reason or "stop"
    logger.info("usbtablet: stopping:", reason, detail or "",
                "frames sent", S.frames_sent or 0, "dropped", S.frames_dropped or 0)
    -- synchronous part first: handler back, timers off, charging on, fd closed
    pcall(uninstall)
    pcall(cancelKeepalive)
    local cok, cerr = pcall(chargeEnd)
    if not cok then
        logger.err("usbtablet: switching charging back on failed:", cerr)
        pcall(function()
            if (S.chg_paused or S.chg_wrote) and lfs.attributes(switchPath(), "mode") == "file" then
                writeFile(switchPath(), "1")
            end
        end)
    end
    if S.down and S.fd and reason ~= "helper_gone" and reason ~= "write_error" then
        -- lift the pen now instead of waiting for kusbtab's writer-gone/watchdog
        -- (an error here calls stop() again, which returns at once: S.active is false)
        pcall(function()
            local sec, usec = nowTime()
            S.down = false
            sendFrame(-1, S.last_x or 0, S.last_y or 0, sec, usec)
        end)
    end
    S.down = false
    pcall(closeFd)
    if S.input and S.input.resetState then
        pcall(S.input.resetState, S.input)   -- clean gesture state for KOReader
    end
    S.input = nil
    pcall(runRestore)
    local widget = S.widget
    S.widget = nil
    if widget then
        UIManager:nextTick(function() UIManager:close(widget, "full") end)
    end
    if not QUIET[reason] then
        local text
        if reason == "helper_gone" and S.from_setup and not S.ever_configured then
            -- one-tap session, the PC never configured the gadget: almost
            -- always the 10-minute safety timer (no cable plugged in)
            text = _("USB tablet: the PC never connected (no cable within 10 minutes), so the safety timer set USB back to normal. Tap Start again when you are ready to plug in.")
        elseif reason == "helper_gone" then
            text = _("USB tablet: the helper (kusbtab) is gone. Tablet mode stopped.")
        else
            text = _("USB tablet: stopped because of an error:") .. "\n" .. tostring(detail or reason)
        end
        message(text)
    end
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

-- A FIFO with a reader is open (fd): start the session on it. true = started.
local function openSession(mode, fd)
    local screen = Device.screen
    local sent, serr = sendMode(fd, mode)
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
    S.down = false
    S.dropping = false
    S.ka_scheduled = false
    S.frames_sent, S.frames_dropped = 0, 0
    S.last_activity = nil
    S.strip_h = math.floor(screen:getHeight() * CFG.strip_frac)
    S.chg_paused, S.chg_wrote, S.chg_pct = false, false, nil
    S.last_feed, S.feeds = nil, 0
    S.ever_configured = false
    S.active = true
    local ok, err = pcall(function()
        install(input)
        if input.resetState then input:resetState() end
        local Screen = buildScreenClass()
        S.widget = Screen:new{}
        UIManager:show(S.widget, "full")
        -- charge limit / dead-man feeding: once now, then every minute
        UIManager:unschedule(chargeTick)
        UIManager:nextTick(chargeTick)
    end)
    if not ok then
        logger.err("usbtablet: start failed:", err)
        stop("start_failed", tostring(err))
        return false
    end
    logger.info("usbtablet: tablet mode on (", mode, "), fd", fd, "exit strip", S.strip_h, "px")
    return true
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

local function setupSteps(dirty)
    local setup = "sh " .. shq(CFG.tmp .. "/setup.sh") .. " "
    local lock = shq(CFG.restore_lock)
    local steps = {}
    local function add(label, cmd, timeout)
        steps[#steps + 1] = { label = label, cmd = cmd, timeout = timeout or CFG.stage_timeout_s }
    end
    add(_("copying the helper to /tmp"), copyCmd())
    if dirty then
        -- an earlier session is left over. First wait for the waiter of a
        -- cancelled run (it ends with its own restore): only while its pid
        -- is a live "usbtablet-cancel" process (no pid after 10 s, a dead
        -- pid, or 240 s = stale: removed). Then restore.sh, and wait for any
        -- restore (also one started by an earlier EXIT) to finish.
        local cd = shq(cancelDir())
        add(_("clearing the last session"), "n=0; while [ -d " .. cd .. " ] && [ $n -lt 240 ]; do p=$(cat " .. cd
            .. "/pid 2>/dev/null); if [ -n \"$p\" ]; then tr '\\000' ' ' < /proc/\"$p\"/cmdline 2>/dev/null | grep -q usbtablet-cancel || break; "
            .. "elif [ $n -ge 10 ]; then break; fi; sleep 1; n=$((n + 1)); done; rm -rf " .. cd .. "; "
            .. "sh " .. shq(CFG.restore) .. " koplugin-setup; n=0; while [ -d " .. lock
            .. " ] && [ $n -lt 150 ]; do sleep 1; n=$((n + 1)); done; [ ! -d " .. lock .. " ]", CFG.restore_timeout_s)
    end
    add(_("checking (preflight)"), setup .. "preflight")
    add(_("starting the 10-minute safety timer"), setup .. "deadman")
    add(_("mounting configfs"), setup .. "configfs")
    add(_("loading the USB function driver"), setup .. "ffsmod")
    add(_("unloading the stock USB drive"), setup .. "stockout")
    add(_("creating the tablet gadget"), setup .. "gadget")
    add(_("starting the helper"), setup .. "helper fifo")
    add(_("connecting the gadget to USB"), setup .. "bind")
    add(_("restarting the safety timer"), setup .. "deadman")
    return steps
end

local function buildSetupScreenClass()
    if SetupScreen then return SetupScreen end
    local Blitbuffer = require("ffi/blitbuffer")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local Font = require("ui/font")
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local Size = require("ui/size")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local TextWidget = require("ui/widget/textwidget")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")

    SetupScreen = InputContainer:extend{
        name = "usbtablet_setup",
        covers_fullscreen = true,
        text = "",
    }
    function SetupScreen:init()
        local w, h = Device.screen:getWidth(), Device.screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        self.ges_events = { TapCancel = { GestureRange:new{ ges = "tap", range = self.dimen } } }
        self:render()
    end
    function SetupScreen:render()
        local w, h = self.dimen.w, self.dimen.h
        self[1] = FrameContainer:new{
            bordersize = 0, padding = 0, margin = 0,
            background = Blitbuffer.COLOR_WHITE,
            dimen = Geom:new{ x = 0, y = 0, w = w, h = h },
            CenterContainer:new{
                dimen = Geom:new{ w = w, h = h },
                VerticalGroup:new{
                    align = "center",
                    TextWidget:new{ text = self.title or "", face = Font:getFace("tfont", 36) },
                    VerticalSpan:new{ width = Size.span.vertical_large * 4 },
                    TextBoxWidget:new{
                        text = self.text,
                        face = Font:getFace("cfont", 24),
                        width = math.floor(w * 0.85),
                        alignment = "center",
                    },
                },
            },
        }
    end
    function SetupScreen:setText(t)
        self.text = t
        self:render()
        UIManager:setDirty(self, "ui")
    end
    function SetupScreen:onTapCancel()
        cancelSetup("cancel")
        return true
    end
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

local function setupText(st, extra)
    local step = st.steps[st.i]
    return string.format(_("Step %d of %d: %s …"), st.i, #st.steps, step and step.label or "")
        .. "\n\n" .. _("Keep the USB cable unplugged for now.")
        .. (extra and ("\n\n" .. extra) or "")
        .. "\n\n" .. _("Tap anywhere to cancel.")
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
    if st.screen then st.screen:setText(setupText(st)) end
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
    S.plug_hint = true
    S.from_setup = true
    if not openSession(st.mode, fd) then
        S.plug_hint, S.from_setup = false, false
        pcall(runRestore)
        return
    end
    S.plug_hint = false     -- the screen text is built once, at show time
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
        st.screen = Screen:new{
            title = mode == "tablet" and _("USB tablet: setting up Tablet mode")
                or mode == "pen" and _("USB tablet: setting up Pen mode")
                or _("USB tablet: setting up Mousepad mode"),
            text = setupText(st),
        }
        UIManager:show(st.screen, "full")
        runStep(st)
    end)
    if not ok then
        logger.err("usbtablet: setup start failed:", err)
        if not st.done then setupFail(st, "Lua error: " .. tostring(err), true) end
    end
end

local function start(mode)
    if S.active or S.setup then return end   -- no double start
    if not MODE_VALUE[mode] then mode = "mousepad" end   -- unknown/missing: Mousepad
    local screen = Device.screen
    if screen:getRotationMode() ~= 0 then
        message(_("USB tablet: rotate to normal portrait first (rotation 0)."))
        return
    end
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
            S.plug_hint, S.from_setup = false, false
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

local function speedMenu()
    local items = {}
    for i, s in ipairs(MOUSE_SPEEDS) do
        items[i] = {
            text = s[2],
            checked_func = function() return mouseSpeed() == s[1] end,
            keep_menu_open = true,
            callback = function()
                if G_reader_settings and G_reader_settings.saveSetting then
                    G_reader_settings:saveSetting("usbtablet_mouse_speed", s[1])
                end
            end,
        }
    end
    return items
end

function UsbTablet:addToMainMenu(menu_items)
    -- sorting_hint "tools": the root of the Tools tab (appended after
    -- "More tools"), in both the reader and the file manager menu
    -- (MenuSorter attaches an item not in the menu order to the menu whose
    -- id is its sorting_hint; "tools" is a tab id in both orders).
    menu_items.usb_tablet = {
        text = _("USB tablet mode"),
        sorting_hint = "tools",
        -- no checked_func: TouchMenu then closes itself after the callback
        -- (touchmenu.lua onMenuSelect), and start() runs after that
        sub_item_table = {
            {
                text = _("Start: Mousepad"),
                callback = function()
                    UIManager:nextTick(function() start("mousepad") end)
                end,
            },
            {
                text = _("Start: Tablet"),
                callback = function()
                    UIManager:nextTick(function() start("tablet") end)
                end,
            },
            {
                text = _("Start: Pen"),
                callback = function()
                    UIManager:nextTick(function() start("pen") end)
                end,
                separator = true,
            },
            {
                -- short, so it fits one line of the TouchMenu (round 10);
                -- the full explanation is the long-press help
                text = string.format(_("Charge limit: %d–%d %% (USB)"),
                    CFG.charge_stop, CFG.charge_resume),
                help_text = string.format(_("During a USB tablet session on a USB charger (not Qi), charging is paused at %d %% and switched back on at %d %%. Every way out of the session switches charging back on."),
                    CFG.charge_stop, CFG.charge_resume),
                checked_func = function() return chargeLimitOn() end,
                keep_menu_open = true,
                callback = function()
                    if G_reader_settings and G_reader_settings.saveSetting then
                        G_reader_settings:saveSetting("usbtablet_charge_limit", not chargeLimitOn())
                    end
                end,
            },
            {
                text_func = function()
                    return string.format(_("Mousepad speed: %gx"), mouseSpeed() / 100)
                end,
                sub_item_table = speedMenu(),
            },
        },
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

-- for the PC test harness only
UsbTablet._test = { S = S, CFG = CFG, start = start, stop = function(...) return stop(...) end,
                    screen_class = function() return buildScreenClass() end,
                    keepaliveTick = keepaliveTick, chargeTick = chargeTick,
                    chargeWant = chargeWant, helperAlive = helperAlive,
                    cancelSetup = function(...) return cancelSetup(...) end,
                    setupSteps = setupSteps, copyCmd = copyCmd }

return UsbTablet
