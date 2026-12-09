--[[
PC test harness for usbtablet.koplugin (run under luajit in WSL by
tests/usbtablet_test.sh). Stubs the KOReader modules the plugin uses and
drives the plugin with raw KOReader-style events {type, code, value, time}.
The FIFO is real; the reader is the native kusbtab --selftest --touch-src
(started by the shell script), whose printed coordinates the script checks.

usage: luajit usbtablet_test.lua PLUGIN_DIR WORKDIR SCENARIO
  SCENARIO = main | modes | gone | refuse | eagain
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
    }
end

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
                     "ui/widget/verticalspan" }) do
    package.preload[m] = function() return class() end
end
package.preload["ui/widget/infomessage"] = function()
    local c = class()
    local new = c.new
    function c:new(o) table.insert(UI.messages, o.text); o.is_info = true; return new(self, o) end
    return c
end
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
    local n = 0; for _ in f:lines() do n = n + 1 end; f:close(); return n
end
-- round 8: the menu entry is a submenu: [1] Start: Mousepad, [2] Start: Tablet
local function start_tablet(mode)
    menu_items.usb_tablet.sub_item_table[mode == "tablet" and 2 or 1].callback()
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
    chk(type(sub) == "table" and #sub == 2 and sub[1].text == "Start: Mousepad" and sub[2].text == "Start: Tablet"
        and type(sub[1].callback) == "function" and type(sub[2].callback) == "function" and sub[1].checked_func == nil,
        "submenu: Start: Mousepad, Start: Tablet")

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
    local expect = ({ nofifo = "helper not running", noreader = "helper not running",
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

print(string.format("LUA RESULT %s: %d passed, %d failed", SCEN, P, F))
os.exit(F == 0 and 0 or 1)
