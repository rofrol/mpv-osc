-- Run from the repository root: luajit tests/test.lua
-- Drives iina-osc.lua against a fake `mp` through mouse events only.

local commands, props, observers, handlers, messages, keys, areas, timer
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
    function mp.get_property(n) return props[n] end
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
    areas = {}
    function mp.set_mouse_area(x0, y0, x1, y1, section) areas[section] = { x0, y0, x1, y1 } end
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
    for _, a in pairs(areas) do
        if a[3] > a[1] and m.x >= a[1] and m.x <= a[3] and m.y >= a[2] and m.y <= a[4] then return true end
    end
    return false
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
assert(areas["iina-osc"][3] == 0, "hidden panel captures nothing")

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
assert(fade.timer.running and overlay.shown and areas["iina-osc"][3] == 0, "no fade")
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

-- An unknown style is the IINA one.
reset(nil, 0, "other")
move(at(232, 26)); click(at(232, 26)); assert(last() == "cycle pause", last())

-- uosc style in the 1600x900 window: the timeline is y 860..900, the buttons
-- are y 820..852, the volume slider is x 1552..1592, y 330..530.
local function uosc(fade_duration) return reset(nil, fade_duration or 0, "uosc") end
local function has(str) return overlay.data:find(str, 1, true) ~= nil end

-- Elements show by the pointer's distance; away from them a windowed player
-- keeps only the progress line, and a fullscreen one nothing.
uosc()
move(800, 300)
assert(overlay.shown and not has("01:40") and drawn() == 2, "progress line only")
assert(not captured(), "hidden elements capture nothing")
move(800, 880)
assert(has("01:40") and has("-15:00") and captured(), "timeline near the pointer")
timer()
assert(has("01:40"), "uosc hid by time")
move(800, 740)
assert(has("01:40") and not has("\\1c&HFFFFFF&\\1a&H00&}01:40"), "not partly faded")
props.fullscreen = true
move(800, 300)
assert(overlay.shown and drawn() == 0, "progress line in fullscreen")

-- A click anywhere on the timeline seeks there.
uosc()
click(400, 880); assert(last() == "seek 25 absolute-percent+exact", last())
click(1560, 880); assert(last() == "seek 97.5 absolute-percent+exact", last())

-- The buttons; the gap between them stays the video's.
local p5 = uosc()
click(24, 836); assert(last() == "cycle pause", last())
click(1432, 836); assert(last() == "playlist-prev", last())
click(1500, 836); assert(last() == "playlist-next", last())
click(1576, 836); assert(last() == "cycle fullscreen", last())
move(800, 836); assert(not captured(), "gap between the buttons captured")
assert(not io.open(p5), "uosc saved a position")

-- The volume slider is vertical.
uosc()
click(1572, 330); assert(props.volume == 100, props.volume)
click(1572, 480); assert(props.volume == 25, props.volume)
click(1572, 550); assert(last() == "cycle mute", last())

-- The title and playlist position show at the top without a window border.
uosc()
props["media-title"], props["playlist-count"], props["playlist-pos-1"] = "Some film", 3, 2
move(400, 10); assert(not has("Some film"), "title under a window border")
props.border = false
move(401, 10); assert(has("Some film") and has("2/3"))

-- Leaving the window fades what was shown.
uosc(0.2)
now = 40
move(800, 880); leave()
now = 40.1
fade.tick()
assert(has("01:40") and not captured(), "no fade out")
now = 40.3
fade.tick()
assert(not has("01:40") and drawn() == 2, "fade never ends")

-- The progress line goes when the stream no longer has a length.
uosc()
move(800, 300); leave()
assert(overlay.shown and drawn() == 2, "no progress line after leaving")
props.duration = nil
observers.duration("duration", nil)
assert(not overlay.shown, "stale progress line")

-- Leaving the window during a fullscreen switch hides uosc at once.
uosc()
now = 50
move(800, 880)
assert(has("01:40") and captured(), "not shown before the switch")
observers.fullscreen("fullscreen", false)
leave()
assert(not has("01:40"), "kept after leaving during a switch")

-- A drag released outside the window leaves nothing shown.
uosc()
move(800, 880); down()
assert(has("01:40"), "not shown while dragging")
leave(); up()
assert(not has("01:40") and drawn() == 2, "shown after a release outside")

-- A thumbnail taller than the room above the controls stays on screen.
uosc()
messages["thumbfast-info"]('{"width":200,"height":900}')
move(800, 880)
assert(commands[#commands][3] == "thumb" and commands[#commands][6] >= 0, "thumbnail above the window")

-- The button switches the style, which is saved and wins over the option.
local function saved_in(path)
    local f = assert(io.open(path), "style not saved")
    local data = f:read("*a"); f:close()
    return data
end
local p6 = reset(nil, 0)
click(at(144, 26))
assert(saved_in(p6):find('"style":"uosc"', 1, true), "uosc not saved")
move(800, 880)
assert(has("-15:00"), "not switched to uosc")
click(1534, 836)
assert(saved_in(p6):find('"style":"iina"', 1, true), "iina not saved")
move(1576, 836)
assert(not captured(), "uosc areas left after the switch")
move(at(232, 26))
click(at(232, 26)); assert(last() == "cycle pause" and has("16:40"), "not switched back to iina")

reset('{"x":0.500000,"y":0.820000,"style":"uosc"}', 0)
move(800, 880); assert(has("-15:00"), "saved style not loaded")
reset('{"x":0.500000,"y":0.820000,"style":"iina"}', 0, "uosc")
move(at(232, 26)); assert(has("16:40") and not has("-15:00"), "option won over the saved style")

-- Moving the panel does not pin the option's style.
local p7 = reset(nil, 0)
move(at(130, 8)); down(); move(at(30, 8)); up()
local moved = saved_in(p7)
assert(moved:find('"x":', 1, true) and not moved:find("style", 1, true), "style saved without a choice")

-- A player without its own choice keeps the one another player saved.
local p8 = reset(nil, 0)
local other = assert(io.open(p8, "w"))
other:write('{"x":0.500000,"y":0.820000,"style":"uosc"}')
other:close()
move(at(130, 8)); down(); move(at(30, 8)); up()
local kept_style = saved_in(p8)
assert(kept_style:find('"x":0.437500', 1, true) and kept_style:find('"style":"uosc"', 1, true), kept_style)

-- Nor does an earlier choice of this player replace a later one of another.
local p9 = reset(nil, 0)
click(at(144, 26)); move(800, 880); click(1534, 836)
other = assert(io.open(p9, "w"))
other:write('{"x":0.500000,"y":0.820000,"style":"uosc"}')
other:close()
move(at(130, 8)); down(); move(at(30, 8)); up()
local later = saved_in(p9)
assert(later:find('"x":0.437500', 1, true) and later:find('"style":"uosc"', 1, true), later)

-- The button keeps the position another player saved.
local p10 = reset(nil, 0)
other = assert(io.open(p10, "w"))
other:write('{"x":0.250000,"y":0.250000}')
other:close()
click(at(144, 26))
local placed = saved_in(p10)
assert(placed == '{"x":0.250000,"y":0.250000,"style":"uosc"}', placed)

print("ok")
