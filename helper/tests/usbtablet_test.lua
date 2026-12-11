--[[
PC test harness for usbtablet.koplugin (run under luajit in WSL by
tests/usbtablet_test.sh). Stubs the KOReader modules the plugin uses and
drives the plugin with raw KOReader-style events {type, code, value, time}.
The FIFO is real; the reader is the native kusbtab --selftest --touch-src
(started by the shell script), whose printed coordinates the script checks.

usage: luajit usbtablet_test.lua PLUGIN_DIR WORKDIR SCENARIO
  SCENARIO = main | modes | ui | gone | refuse | eagain | session | onetap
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
-- KOReader's PluginShare (plain table). The plugin looks smartcharge up at use
-- time; the tests set package.loaded.pluginshare.smartcharge after loading it.
package.loaded["pluginshare"] = {}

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
local rot_calls = 0
local SCALE = 1.25     -- Screen:scaleBySize: the plugin must undo it (px are real pixels)
local Screen = {
    DEVICE_ROTATED_UPRIGHT = 0, DEVICE_ROTATED_CLOCKWISE = 1,
    DEVICE_ROTATED_UPSIDE_DOWN = 2, DEVICE_ROTATED_COUNTER_CLOCKWISE = 3,
}
function Screen:getRotationMode() return rotation end
function Screen:setRotationMode(m) rotation = m; rot_calls = rot_calls + 1 end
function Screen:getWidth() return rotation % 2 == 1 and 1648 or 1236 end
function Screen:getHeight() return rotation % 2 == 1 and 1236 or 1648 end
function Screen:scaleBySize(v) return math.floor(v * SCALE) end
local Dev = { input = input, screen = Screen, screen_saver_mode = false }
package.preload["device"] = function() return Dev end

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
UI.dirty = {}
function UI:setDirty(w, kind, region) table.insert(self.dirty, { w = w, kind = kind, region = region }) end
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
package.preload["ui/widget/container/inputcontainer"] = function() return WidgetContainer:extend{} end
-- TextWidget: measures like a font about 0.55 em wide, 1.4 em high
local TW = { made = 0, freed = 0, painted = {} }
package.preload["ui/widget/textwidget"] = function()
    local c = class()
    local new = c.new
    function c:new(o)
        TW.made = TW.made + 1
        o = new(self, o)
        local w = math.floor(#o.text * o.face.size * 0.55)
        if o.max_width and w > o.max_width then w = o.max_width; o.cut = true end
        o.size = { w = w, h = math.floor(o.face.size * 1.4) }
        return o
    end
    function c:getSize() return self.size end
    function c:free() TW.freed = TW.freed + 1 end
    function c:paintTo(bb, x, y) table.insert(TW.painted, { t = self.text, x = x, y = y, w = self.size.w, h = self.size.h, px = self.face.px, cut = self.cut }) end
    return c
end
package.preload["ui/widget/infomessage"] = function()
    local c = class()
    local new = c.new
    function c:new(o) table.insert(UI.messages, o.text); o.is_info = true; return new(self, o) end
    return c
end
package.preload["ui/gesturerange"] = function() return { new = function(_, o) return o end } end
package.preload["ffi/blitbuffer"] = function() return { COLOR_WHITE = 0, COLOR_LIGHT_GRAY = 1, COLOR_BLACK = 2, COLOR_DARK_GRAY = 3 } end
-- getFace scales by the DPI like KOReader's; .px = the real pixel size
package.preload["ui/font"] = function() return { getFace = function(_, name, size) return { name = name, size = Screen:scaleBySize(size), px = Screen:scaleBySize(size) } end } end
-- a blitbuffer that records what is painted
local function fakeBB()
    local bb = { ops = 0 }
    function bb:paintRect() self.ops = self.ops + 1 end
    function bb:paintRoundedRect() self.ops = self.ops + 1 end
    function bb:paintBorder() self.ops = self.ops + 1 end
    return bb
end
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
-- a fake sysfs below W/sys (battery, charger, UDC state)
CFG.sys = W .. "/sys"
CFG.pidfile = W .. "/kusbtab.pid"
CFG.restore_lock = W .. "/kusbtab.restore.lock"
CFG.charge_marker = W .. "/usbtablet.charge_paused"
-- one-tap start (round 10): no helper/ folder unless the onetap scenario makes one
CFG.helper_dir = W .. "/no_helper"
CFG.tmp = W
CFG.gadget_dir = W .. "/gadget"
CFG.exit_confirm_s = 0.4     -- EXIT: second tap within this (3 s on the Kindle)
CFG.session_poll_s = 0.2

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
-- round 11: the menu entry opens the start screen; sessions start from its
-- tiles (tested in "ui"); the scenarios start a mode directly
local function start_tablet(mode)
    T.start(mode)
    run_for(5)
    return S.active
end
local function lay_ids()
    local t = {}
    if S.lay then for _, e in ipairs(S.lay.els) do t[e.id] = e end end
    return t
end
-- the centre of a session element, as a raw panel position (inverse of
-- KOReader's rotation translation)
local function raw_of(sx, sy)
    if rotation == 1 then return sy, 1648 - sx end
    if rotation == 3 then return 1236 - sy, sx end
    if rotation == 2 then return 1236 - sx, 1648 - sy end
    return sx, sy
end
local function el_raw(id)
    local e = lay_ids()[id]
    assert(e, "no element " .. tostring(id))
    return raw_of(math.floor(e.x + e.w / 2), math.floor(e.y + e.h / 2))
end
local function handler_is_stock()
    local h = rawget(input, "handleTouchEv")
    return (h == nil or h == Input.handleTouchEv) and rawget(input, "_abs_ev_handler") == nil
end

-- ----------------------------------------------------------- scenarios ---
local function dirty_regions(from)
    local t = {}
    for i = from + 1, #UI.dirty do t[#t + 1] = UI.dirty[i] end
    return t
end
local function only_regions(from, ids)
    -- every refresh since `from` is a region equal to one of these elements' rectangles
    local want = {}
    for _, id in ipairs(ids) do local e = lay_ids()[id]; if e then want[#want + 1] = e end end
    local d = dirty_regions(from)
    if #d == 0 then return false end
    for _, r in ipairs(d) do
        local g = r.region
        if not g then return false end
        local ok = false
        for _, e in ipairs(want) do
            if g.x == e.x and g.y == e.y and g.w == e.w and g.h == e.h then ok = true end
        end
        if not ok then return false end
    end
    return true
end

if SCEN == "main" then
    chk(menu_items.usb_tablet ~= nil and menu_items.usb_tablet.text == "USB tablet", "menu entry 'USB tablet' registered")
    chk(menu_items.usb_tablet.sorting_hint == "tools", "menu entry at the root of the Tools tab (sorting_hint 'tools')")
    chk(type(menu_items.usb_tablet.callback) == "function" and menu_items.usb_tablet.sub_item_table == nil
        and menu_items.usb_tablet.checked_func == nil, "menu entry: one tap opens the start screen (no submenu, no checked_func)")

    -- Mouse & draw, portrait (rotation 0): the pad is y < 1398, raw = area coordinates
    chk(start_tablet("mousedraw"), "start: active")
    chk(rawget(input, "handleTouchEv") ~= nil and S.fd ~= nil and #UI.stack == 1, "start: wrapper installed, fd open, screen shown")
    chk(S.phase == "active" and rotation == 0 and S.area.w == 1236 and S.area.h == 1398, "helper already running: pad at once, portrait, area 1236 x 1398")
    local ids = lay_ids()
    chk(ids.draw and ids.left and ids.right_later and ids.exit and ids.hint and not ids.right_later.hit,
        "pad screen: DRAW, Left, Right (later, inactive), EXIT, hints")
    chk(reset_calls >= 1, "start: input:resetState() called")
    orig_calls = 0
    feed(down(0, 100, 300)); feed(move(0, 110, 310)); feed(move(0, 120, 320)); feed(up(0))
    chk(orig_calls == 0, "stroke: original handler never called while active")
    chk(S.frames_sent == 4, "stroke: 4 frames written (down, 2 moves, up): " .. tostring(S.frames_sent))
    chk(ka_tasks() == 0, "stroke: keepalive cancelled on lift")
    chk(UI.hook_calls >= 1, "stroke: AutoSuspend InputEvent hook fed (" .. UI.hook_calls .. ")")

    -- pressure-only frames: no new frame (position unchanged)
    feed(down(0, 200, 400))
    local n0 = S.frames_sent
    for i = 1, 3 do feed({ ev(EV_ABS, PRESS, 30 + i), ev(EV_ABS, MAJOR, 4), syn() }) end
    chk(S.frames_sent == n0, "pressure-only frames: nothing extra sent")
    feed(up(0))

    -- two fingers on the pad: the second is ignored, in either slot order
    n0 = S.frames_sent
    feed(down(0, 300, 500)); feed(down(1, 900, 900)); feed(move(1, 910, 910)); feed(up(1))
    feed(move(0, 305, 505)); feed(up(0))
    chk(S.frames_sent - n0 == 3, "two pad fingers: only the first is sent (3 frames): " .. (S.frames_sent - n0))
    n0 = S.frames_sent
    feed(down(1, 340, 540)); feed(down(0, 905, 905)); feed(move(0, 915, 915)); feed(move(1, 345, 545)); feed(up(0)); feed(up(1))
    chk(S.frames_sent - n0 == 3, "slot 1 lands first: slot 1 is the pad finger, slot 0 ignored (3 frames): " .. (S.frames_sent - n0))

    -- frame omitting ABS_MT_SLOT continues the last slot (kernel omits unchanged slot)
    feed({ ev(EV_ABS, SLOT, 0) })
    n0 = S.frames_sent
    feed(down(0, 320, 520)); feed({ ev(EV_ABS, X, 330), syn() }); feed(up(0))
    chk(S.frames_sent - n0 == 3, "frame without ABS_MT_SLOT applies to the current slot")

    -- keepalive: hold still 1.5 s
    feed(down(0, 400, 600))
    local k0 = S.frames_sent
    run_for(1500)
    local ka = S.frames_sent - k0
    chk(ka >= 15, "keepalive: " .. ka .. " repeats in 1.5 s (>= 15)")
    feed(up(0))
    run_for(100)
    chk(ka_tasks() == 0 and not S.ka_scheduled, "keepalive: stopped after lift")

    -- id replaced without -1 (lift and touch inside one frame): up then down
    feed(down(0, 450, 650))
    n0 = S.frames_sent
    tid_counter = tid_counter + 1
    feed({ ev(EV_ABS, TID, tid_counter), ev(EV_ABS, X, 460), ev(EV_ABS, Y, 660), syn() })
    chk(S.frames_sent - n0 == 2, "id replaced: up + down sent")
    feed(up(0))

    -- SYN_DROPPED mid-stroke lifts the finger; the contact resumes as a new stroke
    feed(down(0, 470, 670))
    feed({ ev(EV_ABS, X, 471), ev(EV_SYN, 3, 0), ev(EV_ABS, X, 999), syn() })
    chk(not S.down, "SYN_DROPPED: finger lifted")
    feed(move(0, 480, 680))
    chk(S.down, "after SYN_DROPPED: the pad contact starts a new stroke")
    feed(up(0))

    -- DRAW held with a second finger: frames carry ink; released: no ink
    local dx, dy = el_raw("draw")
    feed(down(1, dx, dy))
    chk(S.draw_slot == 1 and not S.down, "DRAW held: no pad frame by itself")
    feed(down(0, 500, 500)); feed(move(0, 520, 500))
    chk(S.down and S.ink_sent == true, "pad finger while DRAW is held: frames with ink")
    feed(up(1))
    chk(S.down and S.ink_sent == false, "DRAW released mid-stroke: a frame without ink at once (pad finger still down)")
    feed(move(0, 540, 500)); feed(up(0))
    chk(not S.ink_lock, "a long DRAW hold with a pad finger does not lock")
    -- pad finger first, then DRAW (other landing order)
    feed(down(0, 560, 560)); feed(down(1, dx, dy))
    chk(S.ink_sent == true, "pad first, then DRAW: ink on")
    feed(up(0)); feed(up(1))
    chk(not S.ink_lock and not S.down, "pad first: no lock, all up")

    -- quick tap on DRAW = lock; frames then carry ink; tap again = unlock
    local d0 = #UI.dirty
    feed(down(1, dx, dy)); feed(up(1))
    chk(S.ink_lock == true and lay_ids().draw.inv == true, "quick DRAW tap: locked, the button is black (DRAWING)")
    chk(only_regions(d0, { "draw", "hint" }), "lock: only the DRAW button and the hint are refreshed")
    feed(down(0, 600, 600)); feed(move(0, 610, 600))
    chk(S.ink_sent == true, "locked: a pad stroke draws (ink)")
    feed(down(1, dx, dy)); feed(move(0, 620, 600))
    chk(S.ink_sent == false, "locked + DRAW held: moves without ink")
    feed(up(1)); feed(move(0, 630, 600))
    chk(S.ink_sent == true and S.ink_lock, "DRAW let go (it was not a tap: pad finger down): ink again, still locked")
    feed(up(0))
    feed(down(1, dx, dy)); feed(up(1))
    chk(not S.ink_lock and not lay_ids().draw.inv, "quick DRAW tap again: unlocked")

    -- Left button = one click command; Right is inactive
    local lx, ly = el_raw("left")
    local c0 = S.cmds_sent
    feed(down(1, lx, ly)); feed(up(1))
    chk(S.cmds_sent == c0 + 1, "Left: one click command sent")
    feed(down(1, lx, ly)); feed(move(1, 100, 300)); feed(up(1))
    chk(S.cmds_sent == c0 + 1, "Left pressed, lifted outside: nothing")
    local rx, ry = el_raw("right_later")
    feed(down(1, rx, ry)); feed(up(1))
    chk(S.cmds_sent == c0 + 1 and S.active, "Right (later): nothing")

    -- EXIT needs two taps; a contact that starts on EXIT is never forwarded
    local ex, ey = el_raw("exit")
    n0 = S.frames_sent
    feed(down(0, ex, ey)); feed(move(0, 700, 800)); feed(up(0))
    chk(S.active and S.frames_sent == n0 and not S.exit_armed, "EXIT pressed, lifted outside: nothing sent, not armed")
    feed(down(0, 720, 900)); feed(move(0, ex, ey)); feed(up(0))
    chk(S.active and S.frames_sent - n0 == 3 and not S.exit_armed, "pad stroke ending on EXIT: forwarded (clamped to the pad), not armed")
    d0 = #UI.dirty
    feed(down(1, ex, ey)); feed(up(1))
    chk(S.active and S.exit_armed and lay_ids().exit.inv == true, "EXIT once: armed (SURE?), still active")
    chk(only_regions(d0, { "exit" }), "EXIT armed: only the EXIT button is refreshed")
    run_for(600)
    chk(S.active and not S.exit_armed, "EXIT not tapped again within the time: disarmed")
    -- second finger taps EXIT twice while slot 0 draws
    feed(down(0, 740, 1000))
    local r0 = restore_runs()
    feed(down(1, ex, ey)); feed(up(1))
    chk(S.active, "EXIT tap 1 while drawing: still active")
    feed(down(1, ex, ey)); feed(up(1))
    chk(not S.active, "EXIT tap 2 (second finger) while drawing: stopped")
    chk(handler_is_stock(), "EXIT: KOReader handler restored")
    chk(S.fd == nil and ka_tasks() == 0, "EXIT: fd closed, no keepalive task")
    orig_calls = 0
    feed(up(0))
    chk(orig_calls == 3, "after stop: events reach KOReader again (" .. orig_calls .. " of 3)")
    run_for(300)
    chk(#UI.stack == 1 and S.after ~= nil and UI.stack[1] == S.after, "EXIT: session screen closed, the after screen shown")
    chk(S.after and S.after.state == "unplug", "after screen: 'Unplug' (no cable reading = not out)")
    chk(restore_runs() == r0 + 1, "EXIT: restore.sh started once")
    UI:close(S.after); run_for(50)
    chk(S.after == nil and #UI.stack == 0, "after screen closed")

    -- EXIT twice with slot 0
    chk(start_tablet(), "restart tablet mode")
    feed(down(0, ex, ey)); feed(up(0)); feed(down(0, ex, ey)); feed(move(0, ex + 5, ey + 5))
    chk(S.active and S.frames_sent == 0, "EXIT contacts: not forwarded")
    feed(up(0))
    chk(not S.active and handler_is_stock(), "EXIT twice: stopped, handler restored")
    T.stop("suspend"); inst_reader:onSuspend(); inst_fm:onExit()
    run_for(300)
    chk(restore_runs() == r0 + 2, "stop is idempotent: restore ran once for this session (" .. restore_runs() - r0 .. " total)")
    if S.after then UI:close(S.after) end

    -- error injection: a broken event -> stop, handler restored
    chk(start_tablet(), "start for error injection")
    feed({ ev(EV_ABS, TID, nil) })
    chk(not S.active and handler_is_stock(), "Lua error in handler: stopped, handler restored")
    run_for(50)
    chk(UI.messages[#UI.messages] and UI.messages[#UI.messages]:find("error"), "Lua error: message shown")

    -- suspend while a finger is down (broadcast to the screen widget first)
    chk(start_tablet(), "start for suspend")
    feed(down(0, 800, 1000))
    chk(S.ka_scheduled, "suspend: keepalive running before")
    UI:broadcast("Suspend")
    chk(not S.active and handler_is_stock() and S.fd == nil, "suspend: stopped, handler restored, fd closed")
    chk(ka_tasks() == 0, "suspend: keepalive does not survive")
    input:inhibitInput(true); input:inhibitInput(false)
    chk(rawget(input, "handleTouchEv") == Input.handleTouchEv or rawget(input, "handleTouchEv") == nil, "suspend: after inhibit/uninhibit, stock handler")
    input.handleTouchEv = nil   -- back to the class method
    run_for(300)

    -- input inhibited mid-session, stop while inhibited, then uninhibit
    chk(start_tablet(), "start for inhibit-mid-session")
    input:inhibitInput(true)
    chk(rawget(input, "_abs_ev_handler") ~= nil and rawget(input, "_abs_ev_handler") ~= Input.handleTouchEv, "inhibit: our wrapper is held aside")
    T.stop("close")
    chk(rawget(input, "_abs_ev_handler") == Input.handleTouchEv, "stop while inhibited: stock handler held aside (not nil)")
    input:inhibitInput(false)
    orig_calls = 0
    input:handleTouchEv(syn())
    chk(orig_calls == 1 and rawget(input, "_abs_ev_handler") == nil, "uninhibit after stop: stock handler active")
    input.handleTouchEv = nil
    run_for(300)

    -- inhibited at start: install into _abs_ev_handler, active after uninhibit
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

    -- someone wraps on top of us; after stop our wrapper is a pass-through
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

    -- re-dofile of main.lua shares the session state
    local Plugin2 = dofile(plugin_file)
    chk(Plugin2._test.S == S, "re-loaded module shares the session state")

    -- the pad's corner, then stop with the finger down (lift sent before close)
    chk(start_tablet(), "start for max/stop-while-down")
    feed(down(0, 1235, 1397)); feed(move(0, 1230, 1390))
    T.stop("close")
    run_for(300)
    chk(S.fd == nil and not S.down, "stop with finger down: lift sent, fd closed")

    -- SIGPIPE check (every start above used the real /proc/self/status)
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

    -- first contact after start without X/Y: seeded from KOReader's ev_slots[0]
    input.ev_slots = { [0] = { slot = 0, x = 530, y = 730, id = -1 } }
    reset_calls = 0
    chk(start_tablet(), "start for ev_slots seeding")
    chk(reset_calls >= 1 and input.ev_slots[0].x == nil, "seeding: resetState() wiped KOReader's ev_slots after start")
    n0 = S.frames_sent
    feed({ ev(EV_ABS, SLOT, 0) })
    tid_counter = tid_counter + 1
    feed({ ev(EV_ABS, TID, tid_counter), ev(EV_ABS, PRESS, 40), syn() })   -- no X, no Y
    chk(S.down and S.last_x == 530 and S.last_y == 730 and S.frames_sent - n0 == 1, "seeding: contact without X/Y sent at (530,730)")
    feed(up(0))
    T.stop("close"); run_for(300)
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

    -- a late close of an OLD screen must not stop a newer session
    chk(start_tablet(), "start session A")
    local wA = S.widget
    T.stop("close"); run_for(300)
    chk(#UI.stack == 0, "session A: screen closed by stop()")
    chk(start_tablet(), "start session B")
    local wB = S.widget
    chk(wB ~= nil and wB ~= wA, "session B has its own screen")
    wA:onCloseWidget()
    chk(S.active and S.widget == wB and handler_is_stock() == false, "old screen's onCloseWidget: session B still active")
    UI:close(wB)
    chk(not S.active and S.widget == nil and handler_is_stock() and S.fd == nil, "own screen closed: session B stopped")
    run_for(300)
    chk(#UI.stack == 0, "session B: nothing left on the stack")
end

if SCEN == "modes" then
    -- reader: kusbtab --selftest --tap-click (the shell script checks its output)
    chk(start_tablet("mousedraw"), "modes: Mouse & draw -> active")
    chk(S.mode == "mousedraw" and rotation == 0, "modes: Mouse & draw in portrait (default)")
    chk(S.frames_sent == 0, "modes: the control frame is not counted as a touch frame")
    feed(down(0, 300, 300)); run_for(60); feed(up(0)); run_for(150)                   -- tap
    feed(down(0, 600, 600))                                                           -- slide
    for i = 1, 10 do feed(move(0, 600 + 20 * i, 600)); run_for(20) end
    feed(up(0)); run_for(500)
    local dx, dy = el_raw("draw")                                                     -- DRAW held: drag with the button
    feed(down(1, dx, dy)); run_for(30); feed(down(0, 600, 800))
    for i = 1, 5 do feed(move(0, 600 + 20 * i, 800)); run_for(20) end
    feed(up(0)); run_for(30); feed(up(1)); run_for(500)
    local lx, ly = el_raw("left")                                                     -- Left = one click
    feed(down(1, lx, ly)); run_for(30); feed(up(1)); run_for(500)
    T.stop("close"); run_for(400)
    chk(start_tablet("absmouse"), "modes: Absolute mouse -> active")
    chk(S.mode == "absmouse" and rotation == 1 and S.area.w == 1648 and S.area.h == 927, "modes: Absolute mouse held sideways, area 1648 x 927 (16:9)")
    local tx, ty = raw_of(748, 500)
    feed(down(0, tx, ty)); run_for(60); feed(up(0)); run_for(150)                     -- tap at screen (748,500)
    T.stop("close"); run_for(400)
    chk(rotation == 0, "modes: rotation back to portrait after Absolute mouse")
    chk(start_tablet("pen"), "modes: Pen tablet -> active")
    chk(S.mode == "pen" and rotation == 1, "modes: Pen held sideways")
    local hx, hy = raw_of(400, 300)                                                   -- hover slide
    feed(down(0, hx, hy)); run_for(30)
    for i = 1, 5 do local x, y = raw_of(400 + 30 * i, 300 + 10 * i); feed(move(0, x, y)); run_for(20) end
    feed(up(0)); run_for(300)
    local px, py = raw_of(700, 400)                                                   -- quick tap
    feed(down(0, px, py)); run_for(60); feed(up(0)); run_for(300)
    local pdx, pdy = el_raw("draw")                                                   -- DRAW stroke
    local sx, sy = raw_of(900, 500)
    feed(down(1, pdx, pdy)); run_for(30); feed(down(0, sx, sy)); run_for(30)
    for i = 1, 5 do local x, y = raw_of(900 + 30 * i, 500); feed(move(0, x, y)); run_for(20) end
    feed(up(0)); run_for(30); feed(up(1)); run_for(300)
    local rx, ry = el_raw("right")                                                    -- Right = barrel click
    feed(down(1, rx, ry)); run_for(30); feed(up(1)); run_for(300)
    local qx, qy = raw_of(1000, 600)                                                  -- stop while hovering
    feed(down(0, qx, qy)); run_for(100)
    T.stop("close"); run_for(400)
    chk(rotation == 0, "modes: rotation back after Pen")
    T.start(); run_for(5)
    chk(S.active and S.mode == "mousedraw", "modes: start() without a mode -> Mouse & draw")
    T.stop("close"); run_for(300)
    T.start("bogus"); run_for(5)
    chk(S.active and S.mode == "mousedraw", "modes: unknown mode -> Mouse & draw")
    T.stop("close"); run_for(300)
    chk(T.normMode("mousepad") == "mousedraw" and T.normMode("tablet") == "absmouse" and T.normMode("pen") == "pen",
        "modes: round-10 names still work (mousepad, tablet)")
end

-- Smart charge limit stubs: missing, off, on 80/40, status() not a table
local SC_VARIANTS = {
    { "missing", nil },
    { "off", { api = 1, status = function() return { api = 1, enabled = false, stop = 80, resume = 40 } end } },
    { "on", { api = 1, status = function() return { api = 1, enabled = true, stop = 80, resume = 40 } end } },
    { "unknown", { api = 1, status = function() return nil end } },
    { "inactive", { api = 1, status = function() return { api = 1, enabled = true, active = false, stop = 80, resume = 40 } end } },
    { "nonumbers", { api = 1, status = function() return { api = 1, enabled = true } end } },
}

if SCEN == "ui" then
    -- 1. every layout: in bounds, every text bounded, buttons do not overlap,
    --    paints without error, painted texts fit (measured by the stub)
    local layouts = {}
    local function add(name, L) layouts[#layouts + 1] = { name = name, L = L } end
    local Lay = T.Layout
    for _, o in ipairs({ { 1236, 1648, "portrait" }, { 1648, 1236, "landscape" } }) do
        local w, h, on = o[1], o[2], o[3]
        for _, page in ipairs({ "start", "more" }) do
            add("menu-" .. page .. "-" .. on, Lay.menu(w, h, page, { battery = 77, cable = "cable unplugged" }))
        end
        -- Settings with each Smart charge limit state (texts from the plugin)
        for _, v in ipairs(SC_VARIANTS) do
            package.loaded.pluginshare = { smartcharge = v[2] }
            add("menu-settings-sc" .. v[1] .. "-" .. on, Lay.menu(w, h, "settings", { charge = T.chargeInfo() }))
        end
        package.loaded.pluginshare = {}
        for row = 1, 6 do add("setup-" .. row .. "-" .. on, Lay.setup(w, h, "absmouse", row)) end
        add("plug-" .. on, Lay.plug(w, h))
        for _, st in ipairs({ "unplug", "wait", "done" }) do add("after-" .. st .. "-" .. on, Lay.after(w, h, st)) end
        for _, side in ipairs({ "left", "right" }) do
            for _, lock in ipairs({ false, true }) do
                for _, armed in ipairs({ false, true }) do
                    add(string.format("mousedraw-%s-%s-%s-%s", on, side, lock and "lock" or "free", armed and "armed" or "exit"),
                        Lay.pad(w, h, { mode = "mousedraw", side = side, lock = lock, exit_armed = armed }))
                end
            end
        end
    end
    for _, shape in ipairs({ "16:9", "16:10", "stretch" }) do
        for _, side in ipairs({ "left", "right" }) do
            for _, lock in ipairs({ false, true }) do
                add(string.format("pen-%s-%s-%s", shape, side, lock and "lock" or "free"),
                    Lay.pad(1648, 1236, { mode = "pen", side = side, lock = lock, exit_armed = lock, battery = 100, shape = shape }))
            end
        end
        add("absmouse-" .. shape, Lay.pad(1648, 1236, { mode = "absmouse", battery = 7, shape = shape, exit_armed = false }))
    end
    local bad_bounds, bad_text, bad_overlap, bad_paint = {}, {}, {}, {}
    for _, it in ipairs(layouts) do
        local L = it.L
        local hits = {}
        for _, e in ipairs(L.els) do
            if e.x < 0 or e.y < 0 or e.x + e.w > L.w or e.y + e.h > L.h then bad_bounds[#bad_bounds + 1] = it.name .. ":" .. e.id end
            for _, t in ipairs(e.texts) do
                if not (t.maxw and t.maxw > 0 and t.maxh and t.maxh > 0) or (e.box and t.maxw > e.w) then bad_text[#bad_text + 1] = it.name .. ":" .. e.id end
                local x0 = t.a == "mm" and t.x - t.maxw / 2 or t.x
                if x0 < 0 or x0 + t.maxw > L.w + 1 then bad_text[#bad_text + 1] = it.name .. ":" .. e.id .. " (" .. t.t .. ")" end
            end
            if e.hit then
                for _, o in ipairs(hits) do
                    if e.x < o.x + o.w and o.x < e.x + e.w and e.y < o.y + o.h and o.y < e.y + e.h then
                        bad_overlap[#bad_overlap + 1] = it.name .. ":" .. e.id .. "/" .. o.id
                    end
                end
                hits[#hits + 1] = e
            end
        end
        TW.painted = {}
        local m0, f0 = TW.made, TW.freed
        local ok, err = pcall(T.paint, fakeBB(), 0, 0, L)
        if not ok then bad_paint[#bad_paint + 1] = it.name .. ": " .. tostring(err) end
        if TW.made - m0 ~= TW.freed - f0 then bad_paint[#bad_paint + 1] = it.name .. ": TextWidgets not freed" end
        local idx = 0
        for _, e in ipairs(L.els) do
            for _, t in ipairs(e.texts) do
                idx = idx + 1
                local p = TW.painted[idx]
                if not p or p.w > t.maxw or p.h > t.maxh + 1 then bad_paint[#bad_paint + 1] = it.name .. ": '" .. t.t .. "' does not fit" end
            end
        end
    end
    chk(#layouts == 67, "ui: " .. #layouts .. " layouts built (portrait, landscape, both DRAW sides, 3 monitor shapes, 6 charge states)")
    -- Settings: no two elements (headers, rules, rows, buttons, the charge
    -- lines) overlap, every text starts inside its element and stays within
    -- its width, everything ends above the bottom margin
    local bad_set, n_set = {}, 0
    for _, it in ipairs(layouts) do
        if it.name:match("^menu%-settings%-") then
            n_set = n_set + 1
            local els = it.L.els
            for a = 1, #els do
                local e = els[a]
                if e.y + e.h > it.L.h - 30 then bad_set[#bad_set + 1] = it.name .. ":" .. e.id .. " too low" end
                for _, t in ipairs(e.texts) do
                    local x0 = t.a == "mm" and t.x - t.maxw / 2 or t.x
                    local y0 = t.a == "la" and t.y or t.y - t.maxh / 2
                    if x0 < e.x or x0 + t.maxw > e.x + e.w or y0 < e.y or y0 >= e.y + e.h then
                        bad_set[#bad_set + 1] = it.name .. ":" .. e.id .. " text '" .. t.t .. "' outside"
                    end
                end
                for b = a + 1, #els do
                    local o = els[b]
                    if e.x < o.x + o.w and o.x < e.x + e.w and e.y < o.y + o.h and o.y < e.y + e.h then
                        bad_set[#bad_set + 1] = it.name .. ":" .. e.id .. "/" .. o.id
                    end
                end
            end
        end
    end
    chk(n_set == 12 and #bad_set == 0, "ui: Settings (" .. n_set .. " layouts): nothing overlaps, texts inside their elements " .. table.concat(bad_set, ", "))
    -- the Settings charge line follows Smart charge limit's state
    -- (the lines are joined: in landscape they are wrapped)
    local function charge_text(L)
        for _, e in ipairs(L.els) do
            if e.id == "charge" then
                local ts = {}
                for _, t in ipairs(e.texts) do ts[#ts + 1] = t.t end
                return table.concat(ts, " "), e.hit
            end
        end
    end
    local want_txt = { missing = "Install the Smart charge limit plugin. The charge limit is now a separate plugin.",
                       off = "Off (Smart charge limit) Change it in Settings › Device › Smart charge limit.",
                       on = "On: pause at 80 %, resume at 40 % Change it in Settings › Device › Smart charge limit.",
                       unknown = "Unknown (Smart charge limit) Change it in",
                       inactive = "On, but not working right now See Settings › Device › Smart charge limit.",
                       nonumbers = "On (Smart charge limit) Change it in" }
    local cs_ok = 0
    for _, it in ipairs(layouts) do
        local v = it.name:match("^menu%-settings%-sc(%a+)%-")
        if v then
            local t, hit = charge_text(it.L)
            if t and t:find(want_txt[v], 1, true) and not hit then cs_ok = cs_ok + 1
            else print("    " .. it.name .. ": " .. tostring(t)) end
        end
    end
    chk(cs_ok == 12, "ui: Settings shows the Smart charge limit state (missing / off / on 80-40 / unknown / not working / on), not tappable")
    -- the order and wording of the mockup (settings-v2), and the landscape
    -- wrap of the charge lines
    local function texts_of(L, id) for _, e in ipairs(L.els) do if e.id == id then return e end end end
    local order_ok = true
    for _, it in ipairs(layouts) do
        if it.name:match("^menu%-settings%-") then
            local seq = {}
            for _, e in ipairs(it.L.els) do
                if e.id:match("^section:") or e.id:match("^rowtitle:") then seq[#seq + 1] = e.texts[1].t end
            end
            if table.concat(seq, "|") ~= "MOUSE & DRAW|Screen|Pointer speed|DRAW button|PEN TABLET & ABSOLUTE MOUSE|Monitor shape|BATTERY|Charge limit" then
                order_ok = false; print("    " .. it.name .. ": " .. table.concat(seq, "|"))
            end
        end
    end
    chk(order_ok, "ui: Settings order: Mouse & draw (Screen, Pointer speed, DRAW button), Pen tablet (Monitor shape), Battery")
    local LP, LL
    for _, it in ipairs(layouts) do
        if it.name == "menu-settings-scon-portrait" then LP = it.L elseif it.name == "menu-settings-scon-landscape" then LL = it.L end
    end
    local cp, cl = texts_of(LP, "charge"), texts_of(LL, "charge")
    chk(#cp.texts == 2 and #cl.texts == 4 and cl.texts[1].t == "On: pause at 80 %," and cl.texts[2].t == "resume at 40 %"
        and cl.texts[3].t == "Change it in Settings › Device" and cl.texts[4].t == "› Smart charge limit.",
        "ui: charge lines: one each in portrait; wrapped as in the mockup in landscape")
    local sp, sl = texts_of(LP, "section:mouse"), texts_of(LL, "section:pen")
    local op, ol = texts_of(LP, "opt:4:1"), texts_of(LL, "opt:1:1")
    chk(sp.x == 70 and sp.y == 200 and sl.x == 849 and sl.y == 210 and op.y == 1222 and op.h == 104 and ol.y == 390 and ol.w < 729 / 2,
        "ui: Settings positions as in the mockup (portrait one column, landscape two)")
    package.loaded.pluginshare = { smartcharge = { api = 2, status = function() return { enabled = true, stop = 80, resume = 40 } end } }
    chk(T.chargeInfo()[1]:find("Install", 1, true) ~= nil, "ui: an API other than 1 counts as missing")
    package.loaded.pluginshare = { smartcharge = { api = 1, status = function() error("boom") end } }
    chk(T.chargeInfo()[1]:find("Unknown", 1, true) ~= nil, "ui: status() raising: 'Unknown', no error")
    package.loaded.pluginshare = {}
    chk(#bad_bounds == 0, "ui: every element inside the screen " .. table.concat(bad_bounds, ", "))
    chk(#bad_text == 0, "ui: every text has a width and height bound inside its box and the screen " .. table.concat(bad_text, ", "))
    chk(#bad_overlap == 0, "ui: tappable elements never overlap " .. table.concat(bad_overlap, ", "))
    chk(#bad_paint == 0, "ui: every layout paints, every painted text within its bound " .. table.concat(bad_paint, ", "))
    -- shrink-to-fit and the ellipsis, through the DPI scaling stub
    local tw, px = T.fitText({ t = "Mouse & draw", px = 96, maxw = 2000, maxh = 200, a = "mm" })
    chk(tw.face.px >= 95 and tw.face.px <= 97 and not tw.cut, "ui: text at its pixel size despite the DPI scaling (96 px -> " .. tw.face.px .. ")")
    tw, px = T.fitText({ t = "Hold the black button to move without drawing", px = 42, maxw = 500, maxh = 80, a = "mm" })
    chk(tw:getSize().w <= 500 and px < 42 and px >= 21, "ui: too long: shrunk to " .. px .. " px")
    tw = T.fitText({ t = string.rep("long text ", 40), px = 42, maxw = 300, maxh = 80, a = "mm" })
    chk(tw:getSize().w <= 300 and tw.cut, "ui: far too long: half size, then cut with an ellipsis")
    -- a dump for the PC text-width check (tests/layout_fit.py)
    local jp = os.getenv("LAYOUT_JSON")
    if jp and jp ~= "" then
        local function q(s) return '"' .. tostring(s):gsub('[%c"\\]', function(c) return string.format("\\u%04x", c:byte()) end) .. '"' end
        local parts = {}
        for _, it in ipairs(layouts) do
            local els = {}
            for _, e in ipairs(it.L.els) do
                local ts = {}
                for _, t in ipairs(e.texts) do
                    ts[#ts + 1] = string.format('{"t":%s,"x":%d,"y":%d,"px":%d,"bold":%s,"grey":%s,"a":%s,"maxw":%d,"maxh":%d}',
                        q(t.t), t.x, t.y, t.px, tostring(t.bold == true), tostring(t.grey == true), q(t.a), t.maxw, t.maxh)
                end
                els[#els + 1] = string.format('{"id":%s,"x":%d,"y":%d,"w":%d,"h":%d,"box":%d,"fill":%s,"inv":%s,"icon":%s,"state":%s,"texts":[%s]}',
                    q(e.id), e.x, e.y, e.w, e.h, e.box or 0, q(e.fill or ""), tostring(e.inv == true), q(e.icon or ""), q(e.state or ""), table.concat(ts, ","))
            end
            parts[#parts + 1] = string.format('{"name":%s,"w":%d,"h":%d,"els":[%s]}', q(it.name), it.L.w, it.L.h, table.concat(els, ","))
        end
        local f = assert(io.open(jp, "w")); f:write("[" .. table.concat(parts, ",\n") .. "]\n"); f:close()
        print("layouts written to " .. jp)
    end

    -- 2. pad areas: monitor shape kept (letterbox / pillarbox), at least the bar
    local A = T.monitorArea
    local a1, a2, a3 = A(1648, 1236, "16:9"), A(1648, 1236, "16:10"), A(1648, 1236, "stretch")
    chk(a1.x == 0 and a1.w == 1648 and a1.h == 927, "ui: 16:9 area 1648 x 927 (bar 309)")
    chk(a2.h == 986 and a2.w == 1577 and a2.x == 35, "ui: 16:10 area 1577 x 986, centred (pillarbox 35 px)")
    chk(a3.x == 0 and a3.w == 1648 and a3.h == 986, "ui: stretch area 1648 x 986")
    chk(math.abs(a1.w / a1.h - 16 / 9) < 0.003 and math.abs(a2.w / a2.h - 16 / 10) < 0.003, "ui: aspect ratios 16:9 and 16:10 within 0.2 %")
    local pl = T.Layout.pad(1648, 1236, { mode = "pen", side = "left", shape = "16:10" })
    chk(T.hitTest(pl, 10, 500) == "pad" and T.hitTest(pl, 255, 1100) == "draw" and T.hitTest(pl, 1500, 1100) == "exit"
        and T.hitTest(pl, 680, 1100) == "right", "ui: pen hit-test: pillarbox margin = pad, DRAW, Right, EXIT")
    local pr = T.Layout.pad(1648, 1236, { mode = "pen", side = "right", shape = "16:9" })
    chk(T.hitTest(pr, 1648 - 255, 1100) == "draw" and T.hitTest(pr, 150, 1100) == "exit", "ui: DRAW side right: the bar is mirrored")
    local mp = T.Layout.pad(1236, 1648, { mode = "mousedraw", side = "left" })
    chk(T.hitTest(mp, 600, 1397) == "pad" and T.hitTest(mp, 280, 1523) == "draw" and T.hitTest(mp, 685, 1523) == "left"
        and T.hitTest(mp, 915, 1523) == nil and T.hitTest(mp, 1128, 1523) == "exit" and T.hitTest(mp, 550, 1523) == nil,
        "ui: Mouse & draw hit-test: pad, DRAW, Left, Right (inactive), EXIT, gaps: "
        .. table.concat({ tostring(T.hitTest(mp, 600, 1397)), tostring(T.hitTest(mp, 280, 1523)), tostring(T.hitTest(mp, 685, 1523)),
            tostring(T.hitTest(mp, 915, 1523)), tostring(T.hitTest(mp, 1128, 1523)), tostring(T.hitTest(mp, 550, 1523)) }, " "))

    -- 3. sessions: rotation, mapping, phases, every way out puts the rotation back
    chk(start_tablet("pen"), "ui: pen session")
    chk(rotation == 1 and S.touch_rot == 1, "ui: pen: rotated clockwise (from portrait)")
    local sx, sy = T.rawToScreen(0, 0)
    local tx, ty = T.rawToScreen(1235, 1647)
    chk(sx == 1647 and sy == 0 and tx == 1 and ty == 1235, "ui: raw -> screen like KOReader's translation (rotation 1)")
    local ax, ay = T.toArea(raw_of(1647, 1100))
    chk(ax == 1647 and ay == 926, "ui: a touch below the area (in the bar) maps to the area's edge")
    T.stop("close"); run_for(300)
    chk(rotation == 0, "ui: pen: close -> rotation 0 again")
    rotation = 3
    chk(start_tablet("pen") and rotation == 3, "ui: started from landscape (3): kept")
    T.stop("close"); run_for(300)
    chk(rotation == 3, "ui: and left at 3")
    rotation = 0
    -- every way out
    local exits = {
        { "EXIT twice", function() local x, y = el_raw("exit"); feed(down(0, x, y)); feed(up(0)); feed(down(0, x, y)); feed(up(0)) end },
        { "suspend", function() UI:broadcast("Suspend") end },
        { "KOReader exit", function() inst_fm:onExit() end },
        { "restart", function() inst_reader:onRestart() end },
        { "Lua error", function() feed({ ev(EV_ABS, TID, nil) }) end },
        { "screen closed", function() UI:close(S.widget) end },
        { "plugin stopped", function() inst_reader:stopPlugin() end },
    }
    for _, e in ipairs(exits) do
        rotation = 2
        if start_tablet("absmouse") then
            chk(rotation == 1, e[1] .. ": landscape during the session")
            e[2](); run_for(300)
            chk(not S.active and rotation == 2, e[1] .. ": stopped, rotation back to 2 (" .. rotation .. ")")
        else
            chk(false, e[1] .. ": could not start")
        end
        if S.after then UI:close(S.after) end
    end
    -- suspend with the screensaver in charge of the rotation
    rotation = 2
    chk(start_tablet("pen") and rotation == 1, "screensaver: session in landscape")
    Dev.screen_saver_mode = true; Dev.orig_rotation_mode = 1; rotation = 0   -- the screensaver went portrait, will restore 1
    local rc0 = rot_calls
    UI:broadcast("Suspend")
    chk(not S.active and rot_calls == rc0 and Dev.orig_rotation_mode == 2, "screensaver: stop does not rotate under it; its saved rotation becomes ours (2)")
    rotation = Dev.orig_rotation_mode; Dev.orig_rotation_mode = nil; Dev.screen_saver_mode = false   -- wake (ScreenSaverWidget:onCloseWidget)
    inst_reader:onOutOfScreenSaver(); inst_reader:onResume()
    chk(rotation == 2 and S.pending_rotation == nil, "screensaver: after wake rotation 2")
    run_for(300)
    chk(start_tablet("pen") and rotation == 1, "screensaver (no saved rotation): session in landscape")
    Dev.screen_saver_mode = true; Dev.orig_rotation_mode = nil
    UI:broadcast("Suspend")
    chk(not S.active and rotation == 1 and S.pending_rotation == 2, "screensaver kept landscape: nothing rotated now, rotation pending")
    inst_reader:onResume(); run_for(1200)
    chk(rotation == 1, "Resume while the screensaver still shows: still pending")
    -- review D2: on the device OutOfScreenSaver comes while screen_saver_mode is still true
    inst_reader:onOutOfScreenSaver()
    run_for(50)
    chk(rotation == 2 and S.pending_rotation == nil, "OutOfScreenSaver (flag still set, as on the device): rotation 2 applied on the next tick")
    Dev.screen_saver_mode = false
    rotation = 0
    run_for(11000)   -- the Resume retries end quietly
    chk(rotation == 0, "no late rotation from the Resume retries")
    -- Resume first with the flag set, flag cleared a moment later (no OutOfScreenSaver seen)
    chk(start_tablet("pen") and rotation == 1, "screensaver 3: session in landscape")
    Dev.screen_saver_mode = true; Dev.orig_rotation_mode = nil
    UI:broadcast("Suspend")
    chk(S.pending_rotation == 0, "screensaver 3: rotation pending")
    inst_reader:onResume()
    run_for(600)
    chk(rotation == 1, "screensaver 3: Resume with the flag set: waits")
    Dev.screen_saver_mode = false
    run_for(700)
    chk(rotation == 0 and S.pending_rotation == nil, "screensaver 3: flag cleared: the Resume retry applies rotation 0")
    run_for(300)

    -- review D3: the pad screen is closed before the rotation is put back
    do
        local seen_open
        local orig = Screen.setRotationMode
        Screen.setRotationMode = function(self, m)
            seen_open = false
            for _, w in ipairs(UI.stack) do if w.name == "usbtablet_screen" or w == S.widget then seen_open = true end end
            for _, w in ipairs(UI.stack) do if w.lay and w.lay.kind == "pad" then seen_open = true end end
            return orig(self, m)
        end
        chk(start_tablet("pen") and rotation == 1, "D3: pen session")
        seen_open = nil
        T.stop("close")
        chk(seen_open == false and rotation == 0, "D3: stop closes the pad screen before rotating back (no stale repaint)")
        Screen.setRotationMode = orig
        run_for(300)
    end

    -- Mouse & draw sideways, DRAW on the right
    G_reader_settings.data.usbtablet_orientation = "landscape"
    G_reader_settings.data.usbtablet_draw_side = "right"
    chk(start_tablet("mousedraw") and rotation == 1 and S.area.w == 1648 and S.area.h == 986, "ui: Mouse & draw landscape: area 1648 x 986")
    chk(lay_ids().draw.x > 824 and lay_ids().exit.x < 824, "ui: DRAW on the right, EXIT on the left")
    T.stop("close"); run_for(300)
    chk(rotation == 0, "ui: back to portrait")
    G_reader_settings.data.usbtablet_orientation = nil
    G_reader_settings.data.usbtablet_draw_side = nil

    -- plug phase (one-tap sessions): only Cancel and "continue" work; the UDC
    -- reading "configured" switches to the pad
    local udc = W .. "/sys/sys/class/udc/fake.usb"
    os.execute("mkdir -p '" .. udc .. "'")
    local function udc_state(s) local f = assert(io.open(udc .. "/state", "w")); f:write(s .. "\n"); f:close() end
    udc_state("not attached")
    local function plug_session(mode)
        local fd = T.openFifo()
        S.from_setup = true
        return fd and T.openSession(mode, fd)
    end
    chk(plug_session("pen") and S.phase == "plug" and lay_ids().cancel and lay_ids().continue and rotation == 1, "plug phase: 'Plug in the cable now', Cancel, sideways already")
    local n0 = S.frames_sent
    feed(down(0, raw_of(800, 300))); feed(up(0))
    chk(S.frames_sent == n0 and S.phase == "plug", "plug phase: touches elsewhere do nothing")
    udc_state("configured"); run_for(500)
    chk(S.phase == "active" and lay_ids().draw and S.ever_configured, "plug phase: UDC configured -> the pad screen")
    feed(down(0, raw_of(800, 300))); feed(up(0))
    chk(S.frames_sent == n0 + 2, "pad: touches forwarded")
    udc_state("not attached"); run_for(500)
    chk(not S.active and rotation == 0, "unplugged (UDC not attached after configured): session ends, rotation back")
    run_for(100)
    chk(S.after ~= nil, "unplugged: the after screen")
    UI:close(S.after)
    chk(plug_session("mousedraw") and S.phase == "plug", "plug phase again")
    local cx, cy = el_raw("continue")
    feed(down(0, cx, cy)); feed(up(0))
    chk(S.phase == "active", "plug phase: 'Already connected? Tap here' -> the pad")
    T.stop("close"); run_for(300)
    chk(plug_session("absmouse") and S.phase == "plug", "plug phase for Cancel")
    local r0 = restore_runs()
    local kx, ky = el_raw("cancel")
    feed(down(0, kx, ky)); feed(up(0))
    chk(not S.active and rotation == 0, "plug phase: Cancel -> stopped, rotation back")
    local t0 = mono_s()
    while restore_runs() == r0 and mono_s() - t0 < 3 do run_for(50) end
    chk(restore_runs() == r0 + 1, "plug phase: Cancel -> restore.sh ran once")
    chk(S.after ~= nil, "cancel: the after screen")
    S.from_setup = false

    -- after screen: unplug -> switching back -> all done
    local PS = W .. "/sys/sys/class/power_supply/"
    os.execute("mkdir -p '" .. PS .. "bd71827_ac' '" .. PS .. "bd71827_bat'")
    local function put(p, v) local f = assert(io.open(p, "w")); f:write(v .. "\n"); f:close() end
    put(udc .. "/uevent", "USB_UDC_NAME=fake.usb\nUSB_UDC_DRIVER=configfs-gadget")
    put(PS .. "bd71827_ac/online", "1"); put(PS .. "bd71827_bat/status", "Charging"); udc_state("configured")
    chk(T.afterState() == "unplug", "after: cable in -> 'Unplug'")
    put(PS .. "bd71827_ac/online", "0"); put(PS .. "bd71827_bat/status", "Discharging"); udc_state("not attached")
    chk(T.afterState() == "wait", "after: cable out, stock gadget not back -> 'Switching back'")
    put(udc .. "/uevent", "USB_UDC_NAME=fake.usb\nUSB_UDC_DRIVER=g_mass_storage")
    os.execute("mkdir '" .. CFG.restore_lock .. "'")
    chk(T.afterState() == "wait", "after: restore still running -> 'Switching back'")
    os.execute("rmdir '" .. CFG.restore_lock .. "'")
    chk(T.afterState() == "done", "after: all back -> 'All done'")
    local d0 = #UI.dirty
    S.after.state = "unplug"; S.after.lay = T.Layout.after(1236, 1648, "unplug")
    run_for(1200)
    chk(S.after and S.after.state == "done", "after screen moves to 'All done' by itself")
    local regions = true
    local cover = false
    for i = d0 + 1, #UI.dirty do
        local g = UI.dirty[i].region
        if not g then regions = false
        elseif g.y <= 180 and g.y + g.h >= 180 + 360 then cover = true end   -- the plug icon (portrait: top 180, 360 high)
    end
    chk(regions, "after screen: partial refreshes only")
    chk(cover, "after screen: the refresh covers the old plug icon too (review D4)")
    local cl = S.after.lay
    local ce = nil
    for _, e in ipairs(cl.els) do if e.id == "close" then ce = e end end
    S.after:onTapScreen(nil, { pos = { x = ce.x + 10, y = ce.y + 10 } })
    chk(S.after == nil, "after screen: Close")

    -- review D5: a contact that lands and lifts inside one SYN frame
    chk(start_tablet("mousedraw"), "D5: session")
    local function blip(x, y)
        tid_counter = tid_counter + 1
        feed({ ev(EV_ABS, SLOT, 0), ev(EV_ABS, TID, tid_counter), ev(EV_ABS, X, x), ev(EV_ABS, Y, y), ev(EV_ABS, TID, -1), syn() })
    end
    local n5 = S.frames_sent
    blip(600, 600)
    chk(S.pad_slot == nil and not S.down and S.frames_sent == n5, "D5: pad blip: not forwarded, pad slot free")
    local bdx, bdy = el_raw("draw")
    blip(bdx, bdy)
    chk(S.draw_slot == nil and S.ink_lock == true, "D5: DRAW blip: slot free, counted as a quick tap (lock)")
    blip(bdx, bdy)
    chk(S.draw_slot == nil and S.ink_lock == false, "D5: DRAW blip again: unlocked")
    feed(down(0, 600, 600)); feed(up(0))
    chk(S.frames_sent == n5 + 2 and S.pad_slot == nil and not S.down, "D5: the next pad touch is forwarded normally")
    feed(down(0, bdx, bdy)); feed(down(1, 600, 700))
    chk(S.down and S.ink_sent, "D5: DRAW still works after blips (held + pad = ink)")
    feed(up(1)); feed(up(0))
    T.stop("close"); run_for(300)

    -- 4. the start / settings / more screens
    menu_items.usb_tablet.callback(); run_for(10)
    local M = S.menu
    chk(M ~= nil and M.page == "start" and UI.stack[#UI.stack] == M, "menu: the start screen opens")
    local function tap_id(id)
        for _, e in ipairs(M.lay.els) do
            if e.id == id then M:onTapScreen(nil, { pos = { x = e.x + 5, y = e.y + 5 } }); return true end
        end
        return false
    end
    local ids_ = {}
    for _, e in ipairs(M.lay.els) do ids_[e.id] = true end
    chk(ids_["tile:mousedraw"] and ids_["tile:pen"] and ids_.settings and ids_.more and ids_.close and ids_.status,
        "menu: tiles Mouse & draw, Pen tablet; Settings, More, close, status line")
    local status_t = nil
    for _, e in ipairs(M.lay.els) do if e.id == "status" then status_t = e.texts[1].t end end
    chk(status_t and status_t:find("cable unplugged", 1, true), "menu: status line says the cable is out: " .. tostring(status_t))
    tap_id("more")
    chk(M.page == "more" and (function() for _, e in ipairs(M.lay.els) do if e.id == "tile:absmouse" then return true end end end)(), "menu: More shows Absolute mouse")
    tap_id("close")
    chk(M.page == "start", "menu: close on More -> back to start")
    tap_id("settings")
    chk(M.page == "settings", "menu: Settings")
    d0 = #UI.dirty
    tap_id("opt:3:2")
    chk(G_reader_settings.data.usbtablet_draw_side == "right", "settings: DRAW side Right saved")
    -- exactly the DRAW button row's two buttons are refreshed, nothing else
    local want_rects, got = {}, {}
    for _, e in ipairs(M.lay.els) do
        if e.id:match("^opt:3:") then want_rects[#want_rects + 1] = string.format("%d,%d,%d,%d", e.x, e.y, e.w, e.h) end
    end
    for i = d0 + 1, #UI.dirty do
        local g = UI.dirty[i].region
        got[#got + 1] = g and string.format("%d,%d,%d,%d", g.x, g.y, g.w, g.h) or "full"
    end
    chk(#want_rects == 2 and table.concat(got, " ") == table.concat(want_rects, " "),
        "settings: only that row's buttons are refreshed (" .. table.concat(got, " ") .. ")")
    tap_id("opt:2:4"); tap_id("opt:1:2"); tap_id("opt:4:2")
    chk(G_reader_settings.data.usbtablet_mouse_speed == 200 and G_reader_settings.data.usbtablet_orientation == "landscape"
        and G_reader_settings.data.usbtablet_monitor == "16:10",
        "settings: speed 2x, landscape, 16:10 saved")
    local sel = {}
    for _, e in ipairs(M.lay.els) do if e.inv then sel[e.id] = true end end
    chk(sel["opt:2:4"] and sel["opt:3:2"] and sel["opt:1:2"] and sel["opt:4:2"], "settings: the chosen options are shown selected")
    local opt5, chg = false, nil
    for _, e in ipairs(M.lay.els) do
        if e.id:find("^opt:5:") then opt5 = true end
        if e.id == "charge" then chg = e end
    end
    chk(not opt5 and chg and not chg.hit and chg.texts[1].t:find("Install the Smart charge limit", 1, true),
        "settings: no charge limit buttons; the line says to install Smart charge limit (none installed)")
    tap_id("charge")
    chk(M.page == "settings", "settings: tapping the charge line does nothing")
    package.loaded.pluginshare = { smartcharge = SC_VARIANTS[3][2] }
    tap_id("close"); tap_id("settings")
    for _, e in ipairs(M.lay.els) do if e.id == "charge" then chg = e end end
    chk(chg and chg.texts[1].t:find("80 %", 1, true), "settings: reopened, the line shows Smart charge limit's state (looked up at use)")
    package.loaded.pluginshare = {}
    tap_id("opt:3:1"); tap_id("opt:1:1"); tap_id("opt:4:1"); tap_id("opt:2:2")
    chk(G_reader_settings.data.usbtablet_draw_side == "left", "settings: back to defaults")
    chk(G_reader_settings.data.usbtablet_charge_limit == nil, "settings: the old usbtablet_charge_limit key is never written")
    tap_id("close"); tap_id("close")
    chk(S.menu == nil, "menu: close on start closes it")
    -- a tile starts its mode (the helper runs: at once)
    menu_items.usb_tablet.callback(); run_for(10)
    M = S.menu
    tap_id("tile:pen"); run_for(20)
    chk(S.menu == nil and S.active and S.mode == "pen", "menu: the Pen tablet tile starts Pen tablet")
    T.stop("close"); run_for(300)
    if S.after then UI:close(S.after) end
    chk(rotation == 0 and #UI.stack == 0, "ui: done, portrait, nothing left on the stack")
end

if SCEN == "gone" then
    chk(start_tablet(), "gone: started while helper runs")
    feed(down(0, 50, 1300))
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
    chk(restore_runs() == 0 and rotation == 0, "refuse(" .. what .. "): restore.sh not run, rotation untouched")
end

if SCEN == "eagain" then
    -- a reader that never reads: the FIFO fills (64 KB = 682 frames)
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

if SCEN == "session" then
    -- v0.5.0: no charge limit here (it is the Smart charge limit plugin's).
    -- reader: a native kusbtab --selftest copied as "kusbtab" (comm), its pid
    -- in W/kusbtab.pid; W/restore_c.sh carries the round-9 marker and only
    -- records its first argument. A fake sysfs below W/sys.
    CFG.restore = W .. "/restore_c.sh"
    -- the shipped timing: the check feeds the dead-man in time
    local cs, fe, dm = CFG.session_check_s, CFG.feed_every_s, CFG.deadman_s
    chk(cs == 60 and cs <= fe and fe + cs < dm, string.format("timing: check every %s s, feed every %s s, dead-man %s s", cs, fe, dm))
    CFG.session_check_s = 3600           -- ticks are driven by hand below
    local PS = W .. "/sys/sys/class/power_supply/"
    local SW = PS .. "bd71827_bat/charging"
    CFG.charge_marker_tmp = W .. "/kusbtab.charge_paused"
    local raw_open = io.open
    local function put(p, v)
        os.execute("mkdir -p '" .. p:match("^(.*)/[^/]*$") .. "'")
        local f = assert(raw_open(p, "w")); f:write(v .. "\n"); f:close()
    end
    -- get(SW) returns the raw file = CHG_EN as last written
    local function get(p) local f = raw_open(p); if not f then return nil end
        local s = f:read("*a"); f:close(); return (s:gsub("%s+$", "")) end
    local function exists(p) local f = raw_open(p); if f then f:close() end; return f ~= nil end
    -- The driver shows "charging" as (DCIN detect && CHG_EN): READS of the
    -- switch see ac/online AND the raw file; writes set CHG_EN.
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
    local marker = CFG.charge_marker
    local function cap(v) put(PS .. "bd71827_bat/capacity", tostring(v)) end
    local UDC = W .. "/sys/sys/class/udc/11211000.usb/state"
    local function sys(pct, ac, qi, sw, udc)
        cap(pct); put(PS .. "bd71827_ac/online", ac); put(PS .. "Wireless/online", qi)
        if sw then put(SW, sw) end
        put(UDC, udc or "configured")
    end
    -- a hand-driven check stands in for the queued one (as when its timer fires)
    local function tick() UI:unschedule(T.sessionTick); T.sessionTick() end
    local function feeds()
        local f = io.open(W .. "/restore.marker"); if not f then return 0 end
        local n = 0; for l in f:lines() do if l:find("^ran %-%-feed%-deadman") then n = n + 1 end end
        f:close(); return n
    end
    local function old_pause() put(marker, "1"); put(tmarker, "1"); put(SW, "0") end
    local function ticks_queued()
        local n = 0; for _, t in ipairs(UI.tasks) do if t.f == T.sessionTick then n = n + 1 end end; return n
    end
    -- Smart charge limit stub (set after loading the plugin: proves the
    -- lookup at use time). hold()/release() must never be called.
    local sc_calls, sc_holds = {}, 0
    local SC = { api = 1,
        check = function(r) sc_calls[#sc_calls + 1] = r; return false end,
        status = function() return { api = 1, enabled = true, stop = 80, resume = 40 } end,
        hold = function() sc_holds = sc_holds + 1; return true end,
        release = function() sc_holds = sc_holds + 1; return true end,
        supported = function() return { usb = true, qi = true } end }
    package.loaded.pluginshare = { smartcharge = SC }

    -- 1. the charge limit code is gone
    chk(T.chargeWant == nil and T.chargeTick == nil and CFG.charge_stop == nil and CFG.charge_resume == nil
        and CFG.charge_check_s == nil and type(T.sessionTick) == "function", "no charge limit left in the plugin; sessionTick exported")
    chk(G_reader_settings.data.usbtablet_charge_limit == nil, "the old usbtablet_charge_limit setting is not touched")

    -- 2. a session on USB at 85 %: the switch is never touched, no markers
    sys(85, "1", "0", "1")
    chk(start_tablet("mousedraw"), "session: started")
    chk(#sc_calls == 1 and sc_calls[1] == "usbtablet", "Smart charge limit: check(\"usbtablet\") called once at start ("
        .. #sc_calls .. " calls)")
    run_for(400)
    chk(S.feeds == 1 and feeds() == 1, "UDC configured + kusbtab running: dead-man fed once at start (" .. feeds() .. ")")
    chk(ticks_queued() == 1, "one session check queued (every " .. CFG.session_check_s .. " s here; 60 s on the Kindle)")
    cap(95); tick(); cap(100); tick(); tick(); run_for(300)
    chk(get(SW) == "1" and not exists(marker) and not exists(tmarker), "85-100 % on USB, several checks: charging left on, no markers")
    chk(#sc_calls == 1 and sc_holds == 0, "the minute checks never call check() again; hold()/release() never called")
    chk(S.feeds == 1 and feeds() == 1, "dead-man: not fed again within 240 s")
    chk(ticks_queued() == 1, "still exactly one session check queued")
    put(SW, "0"); tick()
    chk(get(SW) == "0", "a 0 written by someone else (Smart charge limit, thermal): left alone by the check")
    -- feeding stops when the bus is not configured
    S.last_feed = nil; put(UDC, "suspended")
    local f0 = S.feeds; tick(); run_for(300)
    chk(S.feeds == f0, "UDC 'suspended': dead-man not fed")
    put(UDC, "configured")
    S.last_feed = nil; tick(); run_for(300)
    chk(S.feeds == f0 + 1 and feeds() == f0 + 1, "UDC 'configured' again: fed")
    S.last_feed = os.time() - CFG.feed_every_s - 1; tick(); run_for(300)
    chk(S.feeds == f0 + 2 and feeds() == f0 + 2, "240 s after the last feed: fed again (the session outlives the 600 s dead-man)")
    CFG.restore = W .. "/no_such_restore.sh"; S.last_feed = nil; tick(); run_for(300)
    chk(S.feeds == f0 + 2 and S.active, "restore.sh without the round-9 marker: not fed (session goes on)")
    CFG.restore = W .. "/restore_c.sh"
    T.stop("close"); run_for(300)
    chk(not S.active and get(SW) == "0", "stop without an old marker: a 0 that is not ours is left alone")
    chk(ticks_queued() == 0, "stop: the session check is unscheduled")
    put(SW, "1")
    tick()
    chk(not S.active and #sc_calls == 1, "a stray check after stop does nothing")
    run_for(1200)   -- let kusbtab reopen the FIFO
    if S.after then UI:close(S.after) end

    -- 3. Smart charge limit missing, another API version, or a check() that
    --    raises: the session starts all the same
    local variants = {
        { "not installed", {} },
        { "api 2", { smartcharge = { api = 2, check = function() sc_calls[#sc_calls + 1] = "api2" end } } },
        { "check() raises", { smartcharge = { api = 1, check = function() error("boom") end } } },
        { "no pluginshare module", nil },
    }
    for _, v in ipairs(variants) do
        package.loaded.pluginshare = v[2]
        local n0 = #sc_calls
        chk(start_tablet() and #sc_calls == n0, "Smart charge limit " .. v[1] .. ": session starts, nothing called")
        T.stop("close"); run_for(1200)
        if S.after then UI:close(S.after) end
    end
    package.loaded.pluginshare = { smartcharge = SC }

    -- 4. every way out: session stopped, restore.sh started; an old
    --    version's pause marker is honoured (1 written, markers removed)
    local exits = {
        { "EXIT twice", function() local x, y = el_raw("exit"); feed(down(0, x, y)); feed(up(0)); feed(down(0, x, y)); feed(up(0)) end },
        { "suspend", function() UI:broadcast("Suspend") end },
        { "plugin onSuspend", function() inst_reader:onSuspend() end },
        { "KOReader exit", function() inst_fm:onExit() end },
        { "close", function() inst_reader:onCloseWidget() end },
        { "restart", function() inst_reader:onRestart() end },
        { "power off", function() inst_reader:onPowerOff() end },
        { "screen closed", function() UI:close(S.widget) end },
        { "Lua error in the touch handler", function() feed({ ev(EV_ABS, TID, nil) }) end },
        { "Lua error in the session check", function() S.last_feed = "x"; tick() end },
        { "helper gone (FIFO removed; seen by the minute check)", function()
            os.rename(CFG.fifo, CFG.fifo .. ".x"); tick(); os.rename(CFG.fifo .. ".x", CFG.fifo) end },
    }
    sys(85, "1", "0", "1")
    for _, e in ipairs(exits) do
        local rr0 = restore_runs()
        if start_tablet() then
            old_pause()
            e[2]()
            run_for(300)
            chk(not S.active, e[1] .. ": session stopped")
            chk(get(SW) == "1" and not exists(marker) and not exists(tmarker), e[1] .. ": old pause marker -> charging on, markers gone")
            chk(restore_runs() > rr0, e[1] .. ": restore.sh started")
        else
            chk(false, e[1] .. ": could not start")
        end
        put(SW, "1")
        run_for(1200)   -- let kusbtab reopen the FIFO
        if S.after then UI:close(S.after) end
    end

    -- 4b. writing 1 fails at stop: markers kept for the retries
    chk(start_tablet(), "4b: session")
    old_pause()
    local ro = io.open
    io.open = function(p, m) if p == SW and m == "w" then return nil end return ro(p, m) end
    T.stop("close")
    io.open = ro
    run_for(1200)
    chk(get(SW) == "0" and exists(marker) and exists(tmarker), "write of 1 failed at stop: both markers kept")
    if S.after then UI:close(S.after) end

    -- 5. crash recovery at the next plugin start (markers from 4b)
    Plugin:new{ ui = fake_ui }
    chk(get(SW) == "1" and not exists(marker) and not exists(tmarker), "next start after a crash: old markers -> charging on, markers removed")
    put(SW, "0"); put(tmarker, "1")
    Plugin:new{ ui = fake_ui }
    chk(get(SW) == "1" and not exists(tmarker), "next start, only the /tmp marker: charging on")
    put(SW, "0")
    Plugin:new{ ui = fake_ui }
    chk(get(SW) == "0", "next start, no marker: a 0 that is not ours is left alone")
    put(SW, "1")
    chk(#sc_calls == 1 + #exits + 1 and sc_holds == 0, "check(\"usbtablet\") once per session start, never hold() (" .. #sc_calls .. ")")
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
        chk(not started and S.setup ~= nil and S.setup.screen ~= nil, "onetap ok: no helper -> setup started, checklist shown")
        T.start("absmouse"); run_for(10)
        chk(S.setup and S.setup.mode == "pen", "onetap ok: a second start during setup is ignored")
        local d0 = #UI.dirty
        chk(wait(function() return has("^setup gadget$") end, 60) and S.setup and S.setup.screen and S.setup.screen.row >= 4,
            "onetap ok: the checklist follows the stages (row " .. tostring(S.setup and S.setup.screen and S.setup.screen.row) .. " at 'gadget')")
        local parts = true
        for i = d0 + 1, #UI.dirty do if UI.dirty[i].w == (S.setup and S.setup.screen) and not UI.dirty[i].region then parts = false end end
        chk(parts, "onetap ok: checklist rows refreshed one by one (no full-screen refresh)")
        chk(wait(function() return S.active end, 60), "onetap ok: session active after all stages")
        chk(S.mode == "pen" and S.setup == nil, "onetap ok: Pen session, setup finished")
        chk(S.phase == "plug" and lay_ids().cancel ~= nil and rotation == 1, "onetap ok: 'Plug in the cable now' (sideways for the pen)")
        chk(os.execute("cmp -s " .. W .. "/kusbtab " .. W .. "/plug_helper/kusbtab") == 0 or
            os.execute("cmp -s " .. W .. "/kusbtab " .. W .. "/plug_helper/kusbtab") == true, "onetap ok: kusbtab copied to tmp")
        -- the PC never configured the gadget; the dead-man's restore ends the helper
        os.execute("sh " .. W .. "/restore.sh koplugin-deadman")
        T.sessionTick()
        chk(not S.active and lastmsg():find("never connected", 1, true) ~= nil, "onetap ok: dead-man fired before plug-in: 'the PC never connected': " .. lastmsg())
        chk(rotation == 0, "onetap ok: rotation back to portrait")
    elseif case == "fail" then
        start_tablet("mousedraw")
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
        start_tablet("mousedraw")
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
        chk(start_tablet("tablet") and S.setup == nil and S.phase == "active", "onetap running: helper already runs -> session (pad) at once")
        T.stop("close")
    elseif case == "plug" or case == "plugcancel" or case == "plugcfg" then
        -- round 11: the plug-in screen of a one-tap session
        start_tablet("mousedraw")
        chk(wait(function() return S.active end, 60) and S.phase == "plug", "onetap " .. case .. ": session waits for the cable")
        local udc = W .. "/sys/sys/class/udc/fake.usb/state"
        if case == "plug" then
            local cx, cy = el_raw("continue")
            feed(down(0, cx, cy)); feed(up(0))
            chk(S.phase == "active" and lay_ids().draw ~= nil, "onetap plug: 'Already connected?' -> the pad")
            local ex, ey = el_raw("exit")
            feed(down(0, ex, ey)); feed(up(0)); feed(down(0, ex, ey)); feed(up(0))
            chk(not S.active, "onetap plug: EXIT twice -> stopped")
        elseif case == "plugcancel" then
            local kx, ky = el_raw("cancel")
            feed(down(0, kx, ky)); feed(up(0))
            chk(not S.active, "onetap plugcancel: Cancel -> stopped")
        else
            local f = io.open(udc, "w"); f:write("configured\n"); f:close()
            chk(wait(function() return S.phase == "active" end, 5), "onetap plugcfg: UDC 'configured' -> the pad (phase "
                .. tostring(S.phase) .. ", active " .. tostring(S.active) .. ", " .. tostring(lastmsg()) .. ")")
            f = io.open(udc, "w"); f:write("not attached\n"); f:close()
            chk(wait(function() return not S.active end, 5), "onetap plugcfg: unplugged -> stopped")
        end
        chk(wait(function() return has("^restore koplugin$") end, 10), "onetap " .. case .. ": restore.sh ran")
        run_for(100)
        chk(S.after ~= nil and #UI.messages == nmsg, "onetap " .. case .. ": the after screen, no error message")
        if S.after then UI:close(S.after) end
    elseif case == "dirty" then
        start_tablet("mousedraw")
        chk(wait(function() return S.active end, 60), "onetap dirty: session active")
        T.stop("close")
    end
    C.close(lk); C.close(ctl)
    run_for(300)
    chk(#UI.messages >= nmsg, "onetap " .. case .. ": done")
end

print(string.format("LUA RESULT %s: %d passed, %d failed", SCEN, P, F))
os.exit(F == 0 and 0 or 1)
