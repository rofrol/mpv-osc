-- Run from the repository root: luajit tests/test.lua
-- Drives iina-osc.lua against a fake `mp` through mouse events only.

local commands, props, observers, handlers, messages, sections, order, areas, timer
local said
local now = 0
local fade
local overlay
local sub_overlay -- the subtitle panel's
local shuttle -- the drag's
local events
local refuses

local function reset(saved, fade_duration)
    commands, observers, handlers, messages, areas = {}, {}, {}, {}, {}
    props = { duration = 1000, ["time-pos"] = 100, volume = 50, ["volume-max"] = 100,
        pause = false }
    local path = os.tmpname()
    if saved then
        local f = assert(io.open(path, "w")); f:write(saved); f:close()
    else
        os.remove(path)
    end
    overlay = { update = function(self) self.shown = true end, remove = function(self) self.shown = false end }

    sub_overlay = { update = overlay.update, remove = overlay.remove }
    -- libass measures: a line is 10 wide per byte of text, as high as its size.
    local measure = { update = function(self)
        local x, y = self.data:match("\\pos%(([%d.]+),([%d.]+)%)")
        local body = self.data:match("^%b{}(.*)$")
        local width, height = 0, 0
        for line in (body .. "\\N"):gmatch("(.-)\\N") do
            local size, str = line:match("^{\\fs([%d.]+)[^}]*}(.*)$")
            width, height = math.max(width, 10 * #str), height + tonumber(size)
        end
        return { x0 = x - width / 2, y0 = y - height, x1 = x + width / 2, y1 = tonumber(y) }
    end }
    shuttle = { update = overlay.update, remove = overlay.remove }
    local overlays = { overlay, sub_overlay, measure, shuttle }
    local mp = {}
    function mp.create_osd_overlay() return table.remove(overlays, 1) end
    function mp.get_property(n, d) if props[n] == nil then return d end return tostring(props[n]) end
    function mp.get_time() return now end
    function mp.get_osd_size() return 1600, 900 end
    function mp.get_property_number(n, d) return tonumber(props[n]) or d end
    function mp.osd_message(m) said = m end
    function mp.get_property_bool(n, d) if props[n] == nil then return d end return props[n] end
    function mp.get_property_native(n) return props[n] end
    -- Like mpv 0.42, which silently keeps a track that the other one shows.
    local OTHER = { sid = "secondary-sid", ["secondary-sid"] = "sid" }
    function mp.set_property_number(n, v)
        if OTHER[n] and tonumber(props[OTHER[n]]) == v then return true end
        props[n] = v
        return true
    end
    function mp.set_property_bool(n, v) props[n] = v end
    function mp.set_property(n, v) props[n] = v end
    function mp.command_native() return path end
    function mp.observe_property(n, _, f) observers[n] = f end
    function mp.register_script_message(n, f) messages[n] = f end
    events = {}
    function mp.register_event(n, f) events[n] = f end
    function mp.add_key_binding(key, name, f, flags)
        if name == "dual-subs" then assert(key == "n", "dual subtitles key: " .. tostring(key)) end
        local wants = name == "left" or name == "bar-left" or name == "sub-left" or name == "drag"
            or name:match("^wheel") ~= nil
        assert(wants == ((flags and flags.complex) == true), name)
        handlers[name] = f
    end
    function mp.get_script_name() return "iina_osc" end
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
    sections, order = {}, {}
    function mp.commandv(...)
        local a = { ... }
        if a[1] == "define-section" then
            local keys = {}
            for key, name in a[3]:gmatch("(%S+) script%-binding iina_osc/(%S+)") do keys[key] = name end
            sections[a[2]] = { keys = keys }
            if a[2] == "iina-osc-drag" then areas[a[2]] = { -1, -1, 1e9, 1e9 } end
        elseif a[1] == "enable-section" then
            sections[a[2]].enabled = true
            order[#order + 1] = a[2]
        else
            commands[#commands + 1] = a
        end
        return not (refuses and a[1] == "seek")
    end

    package.loaded["mp"] = mp
    package.loaded["mp.msg"] = { warn = function() end, error = function() end }
    package.loaded["mp.options"] = { read_options = function(o)
        o.fade_duration = fade_duration or o.fade_duration
    end }
    package.loaded["mp.utils"] = {
        parse_json = function(s)
            local x, y = s:match('"x":([%d.]+),"y":([%d.]+)')
            local vx, vy = s:match('"vx":([%d.]+),"vy":([%d.]+)')
            if x then
                return { x = tonumber(x), y = tonumber(y), vx = tonumber(vx), vy = tonumber(vy),
                    style = s:match('"style":"(%a+)"'), snap = s:match('"snap":"(%a+)"'),
                    sx = tonumber(s:match('"sx":([%d.]+)')), sy = tonumber(s:match('"sy":([%d.]+)')), chapters = ({ ["true"] = true, ["false"] = false })[s:match('"chapters":(%a+)')] }
            end
            local w, h = s:match('"width":(%d+),"height":(%d+)')
            if w then return { width = tonumber(w), height = tonumber(h) } end
        end,
        getpid = function() return 4242 end,
        format_json = function(t)
            assert(type(t.chapters) == "boolean", "chapters saved as a " .. type(t.chapters))
            for key in pairs(t) do
                assert(key == "x" or key == "y" or key == "vx" or key == "vy" or key == "chapters"
                    or key == "sx" or key == "sy" or key == "snap", "saved field: " .. key)
            end
            local place = t.sx and string.format(',"sx":%f,"sy":%f', t.sx, t.sy) or ""
            if t.snap then place = place .. ',"snap":"' .. t.snap .. '"' end
            return string.format('{"x":%f,"y":%f,"vx":%f,"vy":%f,"chapters":%s%s}', t.x, t.y, t.vx, t.vy,
                tostring(t.chapters), place)
        end,
    }
    dofile("iina-osc.lua")
    return path
end

-- With a 1600x900 window the unit is 1 px and the panel is 466x79 centred at
-- (800, 738), so its top left corner is (567, 698.5). `at` counts from its
-- buttons' origin, 3 in from that corner.
local function at(ux, uy) return 570 + ux, 698.5 + uy end
local function move(x, y)
    props["mouse-pos"] = { x = x, y = y, hover = true }
    observers["mouse-pos"]("mouse-pos", props["mouse-pos"])
end
-- Like mpv: a key reaches an enabled section only inside its mouse area, and the
-- section enabled last comes first.
local function routed()
    local m = props["mouse-pos"]
    for i = #order, 1, -1 do
        local a, section = areas[order[i]], sections[order[i]]
        if a and section and section.enabled and a[3] > a[1]
            and m.x >= a[1] and m.x <= a[3] and m.y >= a[2] and m.y <= a[4] then
            return section.keys
        end
    end
end
-- Whether a click is the panel's: not the one the whole picture takes.
local function captured()
    local keys = routed()
    return keys ~= nil and keys.MBTN_LEFT ~= "drag"
end
-- The handler of a key at the pointer.
local function key(name, event) return handlers[assert(routed(), name .. " reaches no section")[name]](event) end
local pressed, held
local function down()
    pressed = captured()
    if pressed then
        held = handlers[routed().MBTN_LEFT]
        held({ event = "down" })
    end
end
local function up(canceled)
    if pressed then held({ event = "up", canceled = canceled }) end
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
assert(areas["iina-osc"][3] == 0 and areas["iina-osc-volume"][3] == 0, "hidden panel captures nothing")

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
move(at(25, 26))
now = 12
leave()
assert(not overlay.shown, "panel stays after the pointer left")

-- An aborted press does nothing.
reset()
move(at(230, 26)); down(); up(true)
assert(#commands == 0, "canceled press acted")

-- Double-click resets the position although its second press began a drag.
local p2 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); key("MBTN_LEFT_DBL"); move(271, 195); up()
local f2 = assert(io.open(p2)); local after = f2:read("*a"); f2:close()
assert(after == '{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false}', after)

-- Buttons fire on release over the same button only.
click(at(230, 26)); assert(last() == "cycle pause", last())
local before = #commands
move(at(230, 26)); key("MBTN_RIGHT"); assert(#commands == before, "right click acted")
local count = #commands
move(at(230, 26)); down(); move(at(60, 26)); up()
assert(#commands == count, "released elsewhere")

-- A canceled drag goes back; a second press right after a drag does not reset.
local p3 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); move(500, 500); up(true)
click(170 + 230, 185.5 + 26); assert(last() == "cycle pause", "panel is back")
move(270, 195); down(); move(370, 195); up()
move(370, 195); down(); key("MBTN_LEFT_DBL"); up()
local f3 = assert(io.open(p3)); local kept = f3:read("*a"); f3:close()
assert(kept == '{"x":0.312500,"y":0.250000,"vx":0.970000,"vy":0.450000,"chapters":false}', kept)

-- The subtitle buttons open the menu of their own track.
reset()
move(at(24, 26))
click(at(24, 26)); assert(last() == "script-binding select/select-sid", last())
click(at(60, 26)); assert(last() == "script-binding select/select-secondary-sid", last())

-- A trackpad's fractional wheel step seeks a fraction.
reset()
move(at(230, 66)); key("WHEEL_UP", { event = "press", scale = 0.25 })
local seeks = {}
for _, c in ipairs(commands) do if c[1] == "seek" then seeks[#seeks + 1] = c[2] end end
assert(#seeks == 1 and seeks[1] == 2.5, tostring(seeks[1]))

-- A jittery click does not move the panel, so double-click still resets it.
local p4 = reset('{"x":0.250000,"y":0.250000}')
move(270, 195); down(); move(272, 195); up()
move(272, 195); down(); key("MBTN_LEFT_DBL"); up()
local f4 = assert(io.open(p4)); local reset_to = f4:read("*a"); f4:close()
assert(reset_to == '{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false}', reset_to)

-- The file ending mid-drag puts the panel back.
reset()
move(at(130, 8)); down(); move(at(130 - 200, 8)); observers["idle-active"]("idle-active", true)
move(at(400, 26)); assert(captured(), "panel is back where it was")

-- The timeline.
click(at(230, 66)); assert(last() == "seek 50 absolute-percent+exact", last())

-- A drag seeks exactly too: a keyframe seek would go back to the last keyframe.
reset()
move(at(230, 66)); down(); move(at(346.5, 66))
assert(pressed and last() == "seek 75 absolute-percent+exact", "drag: " .. last())
up()

-- Dragging the background moves the panel, clamps it and saves the position.
local path = reset()
move(at(130, 8)); down(); move(at(130 - 200, 8 - 300)); up()
local f = assert(io.open(path, "r"), "position saved")
local saved = f:read("*a"); f:close()
assert(saved == string.format('{"x":%f,"y":%f,"vx":0.970000,"vy":0.450000,"chapters":false}', 600 / 1600, 438 / 900), saved)
move(510, 404); down(); move(-500, -500); up()
f = assert(io.open(path)); saved = f:read("*a"); f:close()
assert(saved == string.format('{"x":%f,"y":%f,"vx":0.970000,"vy":0.450000,"chapters":false}', 233 / 1600, 39.5 / 900), saved)

-- The saved position is loaded: the play button follows the panel.
reset(string.format('{"x":%f,"y":%f}', 233 / 1600, 39.5 / 900))
click(230, 26); assert(last() == "cycle pause", last())

-- A click without movement saves nothing.
path = reset()
click(at(130, 8))
assert(not io.open(path), "nothing saved")

-- thumbfast is asked for a thumbnail on seek bar hover and cleared after.
reset()
messages["thumbfast-info"]('{"width":200,"height":100}')
move(at(113.5, 66))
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
    move(at(230, 26)); move(10, 10); timer()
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
move(at(230, 26)); move(10, 10); timer()
assert(fade.timer.running and overlay.shown and areas["iina-osc"][3] == 0 and areas["iina-osc-volume"][3] == 0, "no fade")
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
move(at(230, 26))
assert(not fade.timer.running and captured() and overlay.data:find("\\1a&H00&", 1, true), "fade not stopped")
move(10, 10); timer()
now = 20.5
fade.tick()
assert(not fade.timer.running and not overlay.shown, "fade never ends")

-- The button under the pointer is highlighted, until a press is dragged off it.
reset()
move(at(130, 8)); local bare = drawn()
-- The highlight and the tooltip's background.
move(at(230, 26)); assert(drawn() == bare + 2, "no highlight")
down(); assert(drawn() == bare + 2, "no highlight while pressed")
move(at(60, 26)); assert(drawn() == bare, "another button highlighted during a press")
up()

-- A slider drag that overshoots onto a button does not highlight it.
move(at(104, 66)); down(); move(at(60, 26))
assert(pressed and not overlay.data:find("\\1a&HD7&", 1, true), "button highlighted during a slider drag")
up()

-- fade_duration=0 hides at once.
reset(nil, 0)
move(at(230, 26)); move(10, 10); timer()
assert(not overlay.shown and not fade.timer.running)

local function fresh(saved) return reset(saved, 0) end
local function has(str) return overlay.data:find(str, 1, true) ~= nil end
local function saved_in(path)
    local f = assert(io.open(path), "state not saved")
    local data = f:read("*a"); f:close()
    return data
end

-- A state file of an earlier version names a style, which is ignored; its
-- position is kept, and the next save writes the position alone.
local old = reset('{"x":0.250000,"y":0.250000,"style":"round"}', 0)
click(170 + 230, 185.5 + 26); assert(last() == "cycle pause", "saved position lost: " .. last())
move(270, 195); down(); move(370, 195); up()
assert(saved_in(old) == '{"x":0.312500,"y":0.250000,"vx":0.970000,"vy":0.450000,"chapters":false}', saved_in(old))

fresh()
move(at(230, 24))
assert(has("01:40") and has("-15:00") and captured(), "panel not shown")
click(at(230, 24)); assert(last() == "cycle pause", last())
click(at(190, 24)); assert(last() == "playlist-prev", last())
click(at(270, 24)); assert(last() == "playlist-next", last())
click(at(436, 24)); assert(last() == "cycle fullscreen", last())
click(at(113.5, 66)); assert(last() == "seek 25 absolute-percent+exact", last())
move(at(230, 24)); timer()
assert(overlay.shown and captured(), "hidden while the pointer rests on it")
move(10, 10)
assert(not captured(), "captured away from the panel")
timer()
assert(not overlay.shown, "panel does not hide")

-- Slightly rounded corners, icons with sharp ones, and rounded icon frames.
fresh()
move(at(230, 24))
assert(has("m 569.0 698.5 l"), "panel corners are not slightly rounded")
-- The pause bar's first vertex (icon grid 5,3 in the box at 578+6, 708.5+6).
assert(has("m 791.2 713.2"), "icons have rounded corners")
-- The frames of the two subtitle icons are of one size, curved from 1.8 before
-- their corners: the top edge (y 2 of the grid) of each ends at x 19.45. Their
-- buttons' icons start at x 583 and 619, y 713.5.
for _, edge in ipairs({ { "600.8", "603.2" }, { "636.8", "639.2" } }) do
    assert(has(edge[1] .. " 715.3"), "a frame differs: " .. edge[1])
    assert(not has(edge[2] .. " 715.3"), "a frame's corner is pointed: " .. edge[2])
end
-- The fullscreen icon (from x 995), four corner brackets, shows the state: a
-- bracket's outer corner is at (2,2) of the grid outside fullscreen, and near
-- the middle, at (10,10), in it. It changes with the property, without the
-- pointer.
local function outwards() return has("996.8 715.3") and not has("1004.2 722.7") end
local function inwards() return has("1004.2 722.7") and not has("996.8 715.3") end
assert(outwards(), "brackets are not at the corners")
props.fullscreen = true
observers.fullscreen("fullscreen", true)
assert(overlay.shown and inwards(), "brackets do not turn inwards in fullscreen")
props.fullscreen = false
observers.fullscreen("fullscreen", false)
assert(outwards(), "brackets stay inwards")
assert(not overlay.data:find("nan", 1, true), "broken path")

-- Icons stay white under the pointer and while pressed; only the highlight
-- shows. The x of every button's middle.
local BUTTONS_X = { 230, 24, 60, 96, 190, 270, 328, 364, 400, 436 }
local function count(pattern) return select(2, overlay.data:gsub(pattern, "")) end
local function white() return count("\\1c&HFFFFFF&\\1a&H00&") end
local function highlighted() return has("\\1c&HFFFFFF&\\1a&HD7&") end
-- The line along the timeline's bottom (y 777.5), 4 units high with the panel's
-- corners, alpha B9 hex.
-- It parts before the red line, which stands at x 613.6 (100 s of 1000): a part
-- ends at x 608.6 and the next starts at x 618.6, each rounded by 2.
local function base()
    return has("\\1c&HFFFFFF&\\1a&HB9&\\p1}m 569.0 773.5 l 606.6 773.5")
        and has("\\1c&HFFFFFF&\\1a&HB9&\\p1}m 620.6 773.5 l 1031.0 773.5")
end
local function red() return has("\\1c&H0000FF&\\1a&H00&") end
-- The shapes and texts in a colour that is not one of the panel's greys.
local function coloured()
    return count("\\1c&H") - count("\\1c&HFFFFFF&") - count("\\1c&H1E1A1A&") - count("\\1c&HA0A0A0&") - count("\\1c&H808080&")
end
fresh()
-- The position line is red also without the pointer, and it is all the colour.
move(at(130, 8))
assert(overlay.shown and red() and coloured() == 1 and not highlighted(), "at rest")
local plain = white()
for _, x in ipairs(BUTTONS_X) do
    move(at(x, 26))
    assert(overlay.shown and highlighted(), "at " .. x .. ": no highlight")
    -- The one white element more is the tooltip's text.
    assert(white() == plain + 1 and coloured() == 1, "at " .. x .. ": an icon changed colour")
    down()
    assert(pressed and white() == plain + 1 and coloured() == 1, "at " .. x .. ": pressed")
    move(at(130, 8)); assert(overlay.shown and coloured() == 1, "at " .. x .. ": dragged off")
    assert(not overlay.data:find("nan", 1, true), "at " .. x .. ": broken path")
    up()
end

-- Only with the pointer at the timeline or during a seek drag a line along its
-- bottom shows where it starts and ends; nothing else marks or fills it.
fresh()
move(at(130, 8))
assert(overlay.shown and not base(), "timeline line without the pointer")
local function filled() return has("m 569.0 747.5 l 1031.0 747.5") or has("\\1a&HA0&") end
move(at(230, 66))
assert(base() and not filled() and red() and coloured() == 1, "no timeline line under the pointer")
local sent = #commands
down(); move(at(130, 8))
assert(pressed and #commands > sent and commands[#commands][1] == "seek", "no seek drag")
assert(base() and not filled() and red(), "no timeline line during a seek drag")
up()
assert(overlay.shown and not base(), "timeline line stays after the drag")
-- The red line always reaches the panel's bottom (y 777.5), also through the gap
-- in the line along the bottom.
local function red_low()
    local low = 0
    for y in overlay.data:match("\\1c&H0000FF&[^\n]*\\p1}([^\n{]*)"):gmatch("[%d.]+ ([%d.]+)") do
        low = math.max(low, tonumber(y))
    end
    return low
end
assert(red_low() == 777.5, "the red line at rest reaches down to " .. red_low())
move(at(230, 66))
assert(base() and red_low() == 777.5, "the red line reaches down to " .. red_low())

-- The volume slider has one background, the same at every level: nothing but it
-- and the opaque line in its track (x 1540..1564), white, alpha ED hex.
for _, level in ipairs({ 0, 50, 100 }) do
    reset(nil, 0)
    props.volume = level
    move(at(130, 8))
    local backgrounds = select(2, overlay.data:gsub("\\1a&HED&", ""))
    assert(overlay.shown and backgrounds == 1
        and has("\\1c&HFFFFFF&\\1a&HED&\\p1}m 1542.0 373.5 l 1562.0 373.5"),
        "volume " .. level .. " background: " .. backgrounds)
end
-- The panel has no volume control: the wheel changes nothing over it.
fresh()
for x = 8, 452, 12 do
    move(at(x, 26)); key("WHEEL_UP", { event = "press" })
end
assert(#commands == 0, "the panel changes the volume: " .. last())

-- Chapter marks are off at first: at the timeline only the hover line, the
-- preview's background and the bottom line come on.
local chaptered = fresh()
props["chapter-list"] = { { time = 0 }, { time = 500 } }
move(at(130, 8))
local unmarked = drawn()
move(at(100, 60))
assert(drawn() == unmarked + 4, "marks while off: " .. drawn() - unmarked)
-- Their button turns them on and is saved; it is grey while they are off.
move(at(130, 8))
-- The icon is the only grey drawing; EN and PL are texts.
local marks_path = overlay.data:match("\\1c&H808080&\\1a&H00&\\p1}(m [^\n{]+)")
assert(marks_path, "the button is not grey at first")
local function grey_marks()
    return has("\\1c&H808080&\\1a&H00&\\p1}" .. marks_path)
end
click(at(364, 26))
move(at(130, 8))
assert(not grey_marks() and has("\\1c&HFFFFFF&\\1a&H00&\\p1}" .. marks_path), "the button stays grey")
move(at(364, 26))
assert(saved_in(chaptered):find('"chapters":true', 1, true), "choice not saved: " .. saved_in(chaptered))
assert(has("}Hide chapter marks"), "no tooltip of the state")
move(at(100, 60))
-- The mark, the hover line, the preview's background and the bottom line's two parts.
assert(drawn() == unmarked + 5, "chapter marks: " .. drawn() - unmarked)
-- Halfway along the timeline, from its top edge (y 747.5) down.
assert(has("m 799.2 747.5 l 800.8 747.5") and has("l 800.8 756.5"), "uosc mark not inside the timeline")
-- They stay while a seek drag leaves the timeline.
down(); overlay.data = ""; move(at(130, 8))
assert(has("m 799.2 747.5 l 800.8 747.5"), "marks gone during a seek drag")
up()
-- The choice is loaded again, and the button turns the marks off.
chaptered = reset('{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":true}', 0)
props["chapter-list"] = { { time = 0 }, { time = 500 } }
move(at(100, 60))
assert(has("m 799.2 747.5 l 800.8 747.5"), "saved choice of the chapter marks ignored")
assert(has("\\1c&HFFFFFF&\\1a&H00&\\p1}" .. marks_path), "the loaded choice leaves the button grey")
move(at(130, 8)); click(at(364, 26)); move(at(100, 60))
assert(drawn() == unmarked + 4 and not has("m 799.2 747.5 l 800.8 747.5"), "the button does not turn the marks off")
assert(saved_in(chaptered):find('"chapters":false', 1, true), "off not saved: " .. saved_in(chaptered))
move(at(364, 26))
assert(has("}Show chapter marks"), "no tooltip after turning off")
move(at(130, 8))
assert(grey_marks(), "the button does not turn grey again")

-- The panel is dragged by its background.
local p = fresh()
move(at(4, 4)); down(); move(at(4 - 100, 4)); up()
assert(saved_in(p):find('"x":0.437500', 1, true), saved_in(p))

-- The button and the key show the Polish track at the bottom and the English
-- one at the top, and turn both off when used again.
fresh()
local TRACKS = {
    { type = "audio", id = 9, lang = "pol" },
    { type = "sub", id = 1, lang = "pol", forced = true },
    { type = "sub", id = 2, lang = "eng", ["hearing-impaired"] = true },
    { type = "sub", id = 3, lang = "pl" },
    { type = "sub", id = 4, lang = "en-US" },
    { type = "sub", id = 5, lang = "fre" },
}
props["track-list"] = TRACKS
local function subs()
    return string.format("%s %s %s %s", tostring(props.sid), tostring(props["secondary-sid"]),
        tostring(props["sub-pos"]), tostring(props["secondary-sub-pos"]))
end
local function hidden() return props["sub-visibility"] == false and props["secondary-sub-visibility"] == false end
local function visible() return props["sub-visibility"] == true and props["secondary-sub-visibility"] == true end
handlers["dual-subs"]()
assert(subs() == "3 4 nil nil", "dual key on: " .. subs())
assert(hidden(), "mpv's own subtitles show beside the panel")
said = nil
handlers["dual-subs"]()
assert(subs() == "no no nil nil" and said == "Subtitles off", "second press leaves subtitles: " .. subs())
assert(visible(), "subtitles left hidden")
-- Both shown by mpv itself are not "on": the button moves them into the panel.
props.sid, props["secondary-sid"] = 3, 4
handlers["dual-subs"]()
assert(subs() == "3 4 nil nil" and hidden(), "shown subtitles turned off: " .. subs())
-- The languages the other way round are swapped.
props.sid, props["secondary-sid"] = 4, 3
handlers["dual-subs"]()
assert(subs() == "3 4 nil nil", "swapped tracks: " .. subs())
-- With one language missing the other still shows, and it is said.
fresh()
props["track-list"] = { { type = "sub", id = 7, lang = "pol" } }
said = nil
handlers["dual-subs"]()
assert(subs() == "7 no nil nil" and hidden() and said == "No subtitles in en,eng", "one language: " .. subs())
handlers["dual-subs"]()
assert(subs() == "no no nil nil" and visible(), "one language stays on: " .. subs())
-- With neither nothing changes.
fresh()
props["track-list"] = { { type = "sub", id = 5, lang = "fre" }, { type = "sub", id = 6 } }
props.sid = 5
handlers["dual-subs"]()
assert(subs() == "5 nil nil nil" and said == "No subtitles in pl,pol or en,eng", "no language: " .. subs())

-- Each language has a button of its own, white while its subtitles show, else
-- grey, and never filled.
fresh()
props["track-list"] = TRACKS
local function label_colour(label)
    return overlay.data:match("\\1c&H(%x+)&\\1a&H%x+&}" .. label .. "%f[%z\n]")
end
for _, name in ipairs({ "sid", "secondary-sid", "sub-visibility", "secondary-sub-visibility", "track-list" }) do
    assert(observers[name], "no redraw on " .. name)
end
move(at(132, 34))
local idle_pl, idle_en = label_colour("PL"), label_colour("EN")
local function elements() return select(2, overlay.data:gsub("\n", "")) end
local idle_elements = elements()
assert(idle_pl == "808080" and idle_en == "808080", "language buttons not grey")
click(at(132, 34))
assert(subs() == "3 nil 100 nil", "PL button on: " .. subs())
observers.sid()
assert(label_colour("PL") == "FFFFFF" and label_colour("EN") == "808080", "PL button not lit")
assert(elements() == idle_elements, "a lit button is filled")
click(at(132, 18))
assert(subs() == "3 4 100 0", "EN button on: " .. subs())
observers["secondary-sid"]()
assert(label_colour("EN") == "FFFFFF", "EN button not lit")
click(at(132, 34))
assert(subs() == "no 4 100 0", "PL button off: " .. subs())
observers.sid()
assert(label_colour("PL") == idle_pl, "PL button stays lit")
-- A track the other place holds moves over.
props.sid, props["secondary-sid"] = 4, "no"
click(at(132, 18))
assert(subs() == "no 4 100 0", "track not moved: " .. subs())
fresh()
props["track-list"] = {}
said = nil
move(at(132, 34))
click(at(132, 34))
assert(said == "No subtitles in pl,pol", "missing language: " .. tostring(said))

-- A button says what it does while the pointer is over it, and only then.
fresh()
local function tip(x) move(at(x, 26)); return overlay.data:match("}([%a][^\n{}]*)$") end
for x, label in pairs({ [230] = "Pause", [24] = "Subtitles", [60] = "Second subtitles",
        [328] = "Audio track", [96] = "Both in a panel: PL over EN (n)", [190] = "Previous file",
        [270] = "Next file", [364] = "Show chapter marks", [400] = "Playlist", [436] = "Fullscreen" }) do
    assert(tip(x) == label, "tooltip at " .. x .. ": " .. tostring(tip(x)))
end
move(at(4, 4))
assert(not has("Fullscreen") and not has("Pause"), "tooltip without a button under the pointer")
props.pause, props.mute, props.fullscreen = true, true, true
assert(tip(230) == "Play" and tip(436) == "Exit fullscreen", "tooltip of the state")
-- A press held on a button keeps its tooltip; dragged off, it has none.
down()
assert(has("Exit fullscreen"), "tooltip gone on a press")
move(at(4, 4))
assert(not has("Exit fullscreen"), "tooltip after dragging off")
up()

-- The vertical slider is a box of its own, as high as the panel: 48x79 with its
-- centre at (0.97, 0.45), so from (1528, 365.5); its track is x 1540..1564,
-- y 373.5..416.5, the mute button the same across, y 418.5..442.5.
local p5 = fresh()
move(at(130, 8))
assert(has("m 1530.0 365.5"), "no vertical slider")
assert(has("m 1540.0 394.0 l 1564.0 394.0"), "vertical level not at 50")
move(1552, 384.25)
assert(captured(), "vertical slider takes no clicks")
down()
assert(props.volume == 75, "vertical click: " .. tostring(props.volume))
move(900, 453); assert(props.volume == 0, "vertical drag to the bottom: " .. tostring(props.volume))
move(1552, 100); assert(props.volume == 100, "vertical drag past the top: " .. tostring(props.volume))
up()
assert(io.open(p5) == nil, "setting the volume saved a position")
move(1552, 400); key("WHEEL_UP", { event = "press" })
assert(last() == "add volume 2", "wheel over the vertical slider: " .. last())
move(1552, 430); key("WHEEL_DOWN", { event = "press" })
assert(last() == "add volume -2", "wheel over its mute button: " .. last())
click(1552, 430); assert(last() == "cycle mute", "vertical mute: " .. last())
props.mute = true
move(1552, 431); assert(has("}Unmute"), "vertical mute tooltip of the state")
props.mute = false
move(1552, 430)
assert(has("}Mute"), "no tooltip on the vertical mute button")
-- It stays under a resting pointer.
move(1536, 370); timer()
assert(overlay.shown and captured(), "hidden under the pointer")
-- A click mpv routed to it stays its own although the pointer has left it since.
do
    move(1536, 370)
    local click_bar = handlers[routed().MBTN_LEFT]
    props["mouse-pos"] = { x = 100, y = 100, hover = true }
    click_bar({ event = "down" })
    -- 50 to the left: the slider, centred at x 1552, goes to 1502.
    move(50, 100); click_bar({ event = "up" })
    local sent = #commands
    click(at(230, 26))
    assert(#commands == sent + 1 and last() == "cycle pause", "a click on the vertical slider dragged the panel: " .. last())
    move(1486, 370); assert(captured(), "the vertical slider did not follow its drag")
    -- The second press of a double-click drags no more.
    down(); up(); down(); key("MBTN_LEFT_DBL"); move(700, 370); up()
    move(1536, 370); assert(captured(), "the double-clicked slider was dragged on")
    -- A click on the panel whose pointer has moved onto the slider since stays
    -- the panel's, and the other way round, without pressing what is under it.
    move(at(230, 26))
    local click_panel = handlers[routed().MBTN_LEFT]
    props["mouse-pos"] = { x = 1552, y = 430, hover = true }
    sent = #commands
    click_panel({ event = "down" }); click_panel({ event = "up" })
    assert(#commands == sent, "a panel click pressed the slider: " .. last())
    move(1536, 370)
    local from_bar = handlers[routed().MBTN_LEFT]
    local x, y = at(230, 26)
    props["mouse-pos"] = { x = x, y = y, hover = true }
    from_bar({ event = "down" }); from_bar({ event = "up" })
    assert(#commands == sent, "a slider click pressed the panel: " .. last())
    move(1536, 370)
end
-- Dragged by its background, it moves alone and is remembered; a canceled drag
-- goes back, and a double-click resets it.
down(); move(736, 370); up()
assert(saved_in(p5) == '{"x":0.500000,"y":0.820000,"vx":0.470000,"vy":0.450000,"chapters":false}', saved_in(p5))
move(736, 370); down(); move(200, 600); up(true)
move(at(230, 26)); click(at(230, 26)); assert(last() == "cycle pause", "the panel moved: " .. last())
move(736, 370); assert(captured(), "a canceled drag stayed")
down(); up(); down(); key("MBTN_LEFT_DBL"); up()
assert(saved_in(p5) == '{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false}', saved_in(p5))
-- A saved place is restored.
reset('{"x":0.500000,"y":0.820000,"vx":0.470000,"vy":0.450000,"chapters":false}', 0)
move(736, 370); assert(captured(), "saved place of the vertical slider ignored")

-- Where the two boxes overlap, the slider takes the click.
reset('{"x":0.500000,"y":0.820000,"vx":0.360000,"vy":0.820000}', 0)
move(576, 717.25); down(); up()
-- The point is 32.25 of the track's 43 units above its bottom (y 749.5).
assert(math.abs(props.volume - 75) < 0.01, "the slider did not take the click: " .. props.volume)
assert(routed() == sections["iina-osc-volume"].keys, "the panel's section comes first")

-- A magnet docks it to a side of the panel (x 567..1033, y 698.5..777.5), its
-- centre then at 1057 on the right and 543 on the left. It is taken
-- by its background, 16 left of and 35 above its centre.
local function bar_area() local b = areas["iina-osc-volume"]; return string.format("%g %g %g %g", b[1], b[2], b[3], b[4]) end
local function panel_area() local b = areas["iina-osc"]; return string.format("%g %g %g %g", b[1], b[2], b[3], b[4]) end
local function drag(x0, y0, x1, y1) move(x0, y0); down(); move(x1, y1); up() end
local AT = '{"x":%f,"y":%f,"vx":%f,"vy":%f,"chapters":false%s}'
local function place(x, y, vx, vy, snap)
    return string.format(AT, x, y, vx, vy, snap and ',"snap":"' .. snap .. '"' or "")
end
local d = fresh()
move(at(130, 8))
drag(1536, 370, 1080, 703) -- 39 beside its place: free
assert(bar_area() == "1072 698.5 1120 777.5" and not saved_in(d):find("snap", 1, true), "docked from afar: " .. bar_area())
drag(1080, 703, 1051, 712) -- 10 and 9 off: docks
assert(bar_area() == "1033 698.5 1081 777.5", "not docked right: " .. bar_area())
assert(saved_in(d) == place(0.5, 0.82, 1057 / 1600, 0.82, "right"), "dock not saved: " .. saved_in(d))
-- They are one box, a faint line between them.
assert(has("m 569.0 698.5 l 1079.0 698.5") and has("m 1032.5 706.5"), "not one box")
-- Held by the slider after it docked, the pointer draws no level line over it.
move(1051, 702); down(); move(1052, 703)
assert(has("m 1032.5 706.5") and not has("m 1035.0 698.5"), "the docked slider has a background of its own")
move(1057, 722)
assert(captured() and has("m 1032.5 706.5") and not has("m 1045.0 721.5"), "a level line follows a drag")
up()
assert(has("m 1045.0 721.5"), "no level line under a resting pointer")
-- Docked, it goes where the panel goes.
drag(574, 702.5, 474, 502.5)
assert(panel_area() == "467 498.5 933 577.5" and bar_area() == "933 498.5 981 577.5",
    "not together: " .. panel_area() .. " / " .. bar_area())
-- At the window's edge the pair stays whole.
drag(474, 502.5, 1600, 502.5)
assert(panel_area() == "1086 498.5 1552 577.5" and bar_area() == "1552 498.5 1600 577.5",
    "pushed apart at the edge: " .. panel_area() .. " / " .. bar_area())
assert(saved_in(d):find('"x":0.824375', 1, true), "the panel's saved place is past its room: " .. saved_in(d))
-- Pulled by its own background it comes away.
drag(1565, 503, 900, 200)
assert(bar_area() == "887 195.5 935 274.5" and panel_area() == "1086 498.5 1552 577.5", "not pulled away: " .. bar_area())
assert(not saved_in(d):find("snap", 1, true), "still docked in the file")
-- On the left as well.
d = fresh()
move(at(130, 8))
drag(1536, 370, 519, 703)
assert(bar_area() == "519 698.5 567 777.5" and saved_in(d):find('"snap":"left"', 1, true), "not docked left: " .. bar_area())
assert(has("m 521.0 698.5 l 1031.0 698.5") and has("m 566.5 706.5"), "not one box on the left")
move(535, 703); down(); move(200, 200); up(true)
assert(bar_area() == "519 698.5 567 777.5", "a canceled pull undocked it: " .. bar_area())
-- A double-click on the panel keeps the dock, one on the slider ends it.
drag(574, 702.5, 674, 702.5)
assert(bar_area() == "619 698.5 667 777.5", "left side does not follow: " .. bar_area())
down(); up(); down(); key("MBTN_LEFT_DBL"); up()
assert(bar_area() == "519 698.5 567 777.5", "reset of the panel undocked: " .. bar_area())
move(535, 703); down(); up(); down(); key("MBTN_LEFT_DBL"); up()
assert(bar_area() == "1528 365.5 1576 444.5" and not saved_in(d):find("snap", 1, true), "reset keeps the dock: " .. bar_area())
-- A docked place is loaded.
d = fresh(place(0.5, 0.82, 0.97, 0.45, "left"))
move(at(130, 8))
assert(bar_area() == "519 698.5 567 777.5", "dock not loaded: " .. bar_area())
-- A saved place at an edge leaves room for the docked slider, on either side.
fresh(place(1, 0.82, 0.97, 0.45, "right")); move(at(130, 8))
assert(bar_area() == "1552 698.5 1600 777.5", "out of the window on the right: " .. bar_area())
fresh(place(0, 0.82, 0.97, 0.45, "left")); move(at(130, 8))
assert(bar_area() == "0 698.5 48 777.5", "out of the window on the left: " .. bar_area())
-- Docked, the mute tooltip stands above the panel, off both boxes.
fresh(place(0.5, 0.82, 0.97, 0.45, "right")); move(1057, 763)
assert(has("}Mute") and has("m 1039.0 676.5"), "the mute tooltip over the boxes")
-- A panel at a window's edge gives way to a slider brought to that edge.
for _, side in ipairs({ { x = 0, drop = 3, bar = "0 698.5 48 777.5", panel = "48 698.5 514 777.5" },
    { x = 1, drop = 1597, bar = "1552 698.5 1600 777.5", panel = "1086 698.5 1552 777.5" } }) do
    fresh(place(side.x, 0.82, 0.5, 0.45)); move(side.x == 0 and 230 or 1370, 750)
    drag(806, 370, side.drop, 703)
    assert(bar_area() == side.bar and panel_area() == side.panel,
        "no docking at the edge: " .. bar_area() .. " / " .. panel_area())
    -- Held there, it stays docked.
    move(side.drop, 703); down(); move(side.drop, 704); move(side.drop, 705); up()
    assert(bar_area() == side.bar, "came off the edge: " .. bar_area())
end
-- Nor a line on the timeline, where a dragged box passes over it.
fresh(); move(at(130, 8)); move(1536, 370); down(); move(700, 760)
assert(has("m 694.0 755.5") and not has("m 699.5 "), "a seek line follows a drag")
move(700, 500); up(); move(700, 760)
assert(has("m 699.5 "), "no seek line under a resting pointer")
-- Another window's dock, or its end of one, is kept by a save of something else.
for _, snap in ipairs({ "right", false }) do
    d = fresh()
    if not snap then d = fresh(place(0.5, 0.82, 0.97, 0.45, "left")) end
    local theirs = place(0.1, 0.2, 0.3, 0.4, snap)
    local f = assert(io.open(d, "w")); f:write(theirs); f:close()
    move(at(130, 8)); click(at(364, 26))
    assert(saved_in(d) == theirs:gsub('"chapters":false', '"chapters":true'), "the dock changed: " .. saved_in(d))
end

-- The level's number shows over the slider only while the pointer can change it:
-- over the slider (x 1528..1576, y 365.5..444.5) or dragging its level.
local function numbered(n) return (overlay.data .. "\n"):find("}" .. n .. "\n", 1, true) ~= nil end
fresh()
move(at(130, 8))
assert(overlay.shown and not numbered(50), "a number at rest")
move(1552, 380)
assert(numbered(50) and has("m 1537.0 343.5"), "no number over the slider")
move(1552, 430)
assert(has("}Mute") and not numbered(50), "a number on the mute button")
move(1552, 395); down(); move(900, 373.5); observers.volume("volume", props.volume)
assert(numbered(100), "no number while dragging the level")
up()
assert(overlay.shown and not numbered(100), "the number stays after the drag")
-- A seek drag carried over the slider shows none.
move(at(230, 66)); down(); move(1552, 380)
assert(pressed and overlay.shown and not numbered(100), "a number during a seek drag")
-- Nor does either slider draw its pointer line while the other is held.
assert(not has("m 1540.0 379.5"), "a level line during a seek drag")
move(at(230, 66)); assert(has("m 799.5 "), "a seek drag without its line")
up()
move(1552, 395); down(); move(700, 760)
assert(overlay.shown and not has("m 699.5 "), "a seek line during a level drag")
move(1552, 380); assert(has("m 1540.0 379.5"), "a level drag without its line")
up()
-- A drag of the box shows none.
fresh(); move(at(130, 8)); move(1536, 370); down(); move(1400, 370)
assert(has("m 1394.0 365.5") and not numbered(50), "a number on a dragged slider")
up()

-- The icon turns on both languages; EN stands over PL beside it.
fresh()
props["track-list"] = TRACKS
move(at(96, 26))
click(at(96, 26))
assert(subs() == "3 4 nil nil", "both button on: " .. subs())
click(at(96, 26))
assert(subs() == "no no nil nil", "both button off: " .. subs())
for y, label in pairs({ [18] = "EN subtitles at the top", [34] = "PL subtitles at the bottom" }) do
    move(at(132, y))
    assert(overlay.data:match("}([%a][^\n{}]*)$") == label, "tooltip at height " .. y)
end

-- Play is in the middle of the panel (x 800) and larger than the other icons:
-- its button is 40 units, its pause bars from y 713.25 to 735.75.
fresh()
move(at(130, 8))
assert(has("m 791.2 713.2") and has("735.8"), "play is not large in the middle")
click(at(211, 45)); assert(last() == "cycle pause", "play's corner: " .. last())

-- Another window may save while this one is open: a save writes what changed
-- here and keeps the rest of the file.
local THEIRS = '{"x":0.100000,"y":0.200000,"vx":0.300000,"vy":0.400000,"chapters":true}'
local function after_theirs(act)
    local file = fresh()
    local f = assert(io.open(file, "w")); f:write(THEIRS); f:close()
    act()
    return saved_in(file)
end
local function expect(name, act, wanted)
    local got = after_theirs(act)
    assert(got == wanted, name .. " overwrote the other window: " .. got)
end
local off = THEIRS:gsub("true", "false")
do
    local file = fresh()
    local f = assert(io.open(file, "w")); f:write(off); f:close()
    local rename, from = os.rename, nil
    os.rename = function(a, b) from = a; return rename(a, b) end
    move(at(130, 8)); click(at(364, 26))
    os.rename = rename
    assert(saved_in(file) == THEIRS, "the chapter button overwrote the other window: " .. saved_in(file))
    assert(from == file .. ".4242.tmp", "temporary file not this window's own: " .. tostring(from))
end
do
    local file = fresh()
    local f = assert(io.open(file, "w")); f:write("garbage"); f:close()
    move(at(130, 8)); click(at(364, 26))
    assert(saved_in(file) == '{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":true}',
        "an unreadable file is not replaced: " .. saved_in(file))
end
expect("turning on and off", function() move(at(130, 8)); click(at(364, 26)); click(at(364, 26)) end,
    '{"x":0.100000,"y":0.200000,"vx":0.300000,"vy":0.400000,"chapters":false}')
expect("a panel drag", function() move(at(4, 4)); down(); move(at(-96, 4)); up() end,
    '{"x":0.437500,"y":0.820000,"vx":0.300000,"vy":0.400000,"chapters":true}')
expect("a slider drag", function() move(at(130, 8)); move(1536, 370); down(); move(736, 370); up() end,
    '{"x":0.100000,"y":0.200000,"vx":0.470000,"vy":0.450000,"chapters":true}')
expect("a panel reset", function() move(at(4, 4)); down(); key("MBTN_LEFT_DBL"); up() end,
    '{"x":0.500000,"y":0.820000,"vx":0.300000,"vy":0.400000,"chapters":true}')
expect("a slider reset", function() move(at(130, 8)); move(1536, 370); down(); key("MBTN_LEFT_DBL"); up() end,
    '{"x":0.100000,"y":0.200000,"vx":0.970000,"vy":0.450000,"chapters":true}')

-- The subtitle panel: over each EN line a smaller PL line.
local function cue(pl, en)
    props["sub-text"], props["secondary-sub-text"] = pl, en
    observers["sub-text"]("sub-text", pl)
end
local function rows()
    local out = {}
    local body = sub_overlay.data:match("^%b{}([^\n]*)$")
    for row in (body .. "\\N"):gmatch("(.-)\\N") do
        local size, str = row:match("^{\\fs([%d.]+)[^}]*}(.*)$")
        out[#out + 1] = (tonumber(size) > 35 and "BIG " or "small ") .. str
    end
    return table.concat(out, " | ")
end
local function sub_area() return areas["iina-osc-subs"] end
-- The colour of the row that holds `text`.
local function tone(text) return sub_overlay.data:match("\\1c&H(%x+)&}" .. text) end
local function panel_on(saved)
    local file = fresh(saved)
    props["track-list"], props["sub-font-size"] = TRACKS, 34
    handlers["dual-subs"]()
    return file
end
local file = panel_on()
cue("", "")
assert(sub_overlay.shown == false, "a panel without a cue")
cue("Ala ma kota\nZosia ma psa", "Alice has a cat\nSophie has a dog")
assert(sub_overlay.shown and rows() == "small Ala ma kota | BIG Alice has a cat | small Zosia ma psa | BIG Sophie has a dog",
    "rows: " .. rows())
assert(tone("Alice") == "FFFFFF" and tone("Ala") == "B4B4B4", "PL is not dimmer than EN: " .. tostring(tone("Ala")))
-- 34 of 720 in a window 900 high is 42.5, as mpv's own; PL is 0.62 of it.
assert(sub_overlay.data:find("\\fs42.5\\1a&H00&\\1c&HFFFFFF&}Alice", 1, true) and sub_overlay.data:find("\\fs26.", 1, true),
    "sizes: " .. sub_overlay.data)
-- It looks as mpv's subtitles: nothing drawn behind the text, their colour and
-- outline, three quarters as opaque. mpv's "#AARRGGBB" is ASS's "BBGGRR", its
-- alpha turned round.
assert(not sub_overlay.data:find("\\p1", 1, true), "something drawn behind the subtitles")
assert(sub_overlay.data:find("\\bord3.8\\shad0\\3c&H000000&\\3a&H40&", 1, true), "outline: " .. sub_overlay.data)
props["sub-color"], props["sub-outline-color"], props["sub-outline-size"] = "#CC102030", "#B2405060", 2
observers["sub-color"]()
assert(tone("Alice") == "302010" and sub_overlay.data:find("\\1a&H33&", 1, true), "colour not mpv's: " .. sub_overlay.data)
assert(sub_overlay.data:find("\\bord2.5\\shad0\\3c&H605040&\\3a&H7A&", 1, true), "outline not mpv's: " .. sub_overlay.data)
assert(sub_overlay.data:find("\\1a&H33&\\1c&HB4B4B4&}Ala", 1, true), "PL not grey, as see-through as EN")
props["sub-color"], props["sub-outline-color"], props["sub-outline-size"] = nil, nil, nil
observers["sub-color"]()
-- Each setting is followed by itself: the outline's colour and size, the margin
-- (22 of 720 is 27.5 here) and the position.
props["sub-outline-color"] = "#FF112233"
observers["sub-outline-color"]()
assert(sub_overlay.data:find("\\3c&H332211&", 1, true), "outline colour not followed")
props["sub-outline-size"] = 4
observers["sub-outline-size"]()
assert(sub_overlay.data:find("\\bord5.0", 1, true), "outline size not followed")
props["sub-margin-y"] = 22
observers["sub-margin-y"]()
assert(sub_overlay.data:find("\\pos(800.0,872.5)", 1, true), "margin not followed: " .. sub_overlay.data)
props["sub-pos"] = 50
observers["sub-pos"]()
assert(sub_overlay.data:find("\\pos(800.0,422.5)", 1, true), "sub-pos not followed: " .. sub_overlay.data)
props["sub-outline-color"], props["sub-outline-size"], props["sub-margin-y"], props["sub-pos"] = nil, nil, nil, 100
observers["sub-pos"]()
-- The box holds the text with a margin; the text's bottom is where mpv's
-- subtitles stand, 34 of 720 above the window's, and the box 4.25 under it.
local a = sub_area()
assert(math.abs(a[4] - 861.75) < 0.01 and a[1] < 800 - 80 and a[3] > 800 + 80 and a[2] < 864 - 142, "panel box: " .. table.concat(a, " "))
cue("jeden dwa trzy cztery", "one two\nthree four")
assert(rows() == "small jeden dwa | BIG one two | small trzy cztery | BIG three four", "dealt: " .. rows())
cue("raz\ndwa\ntrzy", "all of it")
assert(rows() == "small raz dwa trzy | BIG all of it", "joined: " .. rows())
cue("", "only {this}")
assert(rows():match("^BIG only \\") and not rows():match("small"), "EN alone: " .. rows())
cue("tylko to", "")
assert(rows() == "small tylko to", "PL alone: " .. rows())
cue("", "")
assert(not sub_overlay.shown and sub_area()[3] == 0, "an empty panel stays")
-- mpv's own subtitles showing again (the v key) ends the panel.
cue("a", "b")
props["sub-visibility"] = true
observers["sub-visibility"]()
assert(not sub_overlay.shown and sub_area()[3] == 0, "panel beside mpv's subtitles")
props["sub-visibility"] = false
observers["sub-visibility"]()
assert(sub_overlay.shown, "panel not back")

-- Dragged, it is remembered by its bottom; the OSC need not show.
-- At its first place it stands under the OSC, clear of it.
move(800, 820); down(); assert(pressed, "the subtitle panel takes no click")
move(700, 620); up()
assert(math.abs(sub_area()[4] - 661.75) < 0.01 and saved_in(file):find('"sx":0.437500,"sy":0.735278', 1, true),
    "moved: " .. sub_area()[4] .. " " .. saved_in(file))
assert(#commands == 0, "a drag of the panel did something else: " .. last())
-- A longer cue grows it upwards.
local low = sub_area()[2]
cue("a\nb", "c\nd")
assert(sub_area()[2] < low, "a longer cue did not grow the panel")
assert(math.abs(sub_area()[4] - 661.75) < 0.01, "grown downwards")
down(); up() -- the first click of the double one
down(); key("MBTN_LEFT_DBL"); up()
assert(math.abs(sub_area()[4] - 694.5) < 0.01 and not saved_in(file):find('"sx"', 1, true), "not reset: " .. saved_in(file))
-- The saved place is taken again.
panel_on('{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false,"sx":0.250000,"sy":0.500000}')
cue("a", "b")
assert(math.abs(sub_area()[4] - 450) < 0.01 and sub_area()[1] < 400 and sub_area()[3] > 400, "saved place ignored")
-- While the OSC shows where the panel is, the panel stands above it.
panel_on('{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false,"sx":0.500000,"sy":0.850000}')
cue("jedna dluga linia napisu po polsku i jeszcze troche", "a long enough line of subtitles in English here")
assert(math.abs(sub_area()[4] - 765) < 0.01, "not at its place: " .. sub_area()[4])
move(at(130, 8))
assert(math.abs(sub_area()[4] - 694.5) < 0.01, "under the OSC: " .. sub_area()[4])
click(at(230, 26))
assert(last() == "cycle pause", "the subtitle panel covers the OSC: " .. tostring(commands[#commands] and last()))
move(10, 10); timer()
assert(math.abs(sub_area()[4] - 765) < 0.01, "not back at its place: " .. sub_area()[4])
move(at(130, 8))
move(at(132, 34))
assert(overlay.data:match("}([%a][^\n{}]*)$") == "PL subtitles", "PL tooltip in panel mode")
move(at(132, 18))
assert(overlay.data:match("}([%a][^\n{}]*)$") == "EN subtitles", "EN tooltip in panel mode")
-- PL and EN pick what the panel shows, and are lit; mpv's own stay hidden.
move(at(132, 34))
assert(label_colour("PL") == "FFFFFF" and label_colour("EN") == "FFFFFF", "buttons grey with the panel on")
click(at(132, 34))
assert(tostring(props.sid) == "no" and props["secondary-sid"] == 4 and props["sub-visibility"] == false
    and props["secondary-sub-visibility"] == false, "PL off in the panel: " .. subs())
click(at(132, 34))
assert(props.sid == 3 and props["sub-visibility"] == false, "PL back in the panel: " .. subs())
-- Another window's place of the panel is kept by a save of something else.
local theirs = '{"x":0.100000,"y":0.200000,"vx":0.300000,"vy":0.400000,"chapters":true,"sx":0.600000,"sy":0.700000}'
do
    local path = fresh()
    local f = assert(io.open(path, "w")); f:write((theirs:gsub("true", "false"))); f:close()
    move(at(130, 8)); click(at(364, 26))
    assert(saved_in(path) == theirs, "the panel's place lost: " .. saved_in(path))
end

-- With the panel's last track off, mpv's subtitles are visible again.
panel_on()
move(at(132, 34)); click(at(132, 34))
assert(props["sub-visibility"] == false, "PL off ended the panel")
click(at(132, 18))
assert(props["sub-visibility"] == true and props["secondary-sub-visibility"] == true, "left hidden with no track")
-- Picture subtitles have no text: mpv shows them itself, PL below and EN above.
local PICTURE = { { type = "sub", id = 3, lang = "pl", codec = "hdmv_pgs_subtitle" },
    { type = "sub", id = 4, lang = "en", codec = "subrip" } }
fresh()
props["track-list"], said = PICTURE, nil
handlers["dual-subs"]()
assert(subs() == "3 4 100 0" and props["sub-visibility"] == true and props["secondary-sub-visibility"] == true,
    "pictures hidden: " .. subs())
assert(said == "Picture subtitles: shown without the panel", "not said: " .. tostring(said))
handlers["dual-subs"]()
assert(subs() == "no no 100 0" and said == "Subtitles off", "pictures not turned off: " .. subs())
-- A picture track picked while the panel is on ends it.
panel_on()
cue("a", "b")
assert(sub_overlay.shown, "no panel to leave")
props["track-list"] = { PICTURE[1], TRACKS[5] }
observers["track-list"]()
assert(props["sub-visibility"] == true and not sub_overlay.shown, "picture track hidden by the panel")
-- A text track comes before a picture one of the same language.
fresh()
props["track-list"] = { PICTURE[1], { type = "sub", id = 8, lang = "pl", codec = "subrip", forced = true } }
handlers["dual-subs"]()
assert(tonumber(props.sid) == 8, "a picture track preferred: " .. tostring(props.sid))
-- Every EN line gets a PL one while there are words enough.
panel_on()
cue("a b cccccccccccccccc", "one\ntwo\nthree")
assert(rows() == "small a | BIG one | small b | BIG two | small cccccccccccccccc | BIG three", "uneven: " .. rows())
-- The OSC dragged sideways off the panel lets it back to its place.
panel_on('{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false,"sx":0.200000,"sy":0.850000}')
cue("a", "b")
move(at(130, 8))
assert(math.abs(sub_area()[4] - 765) < 0.01, "lifted beside the OSC")
move(at(4, 4)); down(); move(at(4 - 400, 4)); up()
assert(math.abs(sub_area()[4] - 694.5) < 0.01, "not lifted over the OSC: " .. sub_area()[4])
-- Another window's reset of the panel's place is not undone.
do
    local path = panel_on('{"x":0.500000,"y":0.820000,"vx":0.970000,"vy":0.450000,"chapters":false,"sx":0.300000,"sy":0.500000}')
    local f = assert(io.open(path, "w"))
    f:write('{"x":0.100000,"y":0.200000,"vx":0.300000,"vy":0.400000,"chapters":false}'); f:close()
    move(at(130, 8)); click(at(364, 26))
    assert(saved_in(path) == '{"x":0.100000,"y":0.200000,"vx":0.300000,"vy":0.400000,"chapters":true}',
        "the reset place came back: " .. saved_in(path))
end

-- The button held on the picture and dragged sideways shuttles; a click pauses.
local function picture(x, event)
    move(x, 300)
    if event then key("MBTN_LEFT", { event = event }) end
end
local function seeks()
    local found = {}
    for _, c in ipairs(commands) do
        if c[1] == "seek" then found[#found + 1] = c end
    end
    return found
end
-- Frames of the motion, mpv finishing each seek before the next one.
local function frames(n, unfinished)
    for _ = 1, n do
        now = now + 0.05
        fade.tick()
        if not unfinished then events["playback-restart"]() end
    end
end
local function speed() return tonumber((shuttle.data:match("(%d+)\195\151"))) end
reset(nil, 0)
picture(400, "down")
picture(405)
picture(405, "up")
assert(last() == "cycle pause", "click does not pause: " .. last())
assert(#seeks() == 0, "a click seeks")

reset(nil, 0)
picture(400, "down")
picture(600)
assert(props.pause == true, "not paused while shuttling")
frames(1)
assert(shuttle.shown, "no feedback")
local first = assert(speed(), "no speed at the start: " .. shuttle.data)
frames(40)
local slow = tonumber(shuttle.data:match("(%d+)\195\151"))
assert(slow and slow > 2 and slow < 20, "speed to the right: " .. shuttle.data)
assert(first < slow / 2, "speed jumps at once: " .. first)
local right = seeks()
assert(#right > 10 and right[#right][2] > 105, "right does not go forward")
picture(1500); frames(40)
local fast = tonumber(shuttle.data:match("(%d+)\195\151"))
assert(fast > 100, "farther is not faster: " .. shuttle.data)
assert(seeks()[#seeks()][3] == "absolute+keyframes", "exact seeks at speed")
picture(100); frames(40)
assert(shuttle.data:find("\226\151\128", 1, true), "left does not show back")
local before = seeks()[#seeks()][2]
frames(5)
assert(seeks()[#seeks()][2] < before, "left does not go back")
frames(1, true)
local count = #seeks()
frames(5, true)
assert(#seeks() == count, "seeks pile up")
events["playback-restart"]()
assert(#seeks() == count + 1, "the next seek waits for a frame")
frames(5, true)
local shown = shuttle.data
picture(100, "up")
local landed = seeks()[#seeks()]
local minutes, rest = shown:match("}(%d+):(%d+)   ")
assert(#seeks() == count + 2 and landed[3] == "absolute+exact" and math.floor(landed[2]) == minutes * 60 + rest,
    "release does not land on the time shown: " .. shown)
assert(props.pause == false and not shuttle.shown and not fade.timer.running, "shuttle not ended")
assert(last() ~= "cycle pause", "a drag ends as a click")

-- A film already paused stays paused, and the time stays inside the film.
reset(nil, 0)
props.pause = true
picture(400, "down"); picture(10); frames(200)
assert(seeks()[#seeks()][2] == 0, "before the start: " .. seeks()[#seeks()][2])
picture(10, "up")
assert(props.pause == true, "a paused film starts playing")

-- A stream of unknown length still goes forward; one that cannot seek is left alone.
reset(nil, 0)
props.duration = nil
picture(400, "down"); picture(1000); frames(40)
assert(seeks()[#seeks()][2] > 110, "unknown length pins the time: " .. seeks()[#seeks()][2])
events["end-file"]()
assert(not fade.timer.running and not shuttle.shown and props.pause == false, "the file's end leaves the shuttle on")
reset(nil, 0)
props.seekable = false
picture(400, "down"); picture(1000)
assert(props.pause == false and #seeks() == 0, "shuttles what cannot seek")
picture(1000, "up")
assert(last() ~= "cycle pause", "a drag over what cannot seek pauses it")

-- A seek mpv refuses is not asked again.
reset(nil, 0)
refuses = true
picture(400, "down"); picture(1000); frames(20, true)
assert(#seeks() == 1, "a refused seek is repeated: " .. #seeks())
picture(1000, "up")
assert(#seeks() == 1 and props.pause == false, "the release asks a refused seek again: " .. #seeks())
refuses = false

-- What the cache holds is a strip on the timeline, and how far ahead a number.
-- Each strip's left and right end.
local function strips()
    local found = {}
    for path in overlay.data:gmatch("\\1a&H78&\\p1}(.-){") do
        local low, high = math.huge, -math.huge
        for x in path:gmatch("([%d.]+) [%d.]+") do low, high = math.min(low, tonumber(x)), math.max(high, tonumber(x)) end
        found[#found + 1] = string.format("%.0f-%.0f", low, high)
    end
    return table.concat(found, " ")
end
reset(nil, 0)
move(at(230, 26))
assert(overlay.shown and strips() == "" and not overlay.data:find("+", 1, true), "a cache shown where there is none")
props["demuxer-cache-state"] = { ["seekable-ranges"] = { { start = 50, ["end"] = 183 }, { start = 600, ["end"] = 700 } } }
props["demuxer-cache-duration"] = 83
observers["demuxer-cache-state"]()
assert(strips() == "590-652 847-893", "cached ranges drawn: " .. strips())
assert(overlay.data:find("+01:23", 1, true), "no time ahead")

print("ok")
