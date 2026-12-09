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
(m = 1 Tablet = absolute pointer, 2 Mousepad = relative like a touchpad).
The menu entry (Tools tab) has "Start: Mousepad" and "Start: Tablet".
Taps and gestures are interpreted by kusbtab (--tap-click), not here.

A contact that starts inside the EXIT strip (top of the screen) is never
forwarded; lifting it inside the strip ends tablet mode. Tablet mode also
ends on suspend, close, exit, restart, reboot and power off, on any
FIFO error that means the helper is gone, and on any Lua error in here.
Ending it puts KOReader's handler back, closes the FIFO and starts
`sh /tmp/restore.sh` (only if that file exists).

Key events (power button, sleep cover) are never touched.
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
-- sent once right after the FIFO is opened. m = 1 Tablet, 2 Mousepad.
local EV_MSC, MSC_RAW = 4, 3
local CTL_MAGIC = 0x4B540000
local MODE_VALUE = { tablet = 1, mousepad = 2 }
local CTL_BYTES = 32

-- Paths and timings. Only the PC test harness changes these.
local CFG = {
    fifo = "/tmp/kusbtab.fifo",
    restore = "/tmp/restore.sh",
    -- restore.sh takes its log tag ("who called us") as $1; it logs to
    -- /tmp/restore.log itself, so its output is not redirected there.
    restore_cmd = "if command -v setsid >/dev/null 2>&1; then setsid sh %s koplugin; else sh %s koplugin; fi </dev/null >/dev/null 2>&1 &",
    strip_frac = 0.12,      -- EXIT strip: top 12% of the screen (197 px of 1648)
    -- read before opening the FIFO: SIGPIPE must be ignored (see sigpipeIgnored)
    proc_status = "/proc/self/status",
    keepalive_s = 0.05,     -- resend a still finger every 50 ms
    activity_s = 1,         -- tell AutoSuspend about activity at most once a second
}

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
        { EV_MSC, MSC_RAW, CTL_MAGIC + MODE_VALUE[mode] },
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
                text = S.mode == "tablet" and _("USB tablet: Tablet mode") or _("USB tablet: Mousepad mode"),
                face = Font:getFace("tfont", 40),
            },
            VerticalSpan:new{ width = Size.span.vertical_large * 4 },
            TextBoxWidget:new{
                text = (S.mode == "tablet"
                    and _("The PC pointer goes where your finger is on this screen (below the EXIT bar).")
                    or _("Slide one finger to move the PC pointer, like a laptop touchpad."))
                    .. "\n\n"
                    .. _("Tap = click. Double tap = double click.\nTap, then touch again and slide = drag (select text, draw).\n\nA second finger is ignored.\n\nTo stop: tap EXIT at the top, or press the power button."),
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
    -- synchronous part first: handler back, timer off, fd closed
    pcall(uninstall)
    pcall(cancelKeepalive)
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
        if reason == "helper_gone" then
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

local function start(mode)
    if S.active then return end
    if mode ~= "tablet" then mode = "mousepad" end   -- unknown/missing: Mousepad
    local screen = Device.screen
    if screen:getRotationMode() ~= 0 then
        message(_("USB tablet: rotate to normal portrait first (rotation 0)."))
        return
    end
    local lmode = (lfs.symlinkattributes or lfs.attributes)(CFG.fifo, "mode")
    if lmode == nil then
        message(_("USB tablet: helper not running (no /tmp/kusbtab.fifo). Start kusbtab in FIFO mode first."))
        return
    elseif lmode ~= "named pipe" then
        message(_("USB tablet: /tmp/kusbtab.fifo is not a FIFO. Not using it."))
        return
    end
    if not sigpipeIgnored() then
        message(_("USB tablet: SIGPIPE is not ignored in KOReader, so a stopped helper could crash it. Not starting."))
        return
    end
    local fd = C.open(CFG.fifo, bit.bor(O_WRONLY, O_NONBLOCK, O_CLOEXEC, O_NOFOLLOW))
    fd = tonumber(fd)
    if fd < 0 then
        local err = ffi.errno()
        if err == ENXIO then
            message(_("USB tablet: helper not running (nobody reads /tmp/kusbtab.fifo)."))
        elseif err == ENOENT then
            message(_("USB tablet: helper not running (no /tmp/kusbtab.fifo)."))
        else
            message(_("USB tablet: cannot open the FIFO:") .. " " .. ffi.string(C.strerror(err)))
        end
        return
    end
    local sent, serr = sendMode(fd, mode)
    if not sent then
        C.close(fd)
        if serr == EPIPE or serr == ENXIO then
            message(_("USB tablet: helper not running (nobody reads /tmp/kusbtab.fifo)."))
        else
            message(_("USB tablet: could not tell the helper the mode:") .. " " .. ffi.string(C.strerror(serr)))
        end
        return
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
    S.active = true
    local ok, err = pcall(function()
        install(input)
        if input.resetState then input:resetState() end
        local Screen = buildScreenClass()
        S.widget = Screen:new{}
        UIManager:show(S.widget, "full")
    end)
    if not ok then
        logger.err("usbtablet: start failed:", err)
        stop("start_failed", tostring(err))
        return
    end
    logger.info("usbtablet: tablet mode on (", mode, "), fd", fd, "exit strip", S.strip_h, "px")
end

-- ------------------------------------------------------- the plugin -----
local UsbTablet = WidgetContainer:extend{
    name = "usbtablet",
    is_doc_only = false,
}

function UsbTablet:init()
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
        },
    }
end

-- None of these return true (that would stop the event for other modules).
function UsbTablet:onSuspend() stop("suspend") end
function UsbTablet:onExit() stop("exit_koreader") end
function UsbTablet:onRestart() stop("restart") end
function UsbTablet:onReboot() stop("reboot") end
function UsbTablet:onPowerOff() stop("poweroff") end
function UsbTablet:onCloseWidget() stop("close") end
function UsbTablet:stopPlugin() stop("plugin_stopped") end

-- for the PC test harness only
UsbTablet._test = { S = S, CFG = CFG, start = start, stop = function(...) return stop(...) end,
                    screen_class = function() return buildScreenClass() end,
                    keepaliveTick = keepaliveTick }

return UsbTablet
