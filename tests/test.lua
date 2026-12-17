-- Run from the repository root: luajit tests/test.lua
-- Drives iina-osc.lua against a fake `mp` through mouse events only.

local commands, props, observers, handlers, messages, keys, area, timer
local now = 0
local overlay

local function reset(saved)
    commands, observers, handlers, messages = {}, {}, {}, {}
    props = { duration = 1000, ["time-pos"] = 100, volume = 50, ["volume-max"] = 100,
        pause = false }
    local path = os.tmpname()
    if saved then
        local f = assert(io.open(path, "w")); f:write(saved); f:close()
    else
        os.remove(path)
    end
    overlay = { update = function(self) self.shown = true end, remove = function(self) self.shown = false end }

    local mp = {}
    function mp.create_osd_overlay() return overlay end
    function mp.get_time() return now end
    function mp.get_osd_size() return 1600, 900 end
    function mp.get_property_number(n, d) return props[n] or d end
    function mp.get_property_bool(n, d) if props[n] == nil then return d end return props[n] end
    function mp.get_property_native(n) return props[n] end
    function mp.set_property_number(n, v) props[n] = v end
    function mp.set_property_bool(n, v) props[n] = v end
    function mp.set_property(n, v) props[n] = v end
    function mp.command_native() return path end
    function mp.observe_property(n, _, f) observers[n] = f end
    function mp.register_script_message(n, f) messages[n] = f end
    function mp.add_key_binding(_, name, f, flags)
        local wants = name == "left" or name:match("^wheel") ~= nil
        assert(wants == ((flags and flags.complex) == true), name)
        handlers[name] = f
    end
    function mp.get_script_name() return "iina_osc" end
    function mp.set_mouse_area(x0, y0, x1, y1) area = { x0, y0, x1, y1 } end
    function mp.add_timeout(_, f)
        timer = f
        return { kill = function() end, resume = function() end }
    end
    keys = {}
    function mp.commandv(...)
        local a = { ... }
        if a[1] == "define-section" then
            for key, name in a[3]:gmatch("(%S+) script%-binding iina_osc/(%S+)") do keys[key] = name end
        elseif a[1] ~= "enable-section" then
            commands[#commands + 1] = a
        end
    end

    package.loaded["mp"] = mp
    package.loaded["mp.msg"] = { warn = function() end, error = function() end }
    package.loaded["mp.options"] = { read_options = function() end }
    package.loaded["mp.utils"] = {
        parse_json = function(s)
            local x, y = s:match('"x":([%d.]+),"y":([%d.]+)')
            if x then return { x = tonumber(x), y = tonumber(y) } end
            local w, h = s:match('"width":(%d+),"height":(%d+)')
            if w then return { width = tonumber(w), height = tonumber(h) } end
        end,
        format_json = function(t) return string.format('{"x":%f,"y":%f}', t.x, t.y) end,
    }
    dofile("iina-osc.lua")
    return path
end

-- With a 1600x900 window the unit is 1 px and the panel is 440x84 centred at
-- (800, 738), so its top left corner is (580, 696).
local function at(ux, uy) return 580 + ux, 696 + uy end
local function move(x, y)
    props["mouse-pos"] = { x = x, y = y, hover = true }
    observers["mouse-pos"]("mouse-pos", props["mouse-pos"])
end
-- Like mpv: a key reaches the section only inside its mouse area.
local function captured()
    local m = props["mouse-pos"]
    return m.x >= area[1] and m.x <= area[3] and m.y >= area[2] and m.y <= area[4]
end
local pressed
local function down()
    pressed = captured()
    if pressed then handlers[keys.MBTN_LEFT]({ event = "down" }) end
end
local function up(canceled)
    if pressed then handlers[keys.MBTN_LEFT]({ event = "up", canceled = canceled }) end
end
local function click(x, y) move(x, y); down(); up() end
local function last() return table.concat(commands[#commands] or {}, " ") end

-- The panel takes clicks only inside its own area, and only while shown.
reset()
move(10, 10)
assert(overlay.shown, "panel is shown on mouse movement")
assert(not captured(), "no capture away from the panel")
move(at(220, 27))
assert(captured())
timer()
assert(overlay.shown, "stays while the pointer rests on it")
move(10, 10); timer()
assert(not overlay.shown)
move(at(220, 27)); move(10, 10); timer()
assert(area[3] == 0, "hidden panel captures nothing")

-- mpv reports the pointer gone while the window switches to or from
-- fullscreen: the panel stays. Outside a switch it hides.
reset()
local function leave()
    props["mouse-pos"] = { x = 0, y = 0, hover = false }
    observers["mouse-pos"]("mouse-pos", props["mouse-pos"])
end
move(at(220, 27))
now = 10
observers.fullscreen("fullscreen", true)
now = 10.5
leave()
assert(overlay.shown, "panel hidden by the fullscreen switch")
move(at(221, 27))
now = 12
leave()
assert(not overlay.shown, "panel stays after the pointer left")

-- An aborted press does nothing.
reset()
move(at(222, 27)); down(); up(true)
assert(#commands == 0, "canceled press acted")

-- Double-click resets the position although its second press began a drag.
local p2 = reset('{"x":0.250000,"y":0.250000}')
move(270, 191); down(); handlers[keys.MBTN_LEFT_DBL](); move(271, 191); up()
local f2 = assert(io.open(p2)); local after = f2:read("*a"); f2:close()
assert(after == '{"x":0.500000,"y":0.820000}', after)

-- Buttons fire on release over the same button only.
click(at(222, 27)); assert(last() == "cycle pause", last())
click(at(269, 27)); assert(last() == "seek 10 relative+exact", last())
local count = #commands
move(at(222, 27)); down(); move(at(150, 27)); up()
assert(#commands == count, "released elsewhere")

-- A canceled drag goes back; a second press right after a drag does not reset.
local p3 = reset('{"x":0.250000,"y":0.250000}')
move(270, 191); down(); move(500, 500); up(true)
click(270 + 72 + 94, 191 - 8 + 27); assert(last() ~= "", "panel is back")
move(270, 191); down(); move(370, 191); up()
move(370, 191); down(); handlers[keys.MBTN_LEFT_DBL](); up()
local f3 = assert(io.open(p3)); local kept = f3:read("*a"); f3:close()
assert(kept == '{"x":0.312500,"y":0.250000}', kept)

-- A trackpad's fractional wheel step seeks a fraction.
reset()
move(at(72 + 148, 64)); handlers[keys.WHEEL_UP]({ event = "press", scale = 0.25 })
local seeks = {}
for _, c in ipairs(commands) do if c[1] == "seek" then seeks[#seeks + 1] = c[2] end end
assert(#seeks == 1 and seeks[1] == 2.5, tostring(seeks[1]))

-- A jittery click does not move the panel, so double-click still resets it.
local p4 = reset('{"x":0.250000,"y":0.250000}')
move(270, 191); down(); move(272, 191); up()
move(272, 191); down(); handlers[keys.MBTN_LEFT_DBL](); up()
local f4 = assert(io.open(p4)); local reset_to = f4:read("*a"); f4:close()
assert(reset_to == '{"x":0.500000,"y":0.820000}', reset_to)

-- The file ending mid-drag puts the panel back.
reset()
move(at(130, 8)); down(); move(at(130 - 200, 8)); observers["idle-active"]("idle-active", true)
move(at(400, 27)); assert(captured(), "panel is back where it was")

-- Seek and volume sliders.
click(at(72 + 148, 64)); assert(last() == "seek 50 absolute-percent+exact", last())
click(at(42 + 70, 26)); assert(props.volume == 100, props.volume)

-- Dragging the background moves the panel, clamps it and saves the position.
local path = reset()
move(at(130, 8)); down(); move(at(130 - 200, 8 - 300)); up()
local f = assert(io.open(path, "r"), "position saved")
local saved = f:read("*a"); f:close()
assert(saved == string.format('{"x":%f,"y":%f}', 600 / 1600, 438 / 900), saved)
move(510, 404); down(); move(-500, -500); up()
f = assert(io.open(path)); saved = f:read("*a"); f:close()
assert(saved == string.format('{"x":%f,"y":%f}', 220 / 1600, 42 / 900), saved)

-- The saved position is loaded: the play button follows the panel.
reset(string.format('{"x":%f,"y":%f}', 220 / 1600, 42 / 900))
click(222, 27); assert(last() == "cycle pause", last())

-- A click without movement saves nothing.
path = reset()
click(at(130, 8))
assert(not io.open(path), "nothing saved")

-- thumbfast is asked for a thumbnail on seek bar hover and cleared after.
reset()
messages["thumbfast-info"]('{"width":200,"height":100}')
move(at(72 + 74, 64))
local c = commands[#commands]
assert(c[2] == "thumbfast" and c[3] == "thumb" and c[4] == 250, last())
move(at(130, 8))
assert(last() == "script-message-to thumbfast clear", last())

print("ok")
