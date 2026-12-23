-- Run from the repository root: luajit tests/test.lua
-- Drives iina-osc.lua against a fake `mp` through mouse events only.

local commands, props, observers, handlers, messages, keys, area, timer
local now = 0
local fade
local overlay

local function reset(saved, fade_duration, style)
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
    function mp.add_periodic_timer(_, f)
        local t = { running = true }
        function t.kill() t.running = false end
        function t.resume() t.running = true end
        fade = { timer = t, tick = f }
        return t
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
    package.loaded["mp.options"] = { read_options = function(o)
        o.fade_duration = fade_duration or o.fade_duration
        o.style = style or o.style
    end }
    package.loaded["mp.utils"] = {
        parse_json = function(s)
            local x, y = s:match('"x":([%d.]+),"y":([%d.]+)')
            if x then return { x = tonumber(x), y = tonumber(y), style = s:match('"style":"(%a+)"') } end
            local w, h = s:match('"width":(%d+),"height":(%d+)')
            if w then return { width = tonumber(w), height = tonumber(h) } end
        end,
        format_json = function(t)
            local style = t.style and string.format(',"style":"%s"', t.style) or ""
            return string.format('{"x":%f,"y":%f%s}', t.x, t.y, style)
        end,
    }
    dofile("iina-osc.lua")
    return path
end

-- With a 1600x900 window the unit is 1 px and the panel is 460x79 centred at
-- (800, 738), so its top left corner is (570, 698.5).
local function at(ux, uy) return 570 + ux, 698.5 + uy end
local function move(x, y)
    props["mouse-pos"] = { x = x, y = y, hover = true }
    observers["mouse-pos"]("mouse-pos", props["mouse-pos"])
end
-- Like mpv: a key reaches the section only inside its mouse area.
local function captured()
    local m = props["mouse-pos"]
    return area[3] > area[1] and m.x >= area[1] and m.x <= area[3] and m.y >= area[2] and m.y <= area[4]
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
reset(nil, 0)
move(10, 10)
assert(overlay.shown, "panel is shown on mouse movement")
assert(not captured(), "no capture away from the panel")
move(at(230, 26))
assert(captured())
timer()
assert(overlay.shown, "stays while the pointer rests on it")
move(10, 10); timer()
assert(not overlay.shown)
move(at(230, 26)); move(10, 10); timer()
assert(area[3] == 0, "hidden panel captures nothing")

-- mpv reports the pointer gone while the window switches to or from
-- fullscreen: the panel stays. Outside a switch it hides.
reset(nil, 0)
local function leave()
    props["mouse-pos"] = { x = 0, y = 0, hover = false }
    observers["mouse-pos"]("mouse-pos", props["mouse-pos"])
end
move(at(230, 26))
now = 10
observers.fullscreen("fullscreen", true)
now = 10.5
leave()
assert(overlay.shown, "panel hidden by the fullscreen switch")
move(at(231, 26))
now = 12
leave()
assert(not overlay.shown, "panel stays after the pointer left")

-- An aborted press does nothing.
reset()
move(at(232, 26)); down(); up(true)
assert(#commands == 0, "canceled press acted")

-- Double-click resets the position although its second press began a drag.
local p2 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); handlers[keys.MBTN_LEFT_DBL](); move(271, 195); up()
local f2 = assert(io.open(p2)); local after = f2:read("*a"); f2:close()
assert(after == '{"x":0.500000,"y":0.820000}', after)

-- Buttons fire on release over the same button only.
click(at(232, 26)); assert(last() == "cycle pause", last())
click(at(275, 26)); assert(last() == "seek 10 relative+exact", last())
local count = #commands
move(at(232, 26)); down(); move(at(150, 26)); up()
assert(#commands == count, "released elsewhere")

-- A canceled drag goes back; a second press right after a drag does not reset.
local p3 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); move(500, 500); up(true)
click(170 + 232, 185.5 + 26); assert(last() == "cycle pause", "panel is back")
move(270, 195); down(); move(370, 195); up()
move(370, 195); down(); handlers[keys.MBTN_LEFT_DBL](); up()
local f3 = assert(io.open(p3)); local kept = f3:read("*a"); f3:close()
assert(kept == '{"x":0.312500,"y":0.250000}', kept)

-- The subtitle buttons open the menu of their own track.
reset()
move(at(354, 26))
click(at(354, 26)); assert(last() == "script-binding select/select-sid", last())
click(at(382, 26)); assert(last() == "script-binding select/select-secondary-sid", last())

-- A trackpad's fractional wheel step seeks a fraction.
reset()
move(at(80 + 150, 59)); handlers[keys.WHEEL_UP]({ event = "press", scale = 0.25 })
local seeks = {}
for _, c in ipairs(commands) do if c[1] == "seek" then seeks[#seeks + 1] = c[2] end end
assert(#seeks == 1 and seeks[1] == 2.5, tostring(seeks[1]))

-- A jittery click does not move the panel, so double-click still resets it.
local p4 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); move(272, 195); up()
move(272, 195); down(); handlers[keys.MBTN_LEFT_DBL](); up()
local f4 = assert(io.open(p4)); local reset_to = f4:read("*a"); f4:close()
assert(reset_to == '{"x":0.500000,"y":0.820000}', reset_to)

-- The file ending mid-drag puts the panel back.
reset()
move(at(130, 8)); down(); move(at(130 - 200, 8)); observers["idle-active"]("idle-active", true)
move(at(400, 26)); assert(captured(), "panel is back where it was")

-- Seek and volume sliders.
click(at(80 + 150, 59)); assert(last() == "seek 50 absolute-percent+exact", last())
click(at(44 + 70, 26)); assert(props.volume == 100, props.volume)

-- Dragging the background moves the panel, clamps it and saves the position.
local path = reset()
move(at(130, 8)); down(); move(at(130 - 200, 8 - 300)); up()
local f = assert(io.open(path, "r"), "position saved")
local saved = f:read("*a"); f:close()
assert(saved == string.format('{"x":%f,"y":%f}', 600 / 1600, 438 / 900), saved)
move(510, 404); down(); move(-500, -500); up()
f = assert(io.open(path)); saved = f:read("*a"); f:close()
assert(saved == string.format('{"x":%f,"y":%f}', 230 / 1600, 39.5 / 900), saved)

-- The saved position is loaded: the play button follows the panel.
reset(string.format('{"x":%f,"y":%f}', 230 / 1600, 39.5 / 900))
click(232, 26); assert(last() == "cycle pause", last())

-- A click without movement saves nothing.
path = reset()
click(at(130, 8))
assert(not io.open(path), "nothing saved")

-- thumbfast is asked for a thumbnail on seek bar hover and cleared after.
reset()
messages["thumbfast-info"]('{"width":200,"height":100}')
move(at(80 + 75, 59))
local c = commands[#commands]
assert(c[2] == "thumbfast" and c[3] == "thumb" and c[4] == 250, last())
move(at(130, 8))
assert(last() == "script-message-to thumbfast clear", last())

-- Chapter marks show only with the pointer at the seek bar.
reset()
props["chapter-list"] = { { time = 0 }, { time = 500 } }
local function drawn() return select(2, overlay.data:gsub("\\p1", "")) end
move(at(130, 8))
local plain = drawn()
move(at(80 + 75, 59))
-- One mark, and the hover preview's background.
assert(drawn() == plain + 2, drawn() - plain)

-- They stay while a seek drag leaves the bar.
move(at(80 + 75, 59)); down(); overlay.data = ""; move(at(130, 8))
assert(drawn() == plain + 2, drawn() - plain)
up()

-- A fade_duration out of range falls back to 0.2 s.
for _, bad in ipairs({ 11, -1, 0 / 0 }) do
    reset(nil, bad)
    now = 30
    move(at(232, 26)); move(10, 10); timer()
    assert(fade.timer.running and overlay.shown, "no fade for " .. tostring(bad))
    now = 30.1
    fade.tick()
    assert(overlay.shown, "faded too fast for " .. tostring(bad))
    now = 30.3
    fade.tick()
    assert(not fade.timer.running and not overlay.shown, "wrong duration for " .. tostring(bad))
end

-- Hiding fades out: still drawn, but it takes no clicks, then it is removed.
reset()
now = 20
move(at(232, 26)); move(10, 10); timer()
assert(fade.timer.running and overlay.shown and area[3] == 0, "no fade")
now = 20.1
fade.tick()
-- Every element fades: none stays more than half opaque (alpha 80 hex).
local faded = 0
for a in overlay.data:gmatch("\\[13]a&H(%x%x)&") do
    faded = faded + 1
    assert(tonumber(a, 16) >= 128, "not faded: " .. a)
end
assert(faded > 10, faded)
-- The pointer moving mid-fade brings the panel back at once.
move(at(232, 26))
assert(not fade.timer.running and captured() and overlay.data:find("\\1a&H00&", 1, true), "fade not stopped")
move(10, 10); timer()
now = 20.5
fade.tick()
assert(not fade.timer.running and not overlay.shown, "fade never ends")

-- The button under the pointer is highlighted, until a press is dragged off it.
reset()
local function count() return select(2, overlay.data:gsub("\\p1", "")) end
move(at(130, 8)); local bare = count()
move(at(232, 26)); assert(count() == bare + 1, "no highlight")
down(); assert(count() == bare + 1, "no highlight while pressed")
move(at(275, 26)); assert(count() == bare, "another button highlighted during a press")
up()

-- A slider drag that overshoots onto a button does not highlight it.
move(at(44 + 35, 26)); down(); move(at(26, 26))
assert(count() == bare, "button highlighted during a slider drag")
up()

-- fade_duration=0 hides at once.
reset(nil, 0)
move(at(232, 26)); move(10, 10); timer()
assert(not overlay.shown and not fade.timer.running)

-- The uosc look is the same floating panel, so `at` holds for it too.
local function uosc(saved) return reset(saved, 0, "uosc") end
local function has(str) return overlay.data:find(str, 1, true) ~= nil end
local function saved_in(path)
    local f = assert(io.open(path), "state not saved")
    local data = f:read("*a"); f:close()
    return data
end

reset(nil, 0, "other")
move(at(232, 26)); click(at(232, 26)); assert(last() == "cycle pause" and has("16:40"), "unknown style")

uosc()
move(at(24, 24))
assert(has("01:40") and has("-15:00") and captured(), "uosc panel not shown")
click(at(24, 24)); assert(last() == "cycle pause", last())
click(at(328, 24)); assert(last() == "playlist-prev", last())
click(at(400, 24)); assert(last() == "playlist-next", last())
click(at(436, 24)); assert(last() == "cycle fullscreen", last())
click(at(94.5, 24)); assert(math.abs(props.volume - 25) < 0.01, props.volume)
click(at(115, 66)); assert(last() == "seek 25 absolute-percent+exact", last())
move(at(24, 24)); timer()
assert(overlay.shown and captured(), "hidden while the pointer rests on it")
move(10, 10)
assert(not captured(), "captured away from the panel")
timer()
assert(not overlay.shown, "uosc panel does not hide")

-- The square look: the same panel with no rounded corner anywhere, and icons
-- with sharp corners. A rounded one starts its paths off the corner.
reset(nil, 0, "square")
move(at(24, 24))
assert(has("m 570.0 698.5 l"), "square panel corners are rounded")
-- The pause bar's first vertex (icon grid 5,3 in the box at 578+6, 708.5+6).
assert(has("m 587.6 716.2"), "square icons have rounded corners")
-- A frame's corner is pointed: width 2 around the icon's (2,4)-(22,20) reaches
-- (23,3), here in the second subtitle button (779..801 by 713.5..735.5).
assert(has("800.1 716.2"), "square frame corner is not pointed")
click(at(24, 24)); assert(last() == "cycle pause", last())
move(at(144, 26)); assert(has("Switch to IINA style"), "square tip")
-- The style button is as large as the others, so is its highlight: the pointer
-- in the corner of a 32 unit button is on it.
move(at(133, 11))
assert(has("m 701.0 707.5 l 735.0 707.5") and has("Switch to IINA style"), "style button is smaller than the others")
assert(not overlay.data:find("nan", 1, true), "broken path")

reset('{"x":0.500000,"y":0.820000,"style":"square"}', 0)
move(at(24, 24)); assert(has("m 570.0 698.5 l"), "saved square style not loaded")

uosc()
move(at(24, 24))
assert(not has("m 570.0 698.5 l") and not has("m 587.6 716.2"), "uosc lost its round corners")

-- The soft look: corners half as round as uosc's.
reset(nil, 0, "soft")
move(at(24, 24))
assert(has("m 572.0 698.5 l"), "soft panel corners are not half as round")
move(at(144, 26)); assert(has("Switch to square style"), "soft tip")
assert(not overlay.data:find("nan", 1, true), "broken path")
local soft = overlay.data

reset('{"x":0.500000,"y":0.820000,"style":"soft"}', 0)
move(at(24, 24)); assert(has("m 572.0 698.5 l"), "saved soft style not loaded")

uosc()
move(at(24, 24))
assert(has("m 574.0 698.5 l"), "uosc panel corners changed")
-- The first subtitle frame starts at its left corner: 4 units round in uosc,
-- 2 in soft (icon grid, box at 738+5, 708.5+5).
assert(has("m 745.7 721.0 l") and not has("m 745.7 719.1 l"), "uosc frame corner changed")
assert(soft:find("m 745.7 719.1 l", 1, true), "soft frame corner is not half as round")

-- Its chapter marks show only with the pointer at the timeline, inside it.
uosc()
props["chapter-list"] = { { time = 0 }, { time = 500 } }
move(at(130, 8))
local unmarked = drawn()
move(at(100, 60))
-- The mark, the hover line and the preview's background.
assert(drawn() == unmarked + 3, "uosc chapter marks: " .. drawn() - unmarked)
-- Halfway along the timeline, from its top edge (y 741.5) down.
assert(has("m 799.2 741.5 l 800.8 741.5") and has("l 800.8 750.5"), "uosc mark not inside the timeline")

-- It is dragged by its background, like the IINA one.
local p = uosc()
move(at(4, 4)); down(); move(at(4 - 100, 4)); up()
assert(saved_in(p):find('"x":0.437500', 1, true), saved_in(p))

-- The style button says what it does, switches, and the choice is saved.
p = reset(nil, 0)
move(at(144, 26))
assert(has("Switch to uosc style"), "no tip on the IINA button")
click(at(144, 26))
assert(saved_in(p):find('"style":"uosc"', 1, true), "uosc not saved")
-- The pointer has not moved: the button is still under it.
assert(has("-15:00") and has("Switch to soft style") and has("m 574.0 698.5 l"), "not switched to uosc")
click(at(144, 26))
assert(saved_in(p):find('"style":"soft"', 1, true), "soft not saved")
assert(has("m 572.0 698.5 l") and has("Switch to square style"), "not switched to soft")
click(at(144, 26))
assert(saved_in(p):find('"style":"square"', 1, true), "square not saved")
assert(has("m 570.0 698.5 l") and has("Switch to IINA style"), "not switched to square")
click(at(144, 26))
assert(saved_in(p):find('"style":"iina"', 1, true), "iina not saved")
move(at(232, 26))
assert(has("16:40") and not has("Switch to"), "not switched back")

-- Every corner of the button switches and stays on the button.
for _, corner in ipairs({ { 133, 15 }, { 155, 15 }, { 133, 37 }, { 155, 37 } }) do
    reset(nil, 0)
    move(at(corner[1], corner[2])); click(at(corner[1], corner[2]))
    assert(has("Switch to soft style"), "button moved away: " .. corner[1] .. "," .. corner[2])
end

reset('{"x":0.500000,"y":0.820000,"style":"uosc"}', 0)
move(at(24, 24)); assert(has("-15:00"), "saved style not loaded")
reset('{"x":0.500000,"y":0.820000,"style":"iina"}', 0, "uosc")
move(at(232, 26)); assert(has("16:40") and not has("-15:00"), "option won over the saved style")

-- A save writes only what changed: another player's other field stays.
p = reset(nil, 0)
move(at(130, 8)); down(); move(at(30, 8)); up()
assert(saved_in(p):find('"x":', 1, true) and not saved_in(p):find("style", 1, true),
    "style saved without a choice")
local function other_player(path, data)
    local f = assert(io.open(path, "w")); f:write(data); f:close()
end
p = reset(nil, 0)
other_player(p, '{"x":0.500000,"y":0.820000,"style":"uosc"}')
move(at(130, 8)); down(); move(at(30, 8)); up()
local kept = saved_in(p)
assert(kept:find('"x":0.437500', 1, true) and kept:find('"style":"uosc"', 1, true), kept)
-- Nor does an earlier choice of this player replace a later one of another.
p = reset(nil, 0)
click(at(144, 26)); click(at(144, 26)); click(at(144, 26)); click(at(144, 26))
other_player(p, '{"x":0.500000,"y":0.820000,"style":"uosc"}')
move(at(130, 8)); down(); move(at(30, 8)); up()
kept = saved_in(p)
assert(kept:find('"x":0.437500', 1, true) and kept:find('"style":"uosc"', 1, true), "an earlier choice won: " .. kept)
p = reset(nil, 0)
other_player(p, '{"x":0.250000,"y":0.250000}')
click(at(144, 26))
assert(saved_in(p) == '{"x":0.250000,"y":0.250000,"style":"uosc"}', saved_in(p))

print("ok")
