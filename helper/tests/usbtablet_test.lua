--[[
PC test harness for usbtablet.koplugin (run under luajit in WSL by
tests/usbtablet_test.sh). Stubs the KOReader modules the plugin uses and
drives the plugin with raw KOReader-style events {type, code, value, time}.
The FIFO is real; the reader is the native kusbtab --selftest --touch-src
(started by the shell script), whose printed coordinates the script checks.

usage: luajit usbtablet_test.lua PLUGIN_DIR WORKDIR SCENARIO
  SCENARIO = main | modes | gone | refuse | eagain | charge
]]
local PLUGIN_DIR, W, SCEN = arg[1], arg[2], arg[3]
local ffi = require("ffi")
ffi.cdef[[
struct ut_timespec { long tv_sec; long tv_nsec; };
int clock_gettime(int, struct ut_timespec *);
int poll(void *, unsigned long, int);
void *signal(int, void *);
]]
local C = ffi.C
-- KOReader (reader.lua) ignores SIGPIPE (SigIgn 0x1004 on the device); so do we,
-- so a dead reader shows up as EPIPE, as on the Kindle.
C.signal(13, ffi.cast("void *", 1))

local P, F = 0, 0
local function chk(cond, what)
    if cond then P = P + 1; print("PASS: " .. what) else F = F + 1; print("FAIL: " .. what) end
end

local ts = ffi.new("struct ut_timespec")
local function realtime_us()
    C.clock_gettime(0, ts)
    return tonumber(ts.tv_sec) * 1000000 + math.floor(tonumber(ts.tv_nsec) / 1000)
end
local function mono_s()
    C.clock_gettime(1, ts)
    return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) / 1e9
end
local function msleep(ms) C.poll(nil, 0, ms) end

-- ------------------------------------------------------------ stubs ------
local function class()
    local c = {}
    c.__index = c
    function c:extend(o) o = o or {}; o.__index = o; return setmetatable(o, self) end
    function c:new(o) o = o or {}; setmetatable(o, self); self.__index = self; if o.init then o:init() end; return o end
    return c
end

package.preload["gettext"] = function() return setmetatable({}, { __call = function(_, s) return s end }) end
package.preload["logger"] = function()
    local function q() end
    local function e(...) io.stderr:write("[logger] ", table.concat((function(...) local t = {} for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end return t end)(...), " "), "\n") end
    return { info = q, dbg = q, warn = e, err = e }
end
package.preload["ffi/posix_h"] = function()
    -- the same prototypes as KOReader's ffi/posix_h.lua (v2026.07.1)
    ffi.cdef[[
int open(const char *, int, ...);
int close(int);
ssize_t write(int, const void *, size_t);
char *strerror(int);
]]
end
package.preload["ui/time"] = function() return { realtime = realtime_us } end
package.preload["libs/libkoreader-lfs"] = function()
    local function t(flag, p)
        local r = os.execute(string.format("test %s '%s'", flag, p))
        return r == 0 or r == true
    end
    local function mode(p, follow)
        if not follow and t("-L", p) then return "link" end
        if t("-p", p) then return "named pipe" end
        if t("-f", p) then return "file" end
        if t("-d", p) then return "directory" end
        if t("-e", p) then return "other" end
        return nil
    end
    return {
        attributes = function(p, what) assert(what == "mode"); return mode(p, true) end,
        symlinkattributes = function(p, what) assert(what == "mode"); return mode(p, false) end,
        currentdir = function() local h = io.popen("pwd"); local d = h:read("*l"); h:close(); return d end,
        mkdir = function(p) return os.execute("mkdir '" .. p .. "' 2>/dev/null") == 0 or nil end,
        dir = function(p)
            if not t("-d", p) then error("cannot open " .. p) end
            local names = {}
            local f = io.popen("ls -a '" .. p .. "'")
            for l in f:lines() do names[#names + 1] = l end
            f:close()
            local i = 0
            return function() i = i + 1; return names[i] end, nil
        end,
    }
end
-- KOReader's global settings object (nilOrTrue / saveSetting)
G_reader_settings = {
    data = {},
    nilOrTrue = function(self, k) return self.data[k] == nil or self.data[k] == true end,
    saveSetting = function(self, k, v) self.data[k] = v end,
    readSetting = function(self, k) return self.data[k] end,
}

-- Input: a class with KOReader's handler names; inhibitInput is the touch part
-- of KOReader's Input:inhibitInput (frontend/device/input.lua v2026.07.1).
local Input = {}
Input.__index = Input
local orig_calls = 0
function Input:handleTouchEv(ev) orig_calls = orig_calls + 1 end
function Input:voidEv(ev) return end
local reset_calls = 0
-- like KOReader's: also wipes the slot data (ev_slots)
function Input:resetState() reset_calls = reset_calls + 1; self.cur_slot = 0; self.ev_slots = { [0] = { slot = 0 } } end
function Input:inhibitInput(toggle)
    if toggle then
        if not self._abs_ev_handler then
            self._abs_ev_handler = self.handleTouchEv
            self.handleTouchEv = self.voidEv
        end
        self:resetState()
    else
        if self._abs_ev_handler then
            self.handleTouchEv = self._abs_ev_handler
            self._abs_ev_handler = nil
        end
    end
end
local input = setmetatable({ cur_slot = 0 }, Input)
local rotation = 0
package.preload["device"] = function()
    return {
        input = input,
        screen = {
            getRotationMode = function() return rotation end,
            getWidth = function() return 1236 end,
            getHeight = function() return 1648 end,
        },
    }
end

-- UIManager: a task queue run by run_for(); a window stack; the InputEvent hook
local UI = { tasks = {}, stack = {}, hook_calls = 0, shown = {}, messages = {} }
function UI:scheduleIn(s, f) table.insert(self.tasks, { t = mono_s() + s, f = f }) end
function UI:nextTick(f) self:scheduleIn(0, f) end
function UI:unschedule(f)
    for i = #self.tasks, 1, -1 do if self.tasks[i].f == f then table.remove(self.tasks, i) end end
end
function UI:show(w)
    if w.is_info then return end   -- InfoMessages are recorded in UI.messages
    table.insert(self.stack, w); table.insert(self.shown, w)
end
function UI:close(w)
    for i = #self.stack, 1, -1 do
        if self.stack[i] == w then
            table.remove(self.stack, i)
            if w.onCloseWidget then w:onCloseWidget() end
        end
    end
end
function UI:setDirty() end
function UI:broadcast(name)
    for i = #self.stack, 1, -1 do
        local w = self.stack[i]
        if w and w["on" .. name] then
            local r = w["on" .. name](w)
            chk(r == nil, "widget on" .. name .. " returns nothing")
        end
    end
end
UI.event_hook = { execute = function(_, name) if name == "InputEvent" then UI.hook_calls = UI.hook_calls + 1 end end }
local function run_for(ms)
    local stop_at = mono_s() + ms / 1000
    repeat
        local now = mono_s()
        local i = 1
        while i <= #UI.tasks do
            local task = UI.tasks[i]
            if task.t <= now then table.remove(UI.tasks, i); task.f() else i = i + 1 end
        end
        msleep(2)
    until mono_s() >= stop_at
end
local KA   -- the plugin's keepalive function, set after loading it
local function ka_tasks()
    local n = 0
    for _, t in ipairs(UI.tasks) do if t.f == KA then n = n + 1 end end
    return n
end
package.preload["ui/uimanager"] = function() return UI end

local WidgetContainer = class()
package.preload["ui/widget/container/widgetcontainer"] = function() return WidgetContainer end
for _, m in ipairs({ "ui/widget/container/centercontainer", "ui/widget/container/framecontainer",
                     "ui/widget/textboxwidget", "ui/widget/textwidget", "ui/widget/verticalgroup",
                     "ui/widget/verticalspan", "ui/widget/container/inputcontainer" }) do
    package.preload[m] = function() return class() end
end
package.preload["ui/widget/infomessage"] = function()
    local c = class()
    local new = c.new
    function c:new(o) table.insert(UI.messages, o.text); o.is_info = true; return new(self, o) end
    return c
end
package.preload["ui/gesturerange"] = function() return { new = function(_, o) return o end } end
package.preload["ffi/blitbuffer"] = function() return { COLOR_WHITE = 0, COLOR_LIGHT_GRAY = 1, COLOR_BLACK = 2 } end
package.preload["ui/font"] = function() return { getFace = function() return {} end } end
package.preload["ui/geometry"] = function() return { new = function(_, o) return o end } end
package.preload["ui/size"] = function() return { border = { thick = 2 }, span = { vertical_large = 5 } } end

-- ------------------------------------------------------- the plugin -------
local plugin_file = PLUGIN_DIR .. "/main.lua"
local Plugin = dofile(plugin_file)
local T = Plugin._test
local S, CFG = T.S, T.CFG
KA = T.keepaliveTick
assert(type(KA) == "function")
CFG.fifo = W .. "/kusbtab.fifo"
CFG.restore = W .. "/restore.sh"
-- charge limit: a fake sysfs below W/sys (absent = no charger, never pauses)
CFG.sys = W .. "/sys"
CFG.pidfile = W .. "/kusbtab.pid"
CFG.restore_lock = W .. "/kusbtab.restore.lock"
CFG.charge_marker = W .. "/usbtablet.charge_paused"
-- one-tap start (round 10): no helper/ folder unless the onetap scenario makes one
CFG.helper_dir = W .. "/no_helper"
CFG.tmp = W
CFG.gadget_dir = W .. "/gadget"

-- two instances, like the reader and the file manager
local menu_items = {}
local fake_ui = { menu = { registerToMainMenu = function(_, p) p:addToMainMenu(menu_items) end } }
local inst_reader = Plugin:new{ ui = fake_ui }
local inst_fm = Plugin:new{ ui = fake_ui }

-- ------------------------------------------------------- event helpers ----
local EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
local SLOT, TID, X, Y, PRESS, MAJOR = 0x2f, 0x39, 0x35, 0x36, 0x3a, 0x30
local function tv() local t = realtime_us(); return { sec = math.floor(t / 1e6), usec = t % 1000000 } end
local function ev(type, code, value) return { type = type, code = code, value = value, time = tv() } end
-- what KOReader's Input:waitEvent does with an EV_ABS/EV_SYN event
local function feed(list)
    for _, e in ipairs(list) do
        if e.type == EV_ABS or e.type == EV_SYN then input:handleTouchEv(e) end
    end
end
local function syn() return ev(EV_SYN, 0, 0) end
local tid_counter = 100
local function down(slot, x, y)
    tid_counter = tid_counter + 1
    return { ev(EV_ABS, SLOT, slot), ev(EV_ABS, TID, tid_counter), ev(EV_ABS, X, x), ev(EV_ABS, Y, y),
             ev(EV_ABS, PRESS, 40), ev(EV_ABS, MAJOR, 3), ev(EV_KEY, 330, 1), syn() }
end
local function move(slot, x, y)
    local l = { ev(EV_ABS, SLOT, slot) }
    if x then table.insert(l, ev(EV_ABS, X, x)) end
    if y then table.insert(l, ev(EV_ABS, Y, y)) end
    table.insert(l, ev(EV_ABS, PRESS, 41)); table.insert(l, syn())
    return l
end
local function up(slot) return { ev(EV_ABS, SLOT, slot), ev(EV_ABS, TID, -1), ev(EV_KEY, 330, 0), syn() } end

local function restore_runs()
    local f = io.open(W .. "/restore.marker"); if not f then return 0 end
    local n = 0; for l in f:lines() do if l:find("^ran koplugin") then n = n + 1 end end; f:close(); return n
end
-- round 8: the menu entry is a submenu: [1] Start: Mousepad, [2] Start: Tablet,
-- round 10: [3] Start: Pen, [4] charge limit, [5] Mousepad speed
local function start_tablet(mode)
    local idx = { tablet = 2, pen = 3 }
    menu_items.usb_tablet.sub_item_table[idx[mode] or 1].callback()
    run_for(5)   -- the nextTick (and start()'s own)
    run_for(5)
    return S.active
end
local function screen_title()
    local ok, t = pcall(function() return S.widget[1][1][2][1][1].text end)
    return ok and t or nil
end
local function handler_is_stock()
    local h = rawget(input, "handleTouchEv")
    return (h == nil or h == Input.handleTouchEv) and rawget(input, "_abs_ev_handler") == nil
end

-- ----------------------------------------------------------- scenarios ---
if SCEN == "main" then
    chk(menu_items.usb_tablet ~= nil and menu_items.usb_tablet.text == "USB tablet mode", "menu entry 'USB tablet mode' registered")
    local sub = menu_items.usb_tablet.sub_item_table
    chk(menu_items.usb_tablet.sorting_hint == "tools", "menu entry at the root of the Tools tab (sorting_hint 'tools')")
    chk(type(sub) == "table" and #sub == 5 and sub[1].text == "Start: Mousepad" and sub[2].text == "Start: Tablet"
        and sub[3].text == "Start: Pen"
        and type(sub[1].callback) == "function" and type(sub[2].callback) == "function" and type(sub[3].callback) == "function"
        and sub[1].checked_func == nil and sub[2].checked_func == nil and sub[3].checked_func == nil
        and sub[3].separator == true and not sub[2].separator,
        "submenu: Start: Mousepad, Start: Tablet, Start: Pen (no checked_func: the menu closes before start; separator after Pen)")

    -- rotation refused
    rotation = 1
    chk(not start_tablet() and S.fd == nil and #UI.stack == 0, "rotation 1: not started")
    chk(UI.messages[#UI.messages] and UI.messages[#UI.messages]:find("rotate"), "rotation 1: message says rotate")
    rotation = 0

    -- 1. plain stroke
    chk(start_tablet(), "start: active")
    chk(rawget(input, "handleTouchEv") ~= nil and S.fd ~= nil and #UI.stack == 1, "start: wrapper installed, fd open, screen shown")
    chk(reset_calls >= 1, "start: input:resetState() called")
    orig_calls = 0
    feed(down(0, 100, 300)); feed(move(0, 110, 310)); feed(move(0, 120, 320)); feed(up(0))
    chk(orig_calls == 0, "stroke: original handler never called while active")
    chk(S.frames_sent == 4, "stroke: 4 frames written (down, 2 moves, up): " .. tostring(S.frames_sent))
    chk(ka_tasks() == 0, "stroke: keepalive cancelled on lift")
    chk(UI.hook_calls >= 1, "stroke: AutoSuspend InputEvent hook fed (" .. UI.hook_calls .. ")")

    -- 2. pressure-only frames: no new frame (position unchanged)
    feed(down(0, 200, 400))
    local n0 = S.frames_sent
    for i = 1, 3 do feed({ ev(EV_ABS, PRESS, 30 + i), ev(EV_ABS, MAJOR, 4), syn() }) end
    chk(S.frames_sent == n0, "pressure-only frames: nothing extra sent")
    feed(up(0))

    -- 3. two fingers: slot 1 never forwarded
    n0 = S.frames_sent
    feed(down(0, 300, 500)); feed(down(1, 900, 900)); feed(move(1, 910, 910)); feed(up(1))
    feed(move(0, 305, 505)); feed(up(0))
    chk(S.frames_sent - n0 == 3, "two fingers: only slot 0 sent (3 frames): " .. (S.frames_sent - n0))

    -- frame omitting ABS_MT_SLOT continues the last slot (kernel omits unchanged slot)
    n0 = S.frames_sent
    feed(down(0, 320, 520)); feed({ ev(EV_ABS, X, 330), syn() }); feed(up(0))
    chk(S.frames_sent - n0 == 3, "frame without ABS_MT_SLOT applies to the current slot")

    -- 4. keepalive: hold still 1.5 s
    feed(down(0, 400, 600))
    local k0 = S.frames_sent
    run_for(1500)
    local ka = S.frames_sent - k0
    chk(ka >= 15, "keepalive: " .. ka .. " repeats in 1.5 s (>= 15)")
    feed(up(0))
    run_for(100)
    chk(ka_tasks() == 0 and not S.ka_scheduled, "keepalive: stopped after lift")

    -- 5. id replaced without -1 (lift and touch inside one frame): up then down
    feed(down(0, 450, 650))
    n0 = S.frames_sent
    tid_counter = tid_counter + 1
    feed({ ev(EV_ABS, TID, tid_counter), ev(EV_ABS, X, 460), ev(EV_ABS, Y, 660), syn() })
    chk(S.frames_sent - n0 == 2, "id replaced: up + down sent")
    feed(up(0))

    -- 6. SYN_DROPPED mid-stroke lifts the pen; contact resumes as a new stroke
    feed(down(0, 470, 670))
    feed({ ev(EV_ABS, X, 471), ev(EV_SYN, 3, 0), ev(EV_ABS, X, 999), syn() })
    chk(not S.down, "SYN_DROPPED: pen lifted")
    feed(move(0, 480, 680))
    chk(S.down, "after SYN_DROPPED: next frame starts a new stroke")
    feed(up(0))

    -- 7. contact starting in the EXIT strip, moving out, lifting outside: nothing sent, no stop
    n0 = S.frames_sent
    feed(down(0, 700, 50)); feed(move(0, 700, 800)); feed(up(0))
    chk(S.active and S.frames_sent == n0, "strip start, lift outside: nothing sent, still active")
    -- 8. contact starting outside, lifting inside the strip: forwarded, no stop
    feed(down(0, 720, 900)); feed(move(0, 720, 40)); feed(up(0))
    chk(S.active and S.frames_sent - n0 == 3, "outside start, lift in strip: forwarded, still active")
    -- second finger tapping EXIT while slot 0 draws
    feed(down(0, 740, 1000))
    local r0 = restore_runs()
    feed(down(1, 600, 60)); feed(up(1))
    chk(not S.active, "EXIT tap with a second finger (slot 1) while drawing: stopped")
    chk(handler_is_stock(), "EXIT: KOReader handler restored")
    chk(S.fd == nil and ka_tasks() == 0, "EXIT: fd closed, no keepalive task")
    orig_calls = 0
    feed(up(0))
    chk(orig_calls == 3, "after stop: events reach KOReader again (" .. orig_calls .. " of 3)")
    run_for(300)
    chk(#UI.stack == 0, "EXIT: screen closed")
    chk(restore_runs() == r0 + 1, "EXIT: restore.sh started once")

    -- 9. EXIT tap with slot 0
    chk(start_tablet(), "restart tablet mode")
    feed(down(0, 600, 50)); feed(move(0, 610, 60))
    chk(S.active and S.frames_sent == 0, "EXIT strip contact: not forwarded")
    feed(up(0))
    chk(not S.active and handler_is_stock(), "EXIT strip lift: stopped, handler restored")
    T.stop("suspend"); inst_reader:onSuspend(); inst_fm:onExit()
    run_for(300)
    chk(restore_runs() == r0 + 2, "stop is idempotent: restore ran once for this session (" .. restore_runs() - r0 .. " total)")

    -- 10. error injection: a broken event -> stop, handler restored
    chk(start_tablet(), "start for error injection")
    feed({ ev(EV_ABS, TID, nil) })
    chk(not S.active and handler_is_stock(), "Lua error in handler: stopped, handler restored")
    run_for(50)
    chk(UI.messages[#UI.messages] and UI.messages[#UI.messages]:find("error"), "Lua error: message shown")

    -- 11. suspend while a finger is down (broadcast to the screen widget first)
    chk(start_tablet(), "start for suspend")
    feed(down(0, 800, 1000))
    chk(S.ka_scheduled, "suspend: keepalive running before")
    UI:broadcast("Suspend")
    chk(not S.active and handler_is_stock() and S.fd == nil, "suspend: stopped, handler restored, fd closed")
    chk(ka_tasks() == 0, "suspend: keepalive does not survive")
    -- KOReader then inhibits and later restores input: must end on the stock handler
    input:inhibitInput(true); input:inhibitInput(false)
    chk(rawget(input, "handleTouchEv") == Input.handleTouchEv or rawget(input, "handleTouchEv") == nil, "suspend: after inhibit/uninhibit, stock handler")
    input.handleTouchEv = nil   -- back to the class method
    run_for(300)

    -- 12. input inhibited mid-session, stop while inhibited, then uninhibit
    chk(start_tablet(), "start for inhibit-mid-session")
    input:inhibitInput(true)
    chk(rawget(input, "_abs_ev_handler") ~= nil and rawget(input, "_abs_ev_handler") ~= Input.handleTouchEv, "inhibit: our wrapper is held aside")
    T.stop("close")
    chk(rawget(input, "_abs_ev_handler") == Input.handleTouchEv, "stop while inhibited: stock handler held aside (not nil)")
    input:inhibitInput(false)
    orig_calls = 0
    input:handleTouchEv(syn())
    chk(orig_calls == 1 and rawget(input, "_abs_ev_handler") == nil, "uninhibit after stop: stock handler active")
    input.handleTouchEv = nil   -- back to the class method
    run_for(300)

    -- 13. inhibited at start: install into _abs_ev_handler, active after uninhibit
    input:inhibitInput(true)
    chk(start_tablet(), "start while inhibited")
    chk(rawget(input, "_abs_ev_handler") ~= Input.handleTouchEv, "inhibited start: wrapper installed where KOReader holds the handler")
    input:inhibitInput(false)
    n0 = S.frames_sent
    feed(down(0, 1000, 1200)); feed(up(0))
    chk(S.frames_sent - n0 == 2, "inhibited start: stroke forwarded after uninhibit")
    inst_fm:onCloseWidget()   -- the OTHER UI instance closes: shared state, so it stops
    chk(not S.active and handler_is_stock(), "other UI instance closing stops tablet mode (module-level state)")
    run_for(300)

    -- 14. someone wraps on top of us; after stop our wrapper is a pass-through
    chk(start_tablet(), "start for wrap-on-top")
    local ours = input.handleTouchEv
    local top_calls = 0
    input.handleTouchEv = function(this, e) top_calls = top_calls + 1; return ours(this, e) end
    local theirs = input.handleTouchEv
    T.stop("close")
    orig_calls = 0
    input:handleTouchEv(syn())
    chk(rawget(input, "handleTouchEv") == theirs and orig_calls == 1, "wrapped on top: left in place, ours passes through")
    input.handleTouchEv = nil
    run_for(300)

    -- 15. re-dofile of main.lua shares the session state
    local Plugin2 = dofile(plugin_file)
    chk(Plugin2._test.S == S, "re-loaded module shares the session state")

    -- 16. stroke at the panel maximum, then stop with the finger down (pen-up sent before close)
    chk(start_tablet(), "start for max/stop-while-down")
    feed(down(0, 1235, 1647)); feed(move(0, 1230, 1640))
    T.stop("close")
    run_for(300)
    chk(S.fd == nil and not S.down, "stop with finger down: pen-up sent, fd closed")

    -- 17. SIGPIPE check (every start above used the real /proc/self/status)
    local real_status = CFG.proc_status
    local function status_file(name, body)
        local p = W .. "/" .. name
        local f = assert(io.open(p, "w")); f:write(body); f:close()
        return p
    end
    local hdr = "Name:\tluajit\nState:\tR (running)\nSigPnd:\t0000000000000000\nSigBlk:\t0000000000000000\n"
    local tail = "SigCgt:\t0000000000000000\nCapInh:\t0000000000000000\n"
    local cases = {
        { "all bits set (2^64 if parsed whole)", status_file("st_all", hdr .. "SigIgn:\tffffffffffffffff\n" .. tail), true },
        { "device value 0x1004", status_file("st_dev", hdr .. "SigIgn:\t0000000000001004\n" .. tail), true },
        { "all but SIGPIPE", status_file("st_nopipe", hdr .. "SigIgn:\tffffffffffffefff\n" .. tail), false },
        { "nothing ignored", status_file("st_zero", hdr .. "SigIgn:\t0000000000000000\n" .. tail), false },
        { "no SigIgn line", status_file("st_noline", hdr .. tail), false },
        { "SigIgn not hex", status_file("st_bad", hdr .. "SigIgn:\tzz\n" .. tail), false },
        { "missing file", W .. "/st_missing", false },
    }
    for _, c in ipairs(cases) do
        CFG.proc_status = c[2]
        local nmsg = #UI.messages
        local rr = restore_runs()
        local started = start_tablet()
        run_for(5)
        if c[3] then
            chk(started and S.fd ~= nil, "SIGPIPE check, " .. c[1] .. ": started")
            T.stop("close"); run_for(300)
        else
            local m = UI.messages[#UI.messages] or ""
            chk(not started and S.fd == nil and handler_is_stock() and #UI.messages == nmsg + 1
                and m:find("SIGPIPE", 1, true) ~= nil and restore_runs() == rr,
                "SIGPIPE check, " .. c[1] .. ": refused, message, no restore")
        end
    end
    CFG.proc_status = real_status

    -- 18. first contact after start without X/Y: seeded from KOReader's ev_slots[0]
    input.ev_slots = { [0] = { slot = 0, x = 530, y = 730, id = -1 } }
    reset_calls = 0
    chk(start_tablet(), "start for ev_slots seeding")
    chk(reset_calls >= 1 and input.ev_slots[0].x == nil, "seeding: resetState() wiped KOReader's ev_slots after start")
    n0 = S.frames_sent
    tid_counter = tid_counter + 1
    feed({ ev(EV_ABS, TID, tid_counter), ev(EV_ABS, PRESS, 40), syn() })   -- no X, no Y
    chk(S.down and S.last_x == 530 and S.last_y == 730 and S.frames_sent - n0 == 1, "seeding: contact without X/Y sent at (530,730)")
    feed(up(0))
    T.stop("close"); run_for(300)
    -- nil-guarded: no ev_slots / no x -> no seed, nothing sent for a contact without X/Y
    for _, evs in ipairs({ false, { [0] = { slot = 0 } } }) do
        input.ev_slots = evs or nil
        chk(start_tablet(), "start without seed (" .. (evs and "slot without x/y" or "ev_slots nil") .. ")")
        n0 = S.frames_sent
        tid_counter = tid_counter + 1
        feed({ ev(EV_ABS, TID, tid_counter), syn() })
        chk(S.active and not S.down and S.frames_sent == n0, "no seed: contact without X/Y not sent, no error")
        feed(up(0))
        T.stop("close"); run_for(300)
    end

    -- 19. a late close of an OLD screen must not stop a newer session
    chk(start_tablet(), "start session A")
    local wA = S.widget
    T.stop("close"); run_for(300)
    chk(#UI.stack == 0, "session A: screen closed by stop()")
    chk(start_tablet(), "start session B")
    local wB = S.widget
    chk(wB ~= nil and wB ~= wA, "session B has its own screen")
    wA:onCloseWidget()   -- deferred/duplicate close of A's screen
    chk(S.active and S.widget == wB and handler_is_stock() == false, "old screen's onCloseWidget: session B still active")
    UI:close(wB)         -- B's own screen closed from outside
    chk(not S.active and S.widget == nil and handler_is_stock() and S.fd == nil, "own screen closed: session B stopped")
    run_for(300)
    chk(#UI.stack == 0, "session B: nothing left on the stack")
end

if SCEN == "modes" then
    -- reader: kusbtab --selftest --tap-click (the shell script checks its output)
    chk(start_tablet("mousepad"), "modes: Start: Mousepad -> active")
    chk(S.mode == "mousepad" and screen_title() == "USB tablet: Mousepad mode", "modes: screen says Mousepad (" .. tostring(screen_title()) .. ")")
    chk(S.frames_sent == 0, "modes: the control frame is not counted as a touch frame")
    feed(down(0, 300, 300)); run_for(60); feed(up(0)); run_for(150)                   -- tap
    feed(down(0, 600, 600))                                                           -- slide
    for i = 1, 10 do feed(move(0, 600 + 20 * i, 600)); run_for(20) end
    feed(up(0)); run_for(300)
    T.stop("close"); run_for(400)
    chk(start_tablet("tablet"), "modes: Start: Tablet -> active")
    chk(S.mode == "tablet" and screen_title() == "USB tablet: Tablet mode", "modes: screen says Tablet (" .. tostring(screen_title()) .. ")")
    feed(down(0, 900, 900)); run_for(60); feed(up(0)); run_for(150)                   -- tap
    T.stop("close"); run_for(400)
    -- round 10: Pen
    chk(start_tablet("pen"), "modes: Start: Pen -> active")
    chk(S.mode == "pen" and screen_title() == "USB tablet: Pen mode", "modes: screen says Pen (" .. tostring(screen_title()) .. ")")
    local body = (function() local ok, t = pcall(function() return S.widget[1][1][2][1][3].text end); return ok and t or "" end)()
    chk(body:find("pen", 1, true) ~= nil and body:find("Tap = click", 1, true) == nil,
        "modes: Pen screen text explains the pen (no 'Tap = click')")
    feed(down(0, 400, 500)); run_for(30)                                              -- stroke
    for i = 1, 5 do feed(move(0, 400 + 30 * i, 500 + 10 * i)); run_for(20) end
    feed(up(0)); run_for(100)
    feed(down(0, 700, 800)); run_for(60); feed(up(0)); run_for(100)                   -- quick tap
    feed(down(0, 1000, 1200)); run_for(100)                                           -- stop while down
    T.stop("close"); run_for(400)
    T.start(); run_for(5)
    chk(S.active and S.mode == "mousepad", "modes: start() without a mode -> Mousepad")
    T.stop("close"); run_for(300)
    T.start("bogus"); run_for(5)
    chk(S.active and S.mode == "mousepad", "modes: unknown mode -> Mousepad")
    T.stop("close"); run_for(300)
end

if SCEN == "gone" then
    chk(start_tablet(), "gone: started while helper runs")
    feed(down(0, 50, 1500))
    -- the shell script's kusbtab ends after a few seconds; keepalive keeps writing
    local t0 = mono_s()
    while S.active and mono_s() - t0 < 8 do run_for(50) end
    chk(not S.active, "helper exits mid-stroke: tablet mode stopped by itself")
    chk(handler_is_stock() and S.fd == nil and ka_tasks() == 0, "helper gone: handler restored, fd closed, keepalive gone")
    run_for(50)
    chk(UI.messages[#UI.messages] and UI.messages[#UI.messages]:find("gone"), "helper gone: message 'helper ... is gone'")
    run_for(300)
    chk(restore_runs() == 1, "helper gone: restore.sh started")
end

if SCEN == "refuse" then
    -- the script prepares the path before each call
    local what = arg[4]
    local ok = start_tablet()
    run_for(5)
    local msg = UI.messages[#UI.messages] or ""
    chk(not ok and S.fd == nil and handler_is_stock() and #UI.stack == 0, "refuse(" .. what .. "): not started")
    -- round 10: no running helper means one-tap setup, refused here (no helper/ folder)
    local expect = ({ nofifo = "helper files are missing", noreader = "helper files are missing",
                      regular = "not a FIFO", symlink = "not a FIFO" })[what]
    chk(msg:find(expect, 1, true) ~= nil, "refuse(" .. what .. "): message: " .. msg)
    chk(restore_runs() == 0, "refuse(" .. what .. "): restore.sh not run")
end

if SCEN == "eagain" then
    -- a reader that never reads: the FIFO fills (64 KB = 819 frames)
    chk(start_tablet(), "eagain: started")
    feed(down(0, 10, 300))
    local t0 = mono_s()
    for i = 1, 3000 do feed(move(0, 10 + (i % 2), 300)) end
    local dt = mono_s() - t0
    chk(S.active, "eagain: still active after 3000 frames into a full FIFO")
    chk(S.frames_dropped > 0 and S.frames_sent < 3000, "eagain: frames dropped " .. S.frames_dropped .. ", written " .. S.frames_sent)
    chk(dt < 2, string.format("eagain: never blocked (%.2f s for 3000 frames)", dt))
    feed(up(0))
    T.stop("close")
end

if SCEN == "charge" then
    -- reader: a native kusbtab --selftest copied as "kusbtab" (comm), its pid
    -- in W/kusbtab.pid; W/restore_c.sh carries the round-9 marker and only
    -- records its first argument. A fake sysfs below W/sys.
    CFG.restore = W .. "/restore_c.sh"
    CFG.charge_check_s = 3600            -- ticks are driven by hand below
    local PS = W .. "/sys/sys/class/power_supply/"
    local SW = PS .. "bd71827_bat/charging"
    CFG.charge_marker_tmp = W .. "/kusbtab.charge_paused"
    CFG.deadman_pidfile = W .. "/kusbtab.deadman.pid"    -- the shell starts a fake timer
    local raw_open = io.open
    local function put(p, v)
        os.execute("mkdir -p '" .. p:match("^(.*)/[^/]*$") .. "'")
        local f = assert(raw_open(p, "w")); f:write(v .. "\n"); f:close()
    end
    -- get(SW) returns the raw file = CHG_EN as last written
    local function get(p) local f = raw_open(p); if not f then return nil end
        local s = f:read("*a"); f:close(); return (s:gsub("%s+$", "")) end
    local function exists(p) local f = raw_open(p); if f then f:close() end; return f ~= nil end
    -- The driver shows "charging" as (DCIN detect && CHG_EN): the plugin's
    -- READS of the switch see ac/online AND the raw file; writes set CHG_EN.
    io.open = function(p, m)
        if p == SW and (m == nil or m == "r") then
            local en = get(SW)
            if en == nil then return nil end
            local t = io.tmpfile()
            t:write((get(PS .. "bd71827_ac/online") == "1" and en == "1") and "1\n" or "0\n")
            t:seek("set")
            return t
        end
        return raw_open(p, m)
    end
    local tmarker = CFG.charge_marker_tmp
    local function cap(v) put(PS .. "bd71827_bat/capacity", tostring(v)) end
    local function sys(pct, ac, qi, sw, udc)
        cap(pct); put(PS .. "bd71827_ac/online", ac); put(PS .. "Wireless/online", qi)
        if sw then put(SW, sw) end
        put(W .. "/sys/sys/class/udc/11211000.usb/state", udc or "configured")
    end
    local tick = T.chargeTick
    local marker = CFG.charge_marker
    local function feeds()
        local f = io.open(W .. "/restore.marker"); if not f then return 0 end
        local n = 0; for l in f:lines() do if l:find("^ran %-%-feed%-deadman") then n = n + 1 end end
        f:close(); return n
    end

    -- 1. the hysteresis itself (pure)
    local want = T.chargeWant
    chk(want(false, 79, true, false, true) == false, "want: 79 % on USB: charge")
    chk(want(false, 80, true, false, true) == true, "want: 80 % on USB: pause")
    chk(want(false, 95, false, false, true) == false, "want: 95 % but not USB: never pause")
    chk(want(true, 60, false, false, true) == true, "want: paused, 60 %, charger flag gone: stay paused")
    chk(want(true, 41, true, false, true) == true, "want: paused at 41 %: stay paused")
    chk(want(true, 40, true, false, true) == false, "want: paused at 40 %: resume")
    chk(want(false, 90, true, true, true) == false and want(true, 90, true, true, true) == false, "want: Qi online: never paused")
    chk(want(true, 90, true, false, false) == false and want(false, 90, true, false, false) == false, "want: limit off: never paused")
    chk(want(true, nil, true, false, true) == false, "want: capacity unreadable: charge")

    -- 2. menu toggle, default ON
    local item = menu_items.usb_tablet.sub_item_table[4]
    chk(item and item.text == "Charge limit: 80–40 % (USB)" and type(item.help_text) == "string"
        and item.help_text:find("80 %", 1, true) and item.help_text:find("40 %", 1, true),
        "menu: short charge-limit label (round 10), details in help_text: " .. tostring(item and item.text))
    do  -- every label fits one TouchMenu line (the old 53-char one was cut off)
        local longest = 0
        for _, it in ipairs(menu_items.usb_tablet.sub_item_table) do
            local t = it.text or (it.text_func and it.text_func()) or ""
            local n = select(2, t:gsub("[^\128-\191]", ""))   -- UTF-8 characters
            if n > longest then longest = n end
        end
        chk(longest <= 28, "menu: every submenu label <= 28 characters (longest " .. longest .. ")")
    end
    chk(item and item.checked_func() == true and item.keep_menu_open == true, "menu: charge limit item, ON by default")
    item.callback()
    chk(item.checked_func() == false and G_reader_settings.data.usbtablet_charge_limit == false, "menu: toggled OFF, saved")
    item.callback()
    chk(item.checked_func() == true and G_reader_settings.data.usbtablet_charge_limit == true, "menu: toggled ON again")
    local sp = menu_items.usb_tablet.sub_item_table[5]
    chk(sp and sp.text_func() == "Mousepad speed: 1x" and sp.sub_item_table[2].checked_func(), "menu: mouse speed 1x by default")
    sp.sub_item_table[4].callback()
    chk(G_reader_settings.data.usbtablet_mouse_speed == 200 and sp.sub_item_table[4].checked_func(), "menu: speed 2x saved")
    chk(sp.text_func() == "Mousepad speed: 2x", "menu: label shows 2x")
    sp.sub_item_table[2].callback()

    local function body_text()
        local ok, t = pcall(function() return S.widget[1][1][2][1][3].text end)
        return ok and t or ""
    end
    -- 2b. old (marker-less) restore.sh: the screen says the limit is inactive
    sys(85, "1", "0", "1")
    CFG.restore = W .. "/restore.sh"
    chk(start_tablet("mousepad"), "charge: session with an old restore.sh started")
    chk(body_text():find("Charge limit inactive", 1, true) ~= nil and get(SW) == "1" and not S.chg_paused,
        "old restore.sh: screen says 'Charge limit inactive', 85 % not paused")
    T.stop("close"); run_for(1200)
    CFG.restore = W .. "/restore_c.sh"

    -- 3. a session on USB
    sys(79, "1", "0", "1")
    chk(start_tablet("mousepad"), "charge: session started")
    local body = body_text()
    chk(body:find("Charge limit on", 1, true) ~= nil and body:find("80", 1, true) ~= nil, "screen: static charge-limit line")
    chk(get(SW) == "1" and not S.chg_paused and not exists(marker), "79 %: charging stays on (start check ran)")
    run_for(400)
    chk(S.feeds == 1 and feeds() == 1, "UDC configured + kusbtab running: dead-man fed once at start (" .. feeds() .. ")")
    cap(80); tick()
    chk(get(SW) == "0" and S.chg_paused and exists(marker) and exists(tmarker), "80 %: charging paused, both markers written")
    tick(); run_for(300)
    chk(S.feeds == 1 and feeds() == 1, "dead-man: not fed again within 240 s")
    put(PS .. "bd71827_ac/online", "0"); cap(60); tick()
    chk(get(SW) == "0" and S.chg_paused, "60 %, charger flag 0 while paused: stays paused (no flapping)")
    put(SW, "1"); tick()
    chk(get(SW) == "1" and S.chg_paused, "CHG_EN set to 1 by something else, no charger: switch reads 0, nothing to re-assert")
    put(PS .. "bd71827_ac/online", "1"); tick()
    chk(get(SW) == "0" and S.chg_paused, "charger back, switch reads 1: 0 written again")
    cap(41); tick()
    chk(get(SW) == "0", "41 %: still paused")
    cap(40); tick()
    chk(get(SW) == "1" and not S.chg_paused and not exists(marker) and not exists(tmarker), "40 %: charging on, both markers removed")
    put(SW, "0"); tick()
    chk(get(SW) == "0" and not S.chg_paused, "40 %, not paused by us, CHG_EN 0 (thermal): left alone")
    put(SW, "1")
    cap(70); tick()
    chk(get(SW) == "1" and not S.chg_paused, "70 % after the resume: keeps charging (hysteresis)")
    -- Qi
    cap(85); put(PS .. "Wireless/online", "1"); tick()
    chk(get(SW) == "1" and not S.chg_paused, "Qi online at 85 %: not paused")
    put(PS .. "Wireless/online", ""); tick()
    chk(get(SW) == "1", "Qi flag unreadable/empty: counts as maybe Qi, not paused")
    put(PS .. "Wireless/online", "0"); tick()
    chk(get(SW) == "0" and S.chg_paused, "Qi off, 85 % on USB: paused")
    put(PS .. "Wireless/online", "1"); tick()
    chk(get(SW) == "1" and not S.chg_paused, "Qi appears while paused: charging on")
    put(PS .. "Wireless/online", "0")
    -- limit off while paused
    tick(); chk(get(SW) == "0", "paused again")
    G_reader_settings.data.usbtablet_charge_limit = false; tick()
    chk(get(SW) == "1" and not S.chg_paused, "limit switched off: charging on")
    put(SW, "0"); tick()
    chk(get(SW) == "0", "limit off: a 0 that is not ours is left alone")
    put(SW, "1"); G_reader_settings.data.usbtablet_charge_limit = nil
    -- gates
    CFG.restore = W .. "/restore.sh"   -- old restore.sh (no marker)
    tick()
    chk(get(SW) == "1" and not S.chg_paused, "restore.sh without the round-9 marker: never paused")
    CFG.restore = W .. "/restore_c.sh"
    local pidtext = get(CFG.pidfile)
    put(CFG.pidfile, tostring(1))       -- pid 1 is not kusbtab
    tick()
    chk(get(SW) == "1" and S.active, "pid file names a non-kusbtab: not paused (session goes on)")
    put(CFG.pidfile, pidtext)
    os.execute("mkdir '" .. CFG.restore_lock .. "'")
    tick()
    chk(get(SW) == "1", "restore lock present: not paused")
    os.execute("rmdir '" .. CFG.restore_lock .. "'")
    os.remove(SW); tick()
    chk(not exists(SW) and not S.chg_paused, "no switch file: nothing paused, no file created")
    put(SW, "1")
    os.rename(CFG.deadman_pidfile, CFG.deadman_pidfile .. ".x"); tick()
    chk(get(SW) == "1" and not S.chg_paused, "no live dead-man timer: not paused")
    os.rename(CFG.deadman_pidfile .. ".x", CFG.deadman_pidfile)
    CFG.charge_marker_tmp = W .. "/no/such/dir/kusbtab.charge_paused"; tick()
    chk(get(SW) == "1" and not S.chg_paused and not exists(marker), "a marker cannot be written: no 0 written")
    CFG.charge_marker_tmp = tmarker
    -- race: the helper goes away between the check and the write of 0
    local real_open = io.open
    io.open = function(p, m)
        if p == SW and m == "w" then os.rename(CFG.pidfile, CFG.pidfile .. ".x") end
        return real_open(p, m)
    end
    tick()
    io.open = real_open
    os.rename(CFG.pidfile .. ".x", CFG.pidfile)
    chk(get(SW) == "1" and not S.chg_paused and not exists(marker), "helper gone right after the write of 0: 1 written back")
    -- feeding stops when the bus is not configured
    S.last_feed = nil; put(W .. "/sys/sys/class/udc/11211000.usb/state", "suspended")
    local f0 = S.feeds; tick(); run_for(300)
    chk(S.feeds == f0, "UDC 'suspended': dead-man not fed")
    put(W .. "/sys/sys/class/udc/11211000.usb/state", "configured")
    S.last_feed = nil; tick(); run_for(300)
    chk(S.feeds == f0 + 1, "UDC 'configured' again: fed")
    T.stop("close"); run_for(300)

    -- 4. every way out of a paused session switches charging back on
    local exits = {
        { "EXIT strip", function() feed(down(0, 600, 50)); feed(up(0)) end },
        { "suspend", function() UI:broadcast("Suspend") end },
        { "plugin onSuspend", function() inst_reader:onSuspend() end },
        { "KOReader exit", function() inst_fm:onExit() end },
        { "close", function() inst_reader:onCloseWidget() end },
        { "restart", function() inst_reader:onRestart() end },
        { "power off", function() inst_reader:onPowerOff() end },
        { "screen closed", function() UI:close(S.widget) end },
        { "Lua error in the touch handler", function() feed({ ev(EV_ABS, TID, nil) }) end },
        { "Lua error in the charge check", function() put(PS .. "bd71827_bat/capacity", "85")
            CFG.pidfile = nil; tick(); CFG.pidfile = W .. "/kusbtab.pid" end },
        { "helper gone (FIFO removed; seen by the minute check)", function()
            os.rename(CFG.fifo, CFG.fifo .. ".x"); tick(); os.rename(CFG.fifo .. ".x", CFG.fifo) end },
    }
    sys(85, "1", "0", "1")
    for _, e in ipairs(exits) do
        local rr0 = restore_runs()
        if start_tablet() then
            chk(get(SW) == "0" and S.chg_paused and exists(marker), e[1] .. ": paused at 85 % by the start check")
            e[2]()
            run_for(300)
            chk(not S.active, e[1] .. ": session stopped")
            chk(get(SW) == "1" and not exists(marker) and not S.chg_paused, e[1] .. ": charging back on, marker gone")
            chk(restore_runs() > rr0, e[1] .. ": restore.sh started")
        else
            chk(false, e[1] .. ": could not start")
        end
        put(SW, "1")
        run_for(1200)   -- let kusbtab reopen the FIFO
    end

    -- 4b. writing 1 fails at stop: markers kept for the retries
    chk(start_tablet() and get(SW) == "0" and S.chg_paused, "4b: paused session")
    local ro = io.open
    io.open = function(p, m) if p == SW and m == "w" then return nil end return ro(p, m) end
    T.stop("close")
    io.open = ro
    run_for(1200)
    chk(get(SW) == "0" and exists(marker) and exists(tmarker), "write of 1 failed at stop: both markers kept")

    -- 5. crash recovery at the next plugin start (markers from 4b)
    Plugin:new{ ui = fake_ui }
    chk(get(SW) == "1" and not exists(marker) and not exists(tmarker), "next start after a crash: our markers -> charging on, markers removed")
    put(SW, "0"); put(tmarker, "1")
    Plugin:new{ ui = fake_ui }
    chk(get(SW) == "1" and not exists(tmarker), "next start, only the /tmp marker: charging on")
    put(SW, "0")
    Plugin:new{ ui = fake_ui }
    chk(get(SW) == "0", "next start, no marker: a 0 that is not ours is left alone")
    put(SW, "1")
    io.open = raw_open
end

-- round 10: one-tap start. The shell script makes W/plug_helper (fake
-- setup.sh/restore.sh that log to W/calls.log, kusbtab = the native build,
-- helper.sha256) and a fake sysfs; OT_* env vars steer the fake setup.sh.
if SCEN == "onetap" then
    local case = arg[4]
    -- OT_REL: a relative helper dir, as KOReader dofile()s plugins by a relative path (cwd = W)
    CFG.helper_dir = os.getenv("OT_REL") and "plug_helper" or (W .. "/plug_helper")
    CFG.input_prefix = W .. "/fakeinput/"
    CFG.stage_timeout_s = tonumber(os.getenv("OT_TIMEOUT") or "") or CFG.stage_timeout_s
    CFG.cancel_wait_s = 20
    local function calls()
        local t = {}
        local f = io.open(W .. "/calls.log")
        if f then for l in f:lines() do t[#t + 1] = l end f:close() end
        return t
    end
    local function has(pat) for _, l in ipairs(calls()) do if l:find(pat) then return true end end return false end
    local function wait(cond, s)
        local t0 = mono_s()
        while not cond() and mono_s() - t0 < s do run_for(100) end
        return cond()
    end
    local function lastmsg() run_for(5); return UI.messages[#UI.messages] or "" end
    -- KOReader-like leaked fds: a fake input device and a control file (no O_CLOEXEC)
    local lk = C.open(W .. "/fakeinput/event1", 0)
    local ctl = C.open(W .. "/notinput", 0)
    assert(lk >= 0 and ctl >= 0)
    local nmsg = #UI.messages

    if case == "ok" then
        local started = start_tablet("pen")
        chk(not started and S.setup ~= nil and S.setup.screen ~= nil, "onetap ok: no helper -> setup started, progress screen shown")
        menu_items.usb_tablet.sub_item_table[2].callback(); run_for(10)
        chk(S.setup and S.setup.mode == "pen", "onetap ok: a second tap during setup is ignored")
        chk(wait(function() return S.active end, 60), "onetap ok: session active after all stages")
        chk(S.mode == "pen" and S.setup == nil, "onetap ok: Pen session, setup finished")
        local body = (pcall(function() return S.widget[1][1][2][1][3].text end)) and S.widget[1][1][2][1][3].text or ""
        chk(body:find("plug the USB cable", 1, true) ~= nil, "onetap ok: screen says to plug in the cable now")
        chk(os.execute("cmp -s " .. W .. "/kusbtab " .. W .. "/plug_helper/kusbtab") == 0 or
            os.execute("cmp -s " .. W .. "/kusbtab " .. W .. "/plug_helper/kusbtab") == true, "onetap ok: kusbtab copied to tmp")
        -- the PC never configured the gadget; the dead-man's restore ends the helper
        os.execute("sh " .. W .. "/restore.sh koplugin-deadman")
        T.chargeTick()
        chk(not S.active and lastmsg():find("never connected", 1, true) ~= nil, "onetap ok: dead-man fired before plug-in: 'the PC never connected': " .. lastmsg())
    elseif case == "fail" then
        start_tablet("mousepad")
        chk(wait(function() return S.setup == nil end, 60), "onetap fail(" .. tostring(os.getenv("OT_FAIL")) .. "): setup ended")
        local m = lastmsg()
        chk(not S.active and S.fd == nil and handler_is_stock(), "onetap fail: no session")
        local want = os.getenv("OT_WANT") or "fake failure"
        chk(m:find(want, 1, true) ~= nil, "onetap fail: message has '" .. want .. "': " .. m)
        if os.getenv("OT_NORESTORE") then
            chk(not has("^restore"), "onetap fail: nothing to restore (no restore.sh was put in place)")
        else
            chk(wait(function() return has("^restore koplugin$") end, 10), "onetap fail: restore.sh ran")
        end
    elseif case == "cable" then
        local started = start_tablet("tablet")
        chk(not started and S.setup == nil, "onetap cable: nothing started")
        chk(lastmsg():find("Unplug the cable, then tap again", 1, true) ~= nil, "onetap cable: message: " .. lastmsg())
        run_for(300)
        chk(#calls() == 0 and io.open(W .. "/setup.sh") == nil, "onetap cable: no stage run, nothing copied")
    elseif case == "cancel" or case == "suspend" then
        start_tablet("tablet")
        chk(wait(function() return has("^setup configfs$") end, 30), "onetap " .. case .. ": configfs stage running")
        if case == "cancel" then S.setup.screen:onTapCancel() else inst_reader:onSuspend() end
        chk(S.setup == nil and not S.active, "onetap " .. case .. ": setup ended at once")
        if case == "cancel" then
            chk(lastmsg():find("cancelled", 1, true) ~= nil, "onetap cancel: message: " .. lastmsg())
        end
        chk(wait(function() return has("^restore koplugin%-cancel$") end, 25), "onetap " .. case .. ": restore.sh ran")
    elseif case == "timeout" then
        start_tablet("tablet")
        chk(wait(function() return S.setup == nil end, 30), "onetap timeout: setup ended")
        chk(lastmsg():find("did not finish", 1, true) ~= nil, "onetap timeout: message: " .. lastmsg())
        chk(wait(function() return has("^restore koplugin%-cancel$") end, 15), "onetap timeout: restore.sh ran")
    elseif case == "recancel" then
        -- cancel, then Start again at once: the new run must wait for the
        -- old waiter (and its restore) before anything of its own
        start_tablet("tablet")
        chk(wait(function() return has("^setup configfs$") end, 30), "onetap recancel: configfs stage running")
        S.setup.screen:onTapCancel()
        chk(S.setup == nil, "onetap recancel: cancelled")
        start_tablet("pen")
        chk(S.setup ~= nil, "onetap recancel: second Start right away begins a new setup")
        chk(S.setup.steps[2] and S.setup.steps[2].label:find("clearing", 1, true) ~= nil,
            "onetap recancel: the new run is 'dirty' (cancel still running): clearing step first")
        chk(wait(function() return S.active end, 90), "onetap recancel: second setup finished, session active")
        T.stop("close")
    elseif case == "stalecancel" then
        -- a cancel dir left by a waiter that died (its pid is not a cancel waiter)
        start_tablet("mousepad")
        chk(wait(function() return S.active end, 60), "onetap stale cancel dir: not blocked, session active")
        T.stop("close")
    elseif case == "clock" then
        -- the wall clock jumps a day forward during a stage: no timeout
        start_tablet("tablet")
        chk(wait(function() return has("^setup configfs$") end, 30), "onetap clock: configfs stage running")
        local real_time = os.time
        os.time = function(...) return real_time(...) + 86400 end
        chk(wait(function() return S.active end, 60), "onetap clock: a clock jump does not time a stage out")
        os.time = real_time
        T.stop("close")
    elseif case == "running" then
        chk(start_tablet("tablet") and S.setup == nil, "onetap running: helper already runs -> session at once")
        T.stop("close")
    elseif case == "dirty" then
        start_tablet("mousepad")
        chk(wait(function() return S.active end, 60), "onetap dirty: session active")
        T.stop("close")
    end
    C.close(lk); C.close(ctl)
    run_for(300)
    chk(#UI.messages >= nmsg, "onetap " .. case .. ": done")
end

print(string.format("LUA RESULT %s: %d passed, %d failed", SCEN, P, F))
os.exit(F == 0 and 0 or 1)
