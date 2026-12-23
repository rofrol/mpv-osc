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
move(at(24, 26))
assert(captured())
timer()
assert(overlay.shown, "stays while the pointer rests on it")
move(10, 10); timer()
assert(not overlay.shown)
move(at(24, 26)); move(10, 10); timer()
assert(area[3] == 0, "hidden panel captures nothing")

-- mpv reports the pointer gone while the window switches to or from
-- fullscreen: the panel stays. Outside a switch it hides.
reset(nil, 0)
local function leave()
    props["mouse-pos"] = { x = 0, y = 0, hover = false }
    observers["mouse-pos"]("mouse-pos", props["mouse-pos"])
end
move(at(24, 26))
now = 10
observers.fullscreen("fullscreen", true)
now = 10.5
leave()
assert(overlay.shown, "panel hidden by the fullscreen switch")
move(at(25, 26))
now = 12
leave()
assert(not overlay.shown, "panel stays after the pointer left")

-- An aborted press does nothing.
reset()
move(at(24, 26)); down(); up(true)
assert(#commands == 0, "canceled press acted")

-- Double-click resets the position although its second press began a drag.
local p2 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); handlers[keys.MBTN_LEFT_DBL](); move(271, 195); up()
local f2 = assert(io.open(p2)); local after = f2:read("*a"); f2:close()
assert(after == '{"x":0.500000,"y":0.820000}', after)

-- Buttons fire on release over the same button only.
click(at(24, 26)); assert(last() == "cycle pause", last())
click(at(60, 26)); assert(last() == "cycle mute", last())
local before = #commands
move(at(24, 26)); handlers[keys.MBTN_RIGHT](); assert(#commands == before, "right click acted")
local count = #commands
move(at(24, 26)); down(); move(at(60, 26)); up()
assert(#commands == count, "released elsewhere")

-- A canceled drag goes back; a second press right after a drag does not reset.
local p3 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); move(500, 500); up(true)
click(170 + 24, 185.5 + 26); assert(last() == "cycle pause", "panel is back")
move(270, 195); down(); move(370, 195); up()
move(370, 195); down(); handlers[keys.MBTN_LEFT_DBL](); up()
local f3 = assert(io.open(p3)); local kept = f3:read("*a"); f3:close()
assert(kept == '{"x":0.312500,"y":0.250000}', kept)

-- The subtitle buttons open the menu of their own track.
reset()
move(at(184, 26))
click(at(184, 26)); assert(last() == "script-binding select/select-sid", last())
click(at(220, 26)); assert(last() == "script-binding select/select-secondary-sid", last())

-- A trackpad's fractional wheel step seeks a fraction.
reset()
move(at(230, 66)); handlers[keys.WHEEL_UP]({ event = "press", scale = 0.25 })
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
click(at(230, 66)); assert(last() == "seek 50 absolute-percent+exact", last())
click(at(123, 26)); assert(props.volume == 100, props.volume)

-- A drag seeks exactly too: a keyframe seek would go back to the last keyframe.
reset()
move(at(230, 66)); down(); move(at(345, 66))
assert(pressed and last() == "seek 75 absolute-percent+exact", "drag: " .. last())
up()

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
click(24, 26); assert(last() == "cycle pause", last())

-- A click without movement saves nothing.
path = reset()
click(at(130, 8))
assert(not io.open(path), "nothing saved")

-- thumbfast is asked for a thumbnail on seek bar hover and cleared after.
reset()
messages["thumbfast-info"]('{"width":200,"height":100}')
move(at(115, 66))
local c = commands[#commands]
assert(c[2] == "thumbfast" and c[3] == "thumb" and c[4] == 250, last())
move(at(130, 8))
assert(last() == "script-message-to thumbfast clear", last())

-- The number of shapes drawn.
local function drawn() return select(2, overlay.data:gsub("\\p1", "")) end

-- A fade_duration out of range falls back to 0.2 s.
for _, bad in ipairs({ 11, -1, 0 / 0 }) do
    reset(nil, bad)
    now = 30
    move(at(24, 26)); move(10, 10); timer()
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
move(at(24, 26)); move(10, 10); timer()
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
move(at(24, 26))
assert(not fade.timer.running and captured() and overlay.data:find("\\1a&H00&", 1, true), "fade not stopped")
move(10, 10); timer()
now = 20.5
fade.tick()
assert(not fade.timer.running and not overlay.shown, "fade never ends")

-- The button under the pointer is highlighted, until a press is dragged off it.
reset()
move(at(130, 8)); local bare = drawn()
move(at(24, 26)); assert(drawn() == bare + 1, "no highlight")
down(); assert(drawn() == bare + 1, "no highlight while pressed")
move(at(60, 26)); assert(drawn() == bare, "another button highlighted during a press")
up()

-- A slider drag that overshoots onto a button does not highlight it.
move(at(104, 26)); down(); move(at(148, 26))
assert(drawn() == bare, "button highlighted during a slider drag")
up()

-- fade_duration=0 hides at once.
reset(nil, 0)
move(at(24, 26)); move(10, 10); timer()
assert(not overlay.shown and not fade.timer.running)

local function fresh(saved) return reset(saved, 0, "round") end
local function has(str) return overlay.data:find(str, 1, true) ~= nil end
local function saved_in(path)
    local f = assert(io.open(path), "state not saved")
    local data = f:read("*a"); f:close()
    return data
end

reset(nil, 0, "other")
move(at(24, 26)); click(at(24, 26))
assert(last() == "cycle pause" and has("m 572.0 698.5 l"), "unknown style")
move(at(144, 26)); assert(has("Style: round"), "an unknown style did not fall back to round")
-- A removed look: a saved choice of it gives way to the option.
for _, removed in ipairs({ "iina", "uosc", "square", "soft", "color", "tint", "track", "glow",
    "corners", "flush", "ends", "mono" }) do
    for option, tip in pairs({ round = "Style: round", base = "Style: base" }) do
        reset('{"x":0.500000,"y":0.820000,"style":"' .. removed .. '"}', 0, option)
        move(at(144, 26)); assert(has(tip), "a removed style was loaded: " .. removed)
    end
end

fresh()
move(at(24, 24))
assert(has("01:40") and has("-15:00") and captured(), "panel not shown")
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
assert(not overlay.shown, "panel does not hide")

-- Slightly rounded corners, icons with sharp ones, and rounded icon frames.
fresh()
move(at(24, 24))
assert(has("m 572.0 698.5 l"), "panel corners are not slightly rounded")
-- The pause bar's first vertex (icon grid 5,3 in the box at 578+6, 708.5+6).
assert(has("m 587.6 716.2"), "icons have rounded corners")
-- The fullscreen icon's lines reach (22,2) of the grid, pointed. The frames are
-- as large, curved from 1.8 before their corners: the top edge (y 2) of each ends
-- at x 19.45. Their buttons' icons start at x 707, 743 and 779, the fullscreen
-- one's at 995, all at y 713.5.
assert(has("1015.2 715.3"), "the fullscreen icon moved")
for _, edge in ipairs({ { "724.8", "727.2" }, { "760.8", "763.2" }, { "796.8", "799.2" } }) do
    assert(has(edge[1] .. " 715.3"), "a frame differs: " .. edge[1])
    assert(not has(edge[2] .. " 715.3"), "a frame's corner is pointed: " .. edge[2])
end
-- The style button is as large as the others, so is its highlight: the pointer
-- in the corner of a 32 unit button is on it.
move(at(133, 11))
assert(has("m 703.0 707.5 l 733.0 707.5") and has("Style: round"), "style button is smaller than the others")
assert(not overlay.data:find("nan", 1, true), "broken path")

-- Icons stay white under the pointer and while pressed; only the highlight
-- shows. The x of every button's middle.
local BUTTONS_X = { 24, 60, 148, 184, 220, 256, 328, 364, 400, 436 }
local function count(pattern) return select(2, overlay.data:gsub(pattern, "")) end
local function white() return count("\\1c&HFFFFFF&\\1a&H00&") end
local function highlighted() return has("\\1c&HFFFFFF&\\1a&HD7&") end
-- The end lines are the only shapes at alpha A0.
local function lines() return count("\\1a&HA0&") end
-- The line along the timeline's bottom (y 777.5), 4 units high with the panel's
-- corners, alpha B9 hex.
local function base()
    return has("\\1c&HFFFFFF&\\1a&HB9&\\p1}m 572.0 773.5 l 1028.0 773.5")
        and has("1028.0 777.5 l 572.0 777.5 b 570.9 777.5 570.0 776.6 570.0 775.5")
end
local function red() return has("\\1c&H0000FF&\\1a&H00&") end
for _, style in ipairs({ "round", "base" }) do
    reset(nil, 0, style)
    -- The position line is red also without the pointer, and it is all the colour.
    move(at(130, 8))
    local function coloured() return count("\\1c&H") - count("\\1c&HFFFFFF&") - count("\\1c&H1E1A1A&")
        - count("\\1c&HA0A0A0&") end
    assert(overlay.shown and red() and coloured() == 1 and not highlighted(), style .. ": at rest")
    local plain = white()
    for _, x in ipairs(BUTTONS_X) do
        move(at(x, 26))
        -- The style button's tip adds its text.
        local tip = x == 148 and 1 or 0
        assert(overlay.shown and highlighted(), style .. " at " .. x .. ": no highlight")
        assert(white() == plain + tip and coloured() == 1, style .. " at " .. x .. ": an icon changed colour")
        down()
        -- The volume slider takes no press here: every x is a button.
        assert(pressed and white() == plain + tip and coloured() == 1, style .. " at " .. x .. ": pressed")
        move(at(130, 8)); assert(overlay.shown and coloured() == 1, style .. " at " .. x .. ": dragged off")
        up()
    end
    assert(not overlay.data:find("nan", 1, true), "broken path")

    -- Only with the pointer at the timeline or during a seek drag it shows where
    -- it starts and ends: two upright lines in "round", a line along the bottom
    -- in "base". Nothing fills the timeline.
    reset(nil, 0, style)
    move(at(130, 8))
    assert(overlay.shown and lines() == 0 and not base(), style .. ": timeline marks without the pointer")
    local function marked()
        return lines() == (style == "round" and 2 or 0) and base() == (style == "base")
    end
    local function filled() return has("m 572.0 747.5 l 1028.0 747.5") end
    move(at(230, 66))
    assert(marked() and not filled() and red() and coloured() == 1, style .. ": timeline marks, " .. lines() .. " upright")
    if style == "round" then
        -- From the timeline's top (747.5) down into the panel's rounded corner.
        for _, path in ipairs({
            "m 570.0 747.5 l 571.2 747.5 571.2 777.3 b 570.5 777.0 570.0 776.3 570.0 775.5",
            "m 1030.0 747.5 l 1028.8 747.5 1028.8 777.3 b 1029.5 777.0 1030.0 776.3 1030.0 775.5" }) do
            assert(has(path), "no end line at " .. path)
        end
    end
    local sent = #commands
    down(); move(at(130, 8))
    assert(pressed and #commands > sent and commands[#commands][1] == "seek", style .. ": no seek drag")
    assert(marked() and not filled() and red(), style .. ": timeline marks during a seek drag")
    up()
    assert(overlay.shown and lines() == 0 and not base(), style .. ": timeline marks stay after the drag")
end

-- The volume slider has one background, the same at every level: nothing but it
-- and the opaque line in its box (x 655..693), white, alpha ED hex.
for _, level in ipairs({ 0, 50, 100 }) do
    reset(nil, 0)
    props.volume = level
    move(at(130, 8))
    local backgrounds = select(2, overlay.data:gsub("\\1a&HED&", ""))
    assert(overlay.shown and backgrounds == 1
        and has("\\1c&HFFFFFF&\\1a&HED&\\p1}m 657.0 712.5 l 691.0 712.5"),
        "volume " .. level .. " background: " .. backgrounds)
    -- No other fill starts at the box's left edge: none up to the level.
    assert(not has("\\p1}m 657.0 712.5 l " .. string.format("%.1f", 653 + 38 * level / 100)) or level == 100,
        "volume " .. level .. ": the background is filled up to the level")
end

-- Its chapter marks show only with the pointer at the timeline, inside it.
fresh()
props["chapter-list"] = { { time = 0 }, { time = 500 } }
move(at(130, 8))
local unmarked = drawn()
move(at(100, 60))
-- The mark, the hover line, the preview's background and the two end lines.
assert(drawn() == unmarked + 5, "chapter marks: " .. drawn() - unmarked)
-- Halfway along the timeline, from its top edge (y 747.5) down.
assert(has("m 799.2 747.5 l 800.8 747.5") and has("l 800.8 756.5"), "uosc mark not inside the timeline")
-- They stay while a seek drag leaves the timeline.
down(); overlay.data = ""; move(at(130, 8))
assert(has("m 799.2 747.5 l 800.8 747.5"), "marks gone during a seek drag")
up()

-- The panel is dragged by its background.
local p = fresh()
move(at(4, 4)); down(); move(at(4 - 100, 4)); up()
assert(saved_in(p):find('"x":0.437500', 1, true), saved_in(p))

-- The style button names the style, switches, and the choice is saved.
p = reset(nil, 0)
move(at(144, 26))
assert(has("Style: round"), "no tip on the style button")
click(at(144, 26))
assert(saved_in(p):find('"style":"base"', 1, true), "base not saved")
-- The pointer has not moved: the button is still under it.
assert(has("Style: base"), "not switched to base")
click(at(144, 26))
assert(saved_in(p):find('"style":"round"', 1, true), "round not saved")
assert(has("Style: round"), "not switched to round")
move(at(24, 26))
assert(not has("Style: "), "the tip stays after the pointer left the button")

-- Every corner of the button switches and stays on the button.
for _, corner in ipairs({ { 133, 11 }, { 163, 11 }, { 133, 41 }, { 163, 41 } }) do
    reset(nil, 0)
    move(at(corner[1], corner[2])); click(at(corner[1], corner[2]))
    assert(has("Style: base"), "button moved away: " .. corner[1] .. "," .. corner[2])
end

reset('{"x":0.500000,"y":0.820000,"style":"base"}', 0)
move(at(144, 26)); assert(has("Style: base"), "saved style not loaded")
reset('{"x":0.500000,"y":0.820000,"style":"round"}', 0, "base")
move(at(144, 26)); assert(has("Style: round"), "option won over the saved style")

-- A save writes only what changed: another player's other field stays.
p = reset(nil, 0)
move(at(130, 8)); down(); move(at(30, 8)); up()
assert(saved_in(p):find('"x":', 1, true) and not saved_in(p):find("style", 1, true),
    "style saved without a choice")
local function other_player(path, data)
    local f = assert(io.open(path, "w")); f:write(data); f:close()
end
p = reset(nil, 0)
other_player(p, '{"x":0.500000,"y":0.820000,"style":"base"}')
move(at(130, 8)); down(); move(at(30, 8)); up()
local kept = saved_in(p)
assert(kept:find('"x":0.437500', 1, true) and kept:find('"style":"base"', 1, true), kept)
-- Nor does an earlier choice of this player replace a later one of another.
p = reset(nil, 0)
click(at(144, 26)); click(at(144, 26))
other_player(p, '{"x":0.500000,"y":0.820000,"style":"base"}')
move(at(130, 8)); down(); move(at(30, 8)); up()
kept = saved_in(p)
assert(kept:find('"x":0.437500', 1, true) and kept:find('"style":"base"', 1, true), "an earlier choice won: " .. kept)
p = reset(nil, 0)
other_player(p, '{"x":0.250000,"y":0.250000}')
click(at(144, 26))
assert(saved_in(p) == '{"x":0.250000,"y":0.250000,"style":"base"}', saved_in(p))

print("ok")
