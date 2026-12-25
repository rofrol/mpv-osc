-- A draggable on-screen controller for mpv, with thumbfast support, with the
-- look of https://github.com/tomasklaen/uosc, slightly rounded corners, sharp
-- icons and rounded icon frames. Under the pointer the timeline shows a faint
-- line along its bottom, from where it starts to where it ends.
-- Drag the panel by its background; double-click the background to reset it.
-- Both languages show together, looking like mpv's subtitles, moved the same way.

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"
local options = require "mp.options"

local opts = {
    scale = 1,          -- extra size factor
    hide_timeout = 1.5, -- seconds without mouse movement before the panel hides (UI behaviour)
    seek_step = 10,     -- seconds per wheel step over the timeline
    bg_alpha = 40,      -- panel transparency, 0 (opaque) to 255
    fade_duration = 0.2, -- seconds of the fade-out, 0 to hide at once (UI animation)
    dual_bottom = "pl,pol", -- language codes of the subtitles shown at the bottom
    dual_top = "en,eng",    -- and of those shown at the top
    dual_key = "n",         -- the key of both, empty for none
    drag_seek = true,       -- hold the button on the picture and drag to shuttle
}
options.read_options(opts, "iina-osc")
if not (opts.scale > 0) then opts.scale = 1 end
if not (opts.hide_timeout > 0) then opts.hide_timeout = 1.5 end
if not (opts.seek_step > 0) then opts.seek_step = 10 end
if not (opts.bg_alpha >= 0 and opts.bg_alpha <= 255) then opts.bg_alpha = 40 end
if not (opts.fade_duration >= 0 and opts.fade_duration <= 10) then opts.fade_duration = 0.2 end

-- Panel geometry in layout units; one unit is `s` OSD pixels.
-- PAD widens the panel on each side of its buttons, BAR_PAD the slider's sides.
local PAD, BAR_PAD = 3, 5
local PANEL_W, PANEL_H = 460 + 2 * PAD, 79
local TIMELINE_H = 30
-- The vertical volume slider, a small panel of its own.
local BAR_W, BAR_H = 38 + 2 * BAR_PAD, PANEL_H
-- A drag docks it to a side of the panel within SNAP of that place sideways and
-- twice SNAP up or down, and pulls it away past that. Docked, the two are one.
local SNAP = 16

local overlay = mp.create_osd_overlay("ass-events")
local sub_overlay = mp.create_osd_overlay("ass-events")
-- Never shown: libass measures the text on it, for the panel's size.
local sub_measure = mp.create_osd_overlay("ass-events")
sub_measure.compute_bounds, sub_measure.hidden = true, true
local drag_overlay = mp.create_osd_overlay("ass-events") -- the shuttle's speed
local thumbfast = { width = 0, height = 0, disabled = true }

local state = {
    visible = false,
    mouse = { x = -1, y = -1, hover = false },
    -- Panel centre as a fraction of the window, so it survives resizes.
    pos = { x = 0.5, y = 0.82 },
    chapters = false, -- chapter marks on the timeline, off until asked for
    bar = { x = 0.97, y = 0.45 }, -- the vertical slider's centre, likewise
    snap = nil, -- "left" or "right": docked to that side of the panel
    dragged = false, -- the last finished press moved the panel
    press = nil,  -- nil, or { kind = "drag" | "seek" | "vvolume" | "button", ... }
    thumb_shown = false,
}

local hide_timer, fade_timer
local fade_start -- when the running fade-out began, or nil
local opacity = 1 -- of the whole panel, below 1 while it fades out

local function clamp(v, lo, hi)
    if hi < lo then return (lo + hi) / 2 end
    return math.max(lo, math.min(hi, v))
end

---------------------------------------------------------------------------
-- Position persistence

local function state_path()
    local path = mp.command_native({ "expand-path", "~~state/iina-osc.json" })
    -- With --no-config mpv has no state directory and returns a relative path.
    if path and (path:match("^/") or path:match("^%a:[\\/]")) then return path end
    return nil
end

-- The saved state, or nil when there is no file to read.
local function read_state(path)
    local file = path and io.open(path, "r")
    if not file then return nil end
    local data = utils.parse_json(file:read("*a") or "")
    file:close()
    return type(data) == "table" and data or {}
end

local function load_position()
    local path = state_path()
    local data = read_state(path)
    if not data then return end
    if type(data.x) == "number" and type(data.y) == "number" then
        state.pos = { x = clamp(data.x, 0, 1), y = clamp(data.y, 0, 1) }
        -- A file from before the vertical slider has no place for it.
        if type(data.vx) == "number" and type(data.vy) == "number" then
            state.bar = { x = clamp(data.vx, 0, 1), y = clamp(data.vy, 0, 1) }
        end
        state.chapters = data.chapters == true
        if data.snap == "left" or data.snap == "right" then state.snap = data.snap end
        if type(data.sx) == "number" and type(data.sy) == "number" then
            state.sub = { x = clamp(data.sx, 0, 1), y = clamp(data.sy, 0, 1) }
        end
    else
        msg.warn("ignoring unreadable " .. path)
    end
end

-- Saves what changed here ("pos", "bar", "sub" or "chapters"). The rest stays as the
-- file has it, which another mpv window may have written since this one read it.
local function save_state(changed)
    local path = state_path()
    if not path then return end
    local record = { x = state.pos.x, y = state.pos.y, vx = state.bar.x, vy = state.bar.y,
        chapters = state.chapters }
    -- The subtitle panel has a place of its own only once it has been moved.
    if state.sub then record.sx, record.sy = state.sub.x, state.sub.y end
    record.snap = state.snap or nil
    local disk = read_state(path) or {}
    if changed ~= "pos" and type(disk.x) == "number" and type(disk.y) == "number" then
        record.x, record.y = disk.x, disk.y
    end
    if changed ~= "bar" and type(disk.vx) == "number" and type(disk.vy) == "number" then
        record.vx, record.vy = disk.vx, disk.vy
    end
    if changed ~= "bar" and type(disk.x) == "number" then
        record.snap = (disk.snap == "left" or disk.snap == "right") and disk.snap or nil
    end
    -- A file without the panel's place is another window's reset of it.
    if changed ~= "sub" and type(disk.x) == "number" then
        local placed = type(disk.sx) == "number" and type(disk.sy) == "number"
        record.sx, record.sy = placed and disk.sx or nil, placed and disk.sy or nil
    end
    if changed ~= "chapters" and type(disk.chapters) == "boolean" then record.chapters = disk.chapters end
    -- A name of its own, so two windows never write one temporary file.
    local tmp = path .. "." .. utils.getpid() .. ".tmp"
    local file, err = io.open(tmp, "w")
    if not file then
        -- mpv creates its state directory only when it first needs it.
        mp.command_native({ name = "subprocess", playback_only = false,
            args = { "mkdir", "-p", (utils.split_path(path)) } })
        file, err = io.open(tmp, "w")
    end
    if not file then
        msg.warn("cannot save the panel position: " .. tostring(err))
        return
    end
    local ok = file:write(utils.format_json(record))
    ok = file:close() and ok
    if ok then ok, err = os.rename(tmp, path) end
    if not ok then msg.warn("cannot save the panel position: " .. tostring(err)) end
end

---------------------------------------------------------------------------
-- Layout

local function layout()
    local w, h = mp.get_osd_size()
    if not w or w <= 0 or h <= 0 then return nil end
    local hidpi = mp.get_property_number("display-hidpi-scale", 1)
    -- Constant in points: the same size windowed and in fullscreen.
    local s = hidpi * opts.scale
    local docked = state.snap and BAR_W or 0
    s = math.min(s, w / (PANEL_W + docked + 8), h / (PANEL_H + 8))

    local pw, ph = PANEL_W * s, PANEL_H * s
    -- A docked slider moves with the panel, and both stay in the window.
    local left = state.snap == "left" and docked * s or 0
    local right = state.snap == "right" and docked * s or 0
    local x = clamp(state.pos.x * w - pw / 2, left, w - pw - right)
    local y = clamp(state.pos.y * h - ph / 2, 0, h - ph)

    local function box(ux, uy, uw, uh)
        return { x0 = x + ux * s, y0 = y + uy * s, x1 = x + (ux + uw) * s, y1 = y + (uy + uh) * s }
    end

    local bx, by
    if state.snap then
        bx = state.snap == "left" and x - left or x + pw
        by = y
    else
        bx = clamp(state.bar.x * w - BAR_W * s / 2, 0, w - BAR_W * s)
        by = clamp(state.bar.y * h - BAR_H * s / 2, 0, h - BAR_H * s)
    end
    local function vbox(ux, uy, uw, uh)
        return { x0 = bx + ux * s, y0 = by + uy * s, x1 = bx + (ux + uw) * s, y1 = by + (uy + uh) * s }
    end

    local function button(ux) return box(ux + PAD, 10, 32, 32) end
    return {
        w = w, h = h, s = s,
        panel = box(0, 0, PANEL_W, PANEL_H),
        -- A button is 32 units and its icon 22, so 4 between buttons leaves
        -- 14 between icons.
        -- Play is larger and in the middle, between previous and next. Each side
        -- has four places, mirrored: the subtitles on the left.
        prev = button(174), play = box(PANEL_W / 2 - 20, 6, 40, 40), next = button(254),
        subs = button(8), subs2 = button(44), dual = button(80),
        -- EN over PL, as their subtitles stand on the screen, beside the icon
        -- that turns on both.
        above = box(117 + PAD, 10, 30, 16), below = box(117 + PAD, 26, 30, 16),
        audio = button(312), chapters = button(348), list = button(384), full = button(420),
        seek = box(0, PANEL_H - TIMELINE_H, PANEL_W, TIMELINE_H),
        sub = state.sub_box, -- the subtitle panel as drawn, in OSD pixels
        bar = vbox(0, 0, BAR_W, BAR_H), vvolume = vbox(7 + BAR_PAD, 8, 24, 43), vmute = vbox(7 + BAR_PAD, 53, 24, 24),
    }
end

local function inside(box, x, y)
    return x >= box.x0 and x <= box.x1 and y >= box.y0 and y <= box.y1
end

local BUTTONS = { "vmute", "play", "dual", "below", "above", "audio", "subs", "subs2", "chapters", "list", "full", "prev", "next" }
-- The vertical slider is drawn over the panel, so it comes first.
local function hit(l, x, y)
    if inside(l.bar, x, y) then
        if inside(l.vvolume, x, y) then return "vvolume" end
        if inside(l.vmute, x, y) then return "vmute" end
        return "bar"
    end
    if inside(l.seek, x, y) then return "seek" end
    for _, name in ipairs(BUTTONS) do
        if name ~= "vmute" and inside(l[name], x, y) then return name end
    end
    if inside(l.panel, x, y) then return "panel" end
    return nil
end

local function fraction(box, x)
    return clamp((x - box.x0) / (box.x1 - box.x0), 0, 1)
end

---------------------------------------------------------------------------
-- Drawing

local WHITE, GREY, BLACK = "FFFFFF", "A0A0A0", "1E1A1A"

-- An alpha value with the fade applied.
local function faded(alpha)
    return math.floor(255 - (255 - (alpha or 0)) * opacity + 0.5)
end

local function shape(out, color, alpha, x, y, path)
    out[#out + 1] = string.format(
        "{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H%02X&\\p1}%s{\\p0}",
        color, faded(alpha), path(x, y))
end

local function rounded_path(x0, y0, x1, y1, r)
    r = math.max(0, math.min(r or 0, (x1 - x0) / 2, (y1 - y0) / 2))
    local k = r * 0.45 -- distance of the Bezier control points from the corner
    return string.format(
        "m %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f " ..
        "b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f",
        x0 + r, y0, x1 - r, y0, x1 - k, y0, x1, y0 + k, x1, y0 + r, x1, y1 - r,
        x1, y1 - k, x1 - k, y1, x1 - r, y1, x0 + r, y1, x0 + k, y1, x0, y1 - k, x0, y1 - r,
        x0, y0 + r, x0, y0 + k, x0 + k, y0, x0 + r, y0)
end

local function rect(out, color, alpha, x0, y0, x1, y1, r)
    shape(out, color, alpha, 0, 0, function() return rounded_path(x0, y0, x1, y1, r) end)
end

---------------------------------------------------------------------------
-- Icons: ASS drawings on a 24x24 grid, built once. All subpaths run clockwise,
-- so overlapping ones merge.

local function point(x, y) return string.format("%.2f %.2f", x, y) end

-- A filled polygon (x1, y1, x2, y2, ...) with corners of radius r.
local function polygon(r, p)
    local n, parts = #p / 2, {}
    local function vertex(i)
        i = (i - 1) % n
        return p[2 * i + 1], p[2 * i + 2]
    end
    for i = 1, n do
        local x, y = vertex(i)
        local ax, ay = vertex(i - 1)
        local bx, by = vertex(i + 1)
        local la, lb = math.sqrt((ax - x) ^ 2 + (ay - y) ^ 2), math.sqrt((bx - x) ^ 2 + (by - y) ^ 2)
        local da, db = math.min(r, la / 2) / la, math.min(r, lb / 2) / lb
        local sx, sy = x + (ax - x) * da, y + (ay - y) * da
        local ex, ey = x + (bx - x) * db, y + (by - y) * db
        parts[#parts + 1] = (i == 1 and "m " or "l ") .. point(sx, sy)
        parts[#parts + 1] = "b " .. point(sx + (x - sx) * 0.55, sy + (y - sy) * 0.55) .. " " ..
            point(ex + (x - ex) * 0.55, ey + (y - ey) * 0.55) .. " " .. point(ex, ey)
    end
    return table.concat(parts, " ")
end

-- A line through the points, `width` thick with square ends and pointed (miter)
-- joints. The path is closed when it ends where it starts.
local function stroke(width, p)
    local half, parts, segments = width / 2, {}, {}
    local closed = #p > 4 and math.abs(p[1] - p[#p - 1]) < 0.01 and math.abs(p[2] - p[#p]) < 0.01
    for i = 1, #p - 3, 2 do
        local x0, y0, x1, y1 = p[i], p[i + 1], p[i + 2], p[i + 3]
        local length = math.sqrt((x1 - x0) ^ 2 + (y1 - y0) ^ 2)
        -- A dot is a square; arcs that meet repeat a point, which is skipped.
        if length > 0.01 or #p == 4 then
            local dx, dy = 1, 0
            if length > 0.01 then dx, dy = (x1 - x0) / length, (y1 - y0) / length end
            segments[#segments + 1] = { x0, y0, x1, y1, dx, dy }
        end
    end
    -- Clockwise like every other subpath, so that overlaps merge.
    local function add(q)
        local area = 0
        for i = 1, #q, 2 do
            local j = i + 2 > #q and 1 or i + 2
            area = area + q[i] * q[j + 1] - q[j] * q[i + 1]
        end
        local points = {}
        for i = 1, #q, 2 do
            local k = area < 0 and #q - i or i
            points[#points + 1] = point(q[k], q[k + 1])
        end
        parts[#parts + 1] = "m " .. points[1] .. " l " .. table.concat(points, " ", 2)
    end
    for n, g in ipairs(segments) do
        local x0, y0, x1, y1, dx, dy = unpack(g)
        if not closed and n == 1 then x0, y0 = x0 - dx * half, y0 - dy * half end
        if not closed and n == #segments then x1, y1 = x1 + dx * half, y1 + dy * half end
        local nx, ny = -dy * half, dx * half
        add({ x0 + nx, y0 + ny, x1 + nx, y1 + ny, x1 - nx, y1 - ny, x0 - nx, y0 - ny })
        local after = segments[n + 1] or (closed and segments[1])
        if after then
            local ex, ey = after[5], after[6]
            local turn = dx * ey - dy * ex
            if math.abs(turn) > 0.01 then
                local side = turn > 0 and -1 or 1
                local ax, ay = g[3] - dy * half * side, g[4] + dx * half * side
                local bx, by = g[3] - ey * half * side, g[4] + ex * half * side
                local reach = ((bx - ax) * ey - (by - ay) * ex) / turn
                add({ g[3], g[4], ax, ay, ax + dx * reach, ay + dy * reach, bx, by })
            end
        end
    end
    return table.concat(parts, " ")
end

-- Points of an arc, angles in degrees clockwise from the right.
local function arc(cx, cy, r, from, to)
    local p, steps = {}, math.ceil(math.abs(to - from) / 15)
    for i = 0, steps do
        local a = math.rad(from + (to - from) * i / steps)
        p[#p + 1], p[#p + 2] = cx + r * math.cos(a), cy + r * math.sin(a)
    end
    return p
end

local function join(...) return table.concat({ ... }, " ") end

-- One line weight for every icon but their frames, which are thinner and as
-- large as the fullscreen icon; only play, pause and the speaker's body are
-- filled. No corner or line end is rounded but the frames' corners.
local function icon_set()
    local function line(p) return stroke(2, p) end

    -- A screen-like frame.
    local function frame()
        local x0, y0, x1, y1 = 2.75, 2.75, 21.25, 21.25
        local r, p = 1.8, {} -- the corners' curve, from `r` before each to `r` after
        -- Clockwise, each corner with the directions into and out of it.
        for _, c in ipairs({ { x1, y0, 1, 0, 0, 1 }, { x1, y1, 0, 1, -1, 0 },
            { x0, y1, -1, 0, 0, -1 }, { x0, y0, 0, -1, 1, 0 } }) do
            local x, y, ix, iy, ox, oy = unpack(c)
            for k = 0, 4 do
                local before, after = r * (1 - k / 4) ^ 2, r * (k / 4) ^ 2
                p[#p + 1], p[#p + 2] = x - ix * before + ox * after, y - iy * before + oy * after
            end
        end
        p[#p + 1], p[#p + 2] = p[1], p[2]
        return stroke(1.5, p)
    end

    local SPEAKER = polygon(0, { 2, 8.5, 6, 8.5, 12, 3.5, 12, 20.5, 6, 15.5, 2, 15.5 })
    return {
        play = polygon(0, { 6, 3, 21, 12, 6, 21 }),
        pause = join(polygon(0, { 5, 3, 10, 3, 10, 21, 5, 21 }), polygon(0, { 14, 3, 19, 3, 19, 21, 14, 21 })),
        speaker = join(SPEAKER, line(arc(11, 12, 5.5, -45, 45)), line(arc(11, 12, 10, -48, 48))),
        muted = join(SPEAKER, line({ 15.5, 9, 21.5, 15 }), line({ 21.5, 9, 15.5, 15 })),
        audio = join(line({ 4, 10, 4, 14 }), line({ 9.3, 6, 9.3, 18 }), line({ 14.6, 3, 14.6, 21 }),
            line({ 20, 8, 20, 16 })),
        subs = join(frame(), line({ 6.5, 15.5, 10, 15.5 }), line({ 14, 15.5, 17.5, 15.5 })),
        -- Both tracks at once: a line of each, above and below.
        dual = join(frame(), line({ 6.5, 8.5, 10, 8.5 }), line({ 14, 8.5, 17.5, 8.5 }),
            line({ 6.5, 15.5, 10, 15.5 }), line({ 14, 15.5, 17.5, 15.5 })),
        -- The second subtitle track: an empty frame with "2" written inside.
        subs2 = frame(),
        -- A timeline with three marks.
        chapters = join(line({ 3, 17, 21, 17 }), line({ 5.5, 6, 5.5, 12.5 }), line({ 12, 6, 12, 12.5 }),
            line({ 18.5, 6, 18.5, 12.5 })),
        list = join(line({ 4, 6, 4, 6 }), line({ 4, 12, 4, 12 }), line({ 4, 18, 4, 18 }),
            line({ 9, 6, 21, 6 }), line({ 9, 12, 21, 12 }), line({ 9, 18, 21, 18 })),
        -- Corner brackets: at the corners to enter fullscreen, turned towards
        -- the middle to leave it.
        full = join(line({ 3, 9, 3, 3, 9, 3 }), line({ 15, 3, 21, 3, 21, 9 }),
            line({ 21, 15, 21, 21, 15, 21 }), line({ 9, 21, 3, 21, 3, 15 })),
        unfull = join(line({ 3, 9, 9, 9, 9, 3 }), line({ 15, 3, 15, 9, 21, 9 }),
            line({ 21, 15, 15, 15, 15, 21 }), line({ 9, 21, 9, 15, 3, 15 })),
        prev = line({ 15, 5, 8, 12, 15, 19 }),
        next = line({ 9, 5, 16, 12, 9, 19 }),
    }
end

local ICONS = icon_set()

-- Scales an icon's 24x24 grid into `box`.
local function icon(out, color, box, path)
    local sx, sy = (box.x1 - box.x0) / 24, (box.y1 - box.y0) / 24
    shape(out, color, 0, 0, 0, function()
        return (path:gsub("(%-?[%d.]+) (%-?[%d.]+)", function(x, y)
            return string.format("%.1f %.1f", box.x0 + x * sx, box.y0 + y * sy)
        end))
    end)
end

local function escape(str)
    -- A zero-width joiner keeps a backslash from starting an ASS escape.
    return (str:gsub("\\", "\\\226\129\160"):gsub("{", "\\{"):gsub("\n", " "))
end

local function text(out, x, y, size, color, str)
    out[#out + 1] = string.format("{\\an5\\pos(%.1f,%.1f)\\bord0\\shad0\\fs%.1f\\1c&H%s&\\1a&H%02X&}%s",
        x, y, size, color, faded(0), escape(str))
end

local function format_time(t)
    t = math.max(0, math.floor(t or 0))
    local h, m, s = math.floor(t / 3600), math.floor(t / 60) % 60, t % 60
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%02d:%02d", m, s)
end

local function clear_thumb()
    if state.thumb_shown then
        mp.commandv("script-message-to", "thumbfast", "clear")
        state.thumb_shown = false
    end
end

local function chapter_at(time)
    local title
    for _, c in ipairs(mp.get_property_native("chapter-list") or {}) do
        if c.time > time then break end
        title = c.title
    end
    return title
end

local function draw_preview(out, l)
    local m, press = state.mouse, state.press
    local seeking = press and press.kind == "seek"
    local hovering = not press and m.hover and inside(l.seek, m.x, m.y)
    local duration = mp.get_property_number("duration", 0)
    if not (seeking or hovering) or duration <= 0 then
        clear_thumb()
        return
    end

    local s = l.s
    local time = duration * fraction(l.seek, m.x)
    local title = chapter_at(time)
    local thumb = not thumbfast.disabled and thumbfast.width > 0 and thumbfast.height > 0
    local tw, th = thumb and thumbfast.width or 0, thumb and thumbfast.height or 0
    local text_h = (title and 30 or 16) * s
    local height = th + text_h
    local above = l.panel.y0 - 6 * s - height >= 0
    local top = above and l.panel.y0 - 6 * s - height or l.panel.y1 + 6 * s
    local half = math.max(tw / 2, 30 * s)
    local cx = clamp(m.x, half + 4, l.w - half - 4)

    rect(out, BLACK, opts.bg_alpha, cx - half - 3 * s, top - 3 * s, cx + half + 3 * s, top + height, 2 * s)
    local ty = top + th + 8 * s
    if title then
        text(out, cx, ty, 11 * s, GREY, title)
        ty = ty + 14 * s
    end
    text(out, cx, ty, 12 * s, WHITE, format_time(time))

    if thumb then
        mp.commandv("script-message-to", "thumbfast", "thumb", time,
            math.floor(cx - tw / 2 + 0.5), math.floor(top + 0.5))
        state.thumb_shown = true
    else
        clear_thumb()
    end
end

local SECTION = "iina-osc"
local SUB_SECTION = SECTION .. "-subs"
-- The smaller PL line's size beside EN's, and how much of mpv's outline
-- opacity the two have.
local PL_SIZE, OUTLINE_OPACITY = 0.62, 0.75
local SUB_HOME = { x = 0.5 } -- the subtitle panel's middle, until it is moved
local BAR_SECTION = SECTION .. "-volume"

local function stop_fade()
    fade_start = nil
    fade_timer:kill()
end

local function padded(b, pad)
    return { x0 = b.x0 + pad, y0 = b.y0 + pad, x1 = b.x1 - pad, y1 = b.y1 - pad }
end

-- The timeline's position line: YouTube's red.
local LINE_COLOR = "0000FF"

-- The button under the pointer, or the one being pressed, is highlighted.
local function draw_highlight(out, l, of_bar)
    local s = of_bar and (l.bar.x1 - l.bar.x0) / BAR_W or l.s
    local m, press = state.mouse, state.press
    local hovered = state.visible and m.hover and hit(l, m.x, m.y)
    if press and not (press.kind == "button" and press.name == hovered) then hovered = nil end
    for _, name in ipairs(BUTTONS) do
        if name == hovered and (name == "vmute") == of_bar then
            local b = l[name]
            rect(out, WHITE, 215, b.x0 - s, b.y0 - s, b.x1 + s, b.y1 + s, 2 * s)
        end
    end
    return hovered
end

-- The two places of subtitles: the language set for each, its track
-- selection, visibility and height.
local PLACES = {
    below = { option = "dual_bottom", id = "sid", visible = "sub-visibility", pos = "sub-pos", at = 100 },
    above = { option = "dual_top", id = "secondary-sid", visible = "secondary-sub-visibility",
        pos = "secondary-sub-pos", at = 0 },
}

local function language(name)
    return (opts[PLACES[name].option]:match("[^,%s]+") or ""):upper()
end

local function speaks(track, languages)
    local lang = (track.lang or ""):lower()
    for code in languages:lower():gmatch("[^,%s]+") do
        if code == lang or code == lang:match("^[^-_]*") then return true end
    end
    return false
end

-- The two languages show in their panel while mpv's own subtitles are hidden in
-- both places. It is read from mpv, which keeps these per file.
local function in_panel()
    return not mp.get_property_bool("sub-visibility", true)
        and not mp.get_property_bool("secondary-sub-visibility", true)
        and (mp.get_property_number("sid") or mp.get_property_number("secondary-sid")) ~= nil
end

-- Subtitles that are pictures have no text for the panel.
local PICTURES = { hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true, xsub = true }

-- Whether either place shows a picture track.
local function picture_shown()
    local sid, second = mp.get_property_number("sid"), mp.get_property_number("secondary-sid")
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "sub" and (track.id == sid or track.id == second) and PICTURES[track.codec] then
            return true
        end
    end
    return false
end

-- Hands the subtitles back to mpv: PL at the bottom, EN at the top.
local function leave_panel()
    for _, place in pairs(PLACES) do
        mp.set_property_number(place.pos, place.at)
        mp.set_property_bool(place.visible, true)
    end
end

-- Whether the place shows its language now.
local function shown(name)
    local place = PLACES[name]
    local id = mp.get_property_number(place.id)
    if not id or not (in_panel() or mp.get_property_bool(place.visible, true)) then return false end
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "sub" and track.id == id then return speaks(track, opts[place.option]) end
    end
    return false
end

local function lines_of(text)
    local lines = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
        if line:match("%S") then lines[#lines + 1] = line end
    end
    return lines
end

-- `text` in `n` lines of about one length: its own lines when it has `n`.
local function in_lines(text, n)
    local own = lines_of(text)
    if #own == n or n == 0 then return own end
    local words = {}
    for word in table.concat(own, " "):gmatch("%S+") do words[#words + 1] = word end
    local total = #table.concat(words, " ")
    local lines, line = {}, nil
    local used = 0
    for i, word in ipairs(words) do
        -- A word goes to the next line when its middle is past this one's share,
        -- or when the words left are only as many as the lines still empty.
        if line and #lines < n - 1
            and (used + #word / 2 > total * (#lines + 1) / n or #words - i < n - 1 - #lines) then
            lines[#lines + 1] = line
            line = nil
        end
        line = line and (line .. " " .. word) or word
        used = used + #word + 1
    end
    lines[#lines + 1] = line
    return lines
end

local sub_drawn -- what the subtitle panel shows now, to draw it only on a change

local function hide_subs()
    sub_drawn, state.sub_box = nil, nil
    mp.set_mouse_area(0, 0, 0, 0, SUB_SECTION)
    sub_overlay:remove()
end

-- The subtitle panel: over each line of the upper language (EN) the line of the
-- lower one (PL), smaller. The two tracks break their lines on their own, so the
-- smaller text is dealt over as many lines as the larger has.
-- mpv's "#AARRGGBB" as ASS takes it: BGR, and how transparent.
local function ass_color(property, default)
    local a, red, green, blue = mp.get_property(property, default):match("^#(%x%x)(%x%x)(%x%x)(%x%x)$")
    return blue .. green .. red, string.format("%02X", 255 - tonumber(a, 16))
end

local function render_subs()
    local w, h = mp.get_osd_size()
    if not (w and w > 0 and h > 0) or not in_panel() then return hide_subs() end
    -- Whatever selected them, pictures can only be shown by mpv.
    if picture_shown() then
        leave_panel()
        return hide_subs()
    end
    local upper = lines_of(mp.get_property("secondary-sub-text", ""))
    local lower = in_lines(mp.get_property("sub-text", ""), #upper)
    if #upper == 0 and #lower == 0 then return hide_subs() end
    -- The size mpv gives the subtitles, which scale with the window's height.
    local size = h / 720 * mp.get_property_number("sub-font-size", 38) * mp.get_property_number("sub-scale", 1)
    local font = mp.get_property("sub-font", "sans-serif")
    -- Drawn as mpv draws its own subtitles: their colour, outline and margin.
    local unit = h / 720 * mp.get_property_number("sub-scale", 1)
    local outline = unit * mp.get_property_number("sub-outline-size", 3)
    local color, alpha = ass_color("sub-color", "#FFFFFFFF")
    local edge, edge_alpha = ass_color("sub-outline-color", "#FF000000")
    edge_alpha = string.format("%02X", math.floor(255.5 - (255 - tonumber(edge_alpha, 16)) * OUTLINE_OPACITY))
    local margin = h / 720 * mp.get_property_number("sub-margin-y", 34)
    local low = h * mp.get_property_number("sub-pos", 100) / 100 - margin
    local lines = {}
    for i = 1, math.max(#upper, #lower) do
        if lower[i] then lines[#lines + 1] = string.format("{\\fs%.1f\\1a&H%s&\\1c&HB4B4B4&}%s", size * PL_SIZE, alpha, escape(lower[i])) end
        if upper[i] then lines[#lines + 1] = string.format("{\\fs%.1f\\1a&H%s&\\1c&H%s&}%s", size, alpha, color, escape(upper[i])) end
    end
    local body = table.concat(lines, "\\N")
    local at = state.sub or SUB_HOME
    -- While the OSC shows, the panel stands clear of it, unless it is being dragged.
    local l = state.visible and not (state.press and state.press.key == "sub") and layout()
    local over = l and l.panel
    local key = table.concat({ body, font, w, h, at.x, at.y or "", outline, edge, edge_alpha, low,
        over and table.concat({ over.x0, over.y0, over.x1, over.y1 }, " ") or "" }, "\n")
    if key == sub_drawn then return end
    sub_drawn = key
    -- Nothing is drawn around the text: this much around it takes the drag.
    local side, pad = size * 0.2, size * 0.1
    local function event(x, y)
        return string.format("{\\an2\\pos(%.1f,%.1f)\\fn%s\\bord%.1f\\shad0\\3c&H%s&\\3a&H%s&}%s",
            x, y, font, outline, edge, edge_alpha, body)
    end
    sub_measure.res_x, sub_measure.res_y, sub_measure.data = w, h, event(w / 2, h / 2)
    local b = sub_measure:update()
    if not (b and b.x1 and b.x1 > b.x0) then return hide_subs() end
    local pw, ph = b.x1 - b.x0 + 2 * side, b.y1 - b.y0 + 2 * pad
    local cx = clamp(at.x * w, pw / 2, w - pw / 2)
    -- Until it is moved, the text stands where mpv puts its subtitles.
    local y1 = clamp(state.sub and at.y * h or low + pad, ph, h)
    local p = l and l.panel
    if p and cx - pw / 2 < p.x1 and cx + pw / 2 > p.x0 and y1 > p.y0 and y1 - ph < p.y1 then
        y1 = math.max(ph, p.y0 - 4 * l.s)
    end
    state.sub_box = { x0 = cx - pw / 2, y0 = y1 - ph, x1 = cx + pw / 2, y1 = y1 }
    -- libass stands the text on its anchor, as mpv's own; the measured box sits
    -- a little off the text, so only the size is taken from it.
    sub_overlay.res_x, sub_overlay.res_y, sub_overlay.data = w, h, event(cx, y1 - pad)
    sub_overlay.z = -1 -- the OSC is drawn over it
    sub_overlay:update()
    mp.set_mouse_area(state.sub_box.x0, state.sub_box.y0, state.sub_box.x1, y1, SUB_SECTION)
end

-- What a button does, as its tooltip says it.
local TIPS = {
    play = function() return mp.get_property_bool("pause", false) and "Play" or "Pause" end,
    vmute = function() return mp.get_property_bool("mute", false) and "Unmute" or "Mute" end,
    subs = function() return "Subtitles" end,
    subs2 = function() return "Second subtitles" end,
    audio = function() return "Audio track" end,
    dual = function()
        local key = opts.dual_key ~= "" and " (" .. opts.dual_key .. ")" or ""
        return "Both in a panel: " .. language("below") .. " over " .. language("above") .. key
    end,
    below = function() return language("below") .. " subtitles" .. (in_panel() and "" or " at the bottom") end,
    above = function() return language("above") .. " subtitles" .. (in_panel() and "" or " at the top") end,
    prev = function() return "Previous file" end,
    chapters = function() return state.chapters and "Hide chapter marks" or "Show chapter marks" end,
    list = function() return "Playlist" end,
    next = function() return "Next file" end,
    full = function() return mp.get_property_bool("fullscreen", false) and "Exit fullscreen" or "Fullscreen" end,
}

-- Above the panel, or below it when there is no room, centred on the button.
local function draw_tip(out, l, name)
    local s, b = l.s, l[name]
    local label = TIPS[name]()
    -- ASS gives no text width: about half the font size a character.
    local half, height = (3 * #label + 8) * s, 18 * s
    local cx = clamp((b.x0 + b.x1) / 2, half, l.w - half)
    local top = l.panel.y0 - height - 4 * s
    if top < 0 then top = l.panel.y1 + 4 * s end
    -- The vertical slider's is beside it: to the left, or right with no room.
    -- Docked, it goes above the panel like the others.
    if name == "vmute" and not state.snap then
        cx = l.bar.x0 - 4 * s - half
        if cx < half then cx = clamp(l.bar.x1 + 4 * s + half, half, l.w - half) end
        top = clamp((b.y0 + b.y1 - height) / 2, 0, l.h - height)
    end
    rect(out, BLACK, opts.bg_alpha, cx - half, top, cx + half, top + height, 2 * s)
    text(out, cx, top + height / 2, 12 * s, WHITE, label)
end

local function draw_bar(out, l)
    local bar, v = l.bar, l.vvolume
    local s = (bar.x1 - bar.x0) / BAR_W
    if state.snap then
        -- The panel's background covers it: only a faint line between them.
        local x = state.snap == "right" and bar.x0 or bar.x1
        rect(out, WHITE, 210, x - 0.5 * s, bar.y0 + 8 * s, x + 0.5 * s, bar.y1 - 8 * s)
    else
        rect(out, BLACK, opts.bg_alpha, bar.x0, bar.y0, bar.x1, bar.y1, 2 * s)
    end
    local volume, volume_max = mp.get_property_number("volume", 0), mp.get_property_number("volume-max", 100)
    local y = v.y1 - (v.y1 - v.y0) * clamp(volume / volume_max, 0, 1)
    rect(out, WHITE, 237, v.x0, v.y0, v.x1, v.y1, 2 * s)
    if volume_max > 100 then
        local ny = v.y1 - (v.y1 - v.y0) * 100 / volume_max
        rect(out, GREY, 0, v.x0, ny - 0.8 * s, v.x0 + 6 * s, ny + 0.8 * s)
    end
    rect(out, WHITE, 0, v.x0, clamp(y - s, v.y0, v.y1 - 2 * s), v.x1, clamp(y + s, v.y0 + 2 * s, v.y1))
    local pointer = state.mouse
    -- Not while the pointer holds something else: it then sets no level.
    local held = state.press and state.press.kind ~= "vvolume"
    if state.visible and not held and pointer.hover and inside(v, pointer.x, pointer.y) then
        rect(out, WHITE, 150, v.x0, pointer.y - 0.5 * s, v.x1, pointer.y + 0.5 * s)
    end
    -- The level's number, over the slider while the pointer can change it.
    local over = state.visible and pointer.hover and inside(bar, pointer.x, pointer.y)
        and not inside(l.vmute, pointer.x, pointer.y)
    if (state.press and state.press.kind == "vvolume") or (over and not state.press) then
        local cx, half, height = (bar.x0 + bar.x1) / 2, 17 * s, 18 * s
        cx = clamp(cx, half, l.w - half)
        local top = bar.y0 - height - 4 * s
        if top < 0 then top = bar.y1 + 4 * s end
        rect(out, BLACK, opts.bg_alpha, cx - half, top, cx + half, top + height, 2 * s)
        text(out, cx, top + height / 2, 12 * s, WHITE, string.format("%.0f", volume))
    end
    icon(out, WHITE, padded(l.vmute, s), mp.get_property_bool("mute", false) and ICONS.muted or ICONS.speaker)
end

-- uosc's look: flat black, small corners, a tall timeline with a thin position
-- line.
local function draw_panel(out, l)
    local s = l.s
    local p, tl = l.panel, l.seek
    -- One background with a docked slider.
    local x0 = state.snap and math.min(p.x0, l.bar.x0) or p.x0
    local x1 = state.snap and math.max(p.x1, l.bar.x1) or p.x1
    rect(out, BLACK, opts.bg_alpha, x0, p.y0, x1, p.y1, 2 * s)
    local hovered = draw_highlight(out, l, false)

    local function button(name, path)
        icon(out, WHITE, padded(l[name], 5 * s), path)
    end
    button("play", mp.get_property_bool("pause", false) and ICONS.play or ICONS.pause)
    for _, name in ipairs({ "subs", "subs2", "audio", "dual", "prev", "list", "next" }) do
        button(name, ICONS[name])
    end
    button("full", mp.get_property_bool("fullscreen", false) and ICONS.unfull or ICONS.full)
    -- Grey while the chapter marks are off, as a language that does not show.
    icon(out, state.chapters and WHITE or "808080", padded(l.chapters, 5 * s), ICONS.chapters)
    -- A language's button is white while its subtitles are shown, else grey.
    for _, name in ipairs({ "below", "above" }) do
        local b = l[name]
        text(out, (b.x0 + b.x1) / 2, (b.y0 + b.y1) / 2, 13 * s, shown(name) and WHITE or "808080",
            language(name))
    end
    text(out, (l.subs2.x0 + l.subs2.x1) / 2, (l.subs2.y0 + l.subs2.y1) / 2, 13 * s, WHITE, "2")

    local time = mp.get_property_number("time-pos", 0)
    local duration = mp.get_property_number("duration", 0)
    local x = tl.x0 + (tl.x1 - tl.x0) * (duration > 0 and clamp(time / duration, 0, 1) or 0)
    local m, press, at_seek = state.mouse, state.press
    if press then at_seek = press.kind == "seek" else at_seek = m.hover and inside(tl, m.x, m.y) end
    -- What is in the cache, along the bottom; and how far it runs ahead.
    local cache = duration > 0 and mp.get_property_native("demuxer-cache-state")
    for _, range in ipairs(cache and cache["seekable-ranges"] or {}) do
        local from, to = clamp(range.start / duration, 0, 1), clamp(range["end"] / duration, 0, 1)
        if to > from then
            rect(out, WHITE, 120, tl.x0 + (tl.x1 - tl.x0) * from, tl.y1 - 4 * s, tl.x0 + (tl.x1 - tl.x0) * to, tl.y1, 2 * s)
        end
    end
    local ahead = mp.get_property_number("demuxer-cache-duration", 0)
    if ahead >= 1 then
        text(out, tl.x1 - (36 + PAD + 66) * s, (tl.y0 + tl.y1) / 2, 11 * s, "B0B0B0", "+" .. format_time(ahead))
    end
    -- A line along the bottom shows where the timeline starts and ends, a little
    -- brighter than the background under an icon. It parts before the red line.
    if state.visible and at_seek then
        local function grey(x0, x1)
            if x1 > x0 then rect(out, WHITE, 185, x0, tl.y1 - 4 * s, x1, tl.y1, 2 * s) end
        end
        grey(tl.x0, x - 5 * s)
        grey(x + 5 * s, tl.x1)
    end
    -- The position line reaches the panel's bottom, through the gap.
    rect(out, LINE_COLOR, 0, clamp(x - s, tl.x0, tl.x1 - 2 * s), tl.y0,
        clamp(x + s, tl.x0 + 2 * s, tl.x1), tl.y1)
    if state.visible and not (press and press.kind ~= "seek") and m.hover and inside(tl, m.x, m.y) then
        rect(out, WHITE, 150, m.x - 0.5 * s, tl.y0, m.x + 0.5 * s, tl.y1)
    end
    -- Chapter marks, if turned on: short lines inside the timeline, only with the
    -- pointer at it.
    if state.chapters and state.visible and at_seek and duration > 0 then
        for _, c in ipairs(mp.get_property_native("chapter-list") or {}) do
            if c.time > 0 and c.time < duration then
                local cx = tl.x0 + (tl.x1 - tl.x0) * c.time / duration
                rect(out, GREY, 0, cx - 0.8 * s, tl.y0, cx + 0.8 * s, tl.y0 + 9 * s)
            end
        end
    end
    local cy = (tl.y0 + tl.y1) / 2
    text(out, tl.x0 + (36 + PAD) * s, cy, 15 * s, WHITE, format_time(time))
    text(out, tl.x1 - (36 + PAD) * s, cy, 15 * s, WHITE,
        duration > 0 and ("-" .. format_time(duration - time)) or format_time(0))
    draw_bar(out, l)
    draw_highlight(out, l, true)
    if TIPS[hovered] then draw_tip(out, l, hovered) end
end

local function render()
    opacity = 1
    if state.visible then
        stop_fade()
    elseif fade_start then
        opacity = 1 - (mp.get_time() - fade_start) / opts.fade_duration
        if opacity <= 0 then stop_fade() end
    end
    local l = (state.visible or fade_start) and layout()
    if l and state.visible then
        local p, b = l.panel, l.bar
        mp.set_mouse_area(p.x0, p.y0, p.x1, p.y1, SECTION)
        mp.set_mouse_area(b.x0, b.y0, b.x1, b.y1, BAR_SECTION)
    else
        mp.set_mouse_area(0, 0, 0, 0, SECTION)
        mp.set_mouse_area(0, 0, 0, 0, BAR_SECTION)
    end
    render_subs() -- the OSC showing or going moves them
    if not l then
        clear_thumb()
        overlay:remove()
        return
    end

    local out = {}
    draw_panel(out, l)

    if state.visible then draw_preview(out, l) else clear_thumb() end

    overlay.res_x, overlay.res_y = l.w, l.h
    overlay.data = table.concat(out, "\n")
    overlay:update()
end

---------------------------------------------------------------------------
-- Actions

-- The subtitle track of one of the languages: full subtitles before forced
-- ones and before those for the hard of hearing, then the one shown now.
local function subtitle(languages, current, taken)
    local best, best_rank
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "sub" and track.id ~= taken and speaks(track, languages) then
            -- Text before pictures, which the panel cannot show.
            local rank = (PICTURES[track.codec] and 8 or 0) + (track.forced and 4 or 0) + (track["hearing-impaired"] and 2 or 0)
                + (track.id == current and 0 or 1)
            if not best or rank < best_rank then best, best_rank = track.id, rank end
        end
    end
    return best
end

-- Turns on the two languages in their panel; turns the subtitles off when they
-- are on in just that way.
local function toggle_dual_subs()
    local sid, second = mp.get_property_number("sid"), mp.get_property_number("secondary-sid")
    local bottom = subtitle(opts.dual_bottom, sid)
    local top = subtitle(opts.dual_top, second, bottom)
    if not (bottom or top) then
        mp.osd_message(string.format("No subtitles in %s or %s", opts.dual_bottom, opts.dual_top))
        return
    end
    -- Picture subtitles are on where leave_panel puts them, in mpv's own places.
    local on = sid == bottom and second == top and (in_panel() or picture_shown()
        and mp.get_property_bool("sub-visibility", true)
        and mp.get_property_bool("secondary-sub-visibility", true)
        and mp.get_property_number("sub-pos") == 100
        and mp.get_property_number("secondary-sub-pos") == 0)
    -- Both off first: mpv does not select a track that the other one shows.
    mp.set_property("sid", "no")
    mp.set_property("secondary-sid", "no")
    mp.set_property_bool("sub-visibility", on)
    mp.set_property_bool("secondary-sub-visibility", on)
    if on then
        mp.osd_message("Subtitles off")
        return
    end
    if bottom then mp.set_property_number("sid", bottom) end
    if top then mp.set_property_number("secondary-sid", top) end
    if picture_shown() then
        leave_panel()
        mp.osd_message("Picture subtitles: shown without the panel")
    elseif not (bottom and top) then
        mp.osd_message("No subtitles in " .. (bottom and opts.dual_top or opts.dual_bottom))
    end
end

mp.add_key_binding(opts.dual_key ~= "" and opts.dual_key or nil, "dual-subs", toggle_dual_subs)

-- Turns one place's language on, or off when it is shown; the other place
-- is left alone unless it holds that very track.
local function toggle_place(name)
    local place = PLACES[name]
    local other = PLACES[name == "below" and "above" or "below"]
    local panel = in_panel() -- it shows the places' tracks; mpv's own stay hidden
    if shown(name) then
        mp.set_property(place.id, "no")
        -- With the panel's last track off, mpv shows what is picked next.
        if panel and not mp.get_property_number(other.id) then leave_panel() end
        return
    end
    local track = subtitle(opts[place.option], mp.get_property_number(place.id))
    if not track then
        mp.osd_message("No subtitles in " .. opts[place.option])
        return
    end
    -- mpv does not select a track that the other place shows.
    if mp.get_property_number(other.id) == track then mp.set_property(other.id, "no") end
    mp.set_property_number(place.id, track)
    if panel then return end
    mp.set_property_bool(place.visible, true)
    mp.set_property_number(place.pos, place.at)
end

local ACTIONS = {
    dual = toggle_dual_subs,
    below = function() toggle_place("below") end,
    above = function() toggle_place("above") end,
    vmute = function() mp.commandv("cycle", "mute") end,
    play = function() mp.commandv("cycle", "pause") end,
    audio = function() mp.commandv("script-binding", "select/select-aid") end,
    subs = function() mp.commandv("script-binding", "select/select-sid") end,
    subs2 = function() mp.commandv("script-binding", "select/select-secondary-sid") end,
    list = function() mp.commandv("script-binding", "select/select-playlist") end,
    chapters = function()
        state.chapters = not state.chapters
        save_state("chapters")
    end,
    full = function() mp.commandv("cycle", "fullscreen") end,
    prev = function() mp.commandv("playlist-prev") end,
    next = function() mp.commandv("playlist-next") end,
}

local function drag_to(l, x, y)
    local press = state.press
    -- A click that jitters is not a drag.
    if not press.moved and math.abs(x - press.x) <= 3 * l.s and math.abs(y - press.y) <= 3 * l.s then
        return
    end
    local box = press.size or l[press.box]
    local pw, ph = box.x1 - box.x0, box.y1 - box.y0
    -- The panel drags a docked slider along, which needs room on its side.
    local left, right = 0, 0
    if press.key == "pos" and state.snap then
        local side = BAR_W * l.s
        left, right = state.snap == "left" and side or 0, state.snap == "right" and side or 0
    end
    local cx = clamp(x - press.dx, pw / 2 + left, l.w - pw / 2 - right)
    local cy = clamp(y - press.dy, ph / 2, l.h - ph / 2)
    -- The subtitle panel is kept by its bottom: its height follows the text.
    if press.key == "sub" then cy = cy + ph / 2 end
    if press.key == "bar" then
        -- The magnet: near a side of the panel the slider goes there.
        local p = l.panel
        -- With the panel at a window's edge the place is that edge: docking
        -- there makes the panel give way.
        local places = {
            left = math.max(p.x0 - pw / 2, pw / 2),
            right = math.min(p.x1 + pw / 2, l.w - pw / 2),
        }
        state.snap = nil
        for side, at in pairs(places) do
            if math.abs(cx - at) <= SNAP * l.s and math.abs(cy - ph / 2 - p.y0) <= 2 * SNAP * l.s then
                state.snap, cx, cy = side, at, p.y0 + ph / 2
            end
        end
    end
    state[press.key] = { x = cx / l.w, y = cy / l.h }
    press.moved = true
    if press.key == "sub" then render_subs() end
end

local function apply_press(l)
    local press, m = state.press, state.mouse
    if press.kind == "drag" then
        drag_to(l, m.x, m.y)
    elseif press.kind == "seek" then
        -- Exact: a file may have a keyframe only at its start, to which a
        -- keyframe seek would go back.
        mp.commandv("seek", 100 * fraction(l.seek, m.x), "absolute-percent+exact")
    elseif press.kind == "vvolume" then
        local v = l.vvolume
        local level = clamp((v.y1 - m.y) / (v.y1 - v.y0), 0, 1)
        mp.set_property_number("volume", mp.get_property_number("volume-max", 100) * level)
    end
end

-- The pointer as it is now; the observed copy may be one event behind.
local function refresh_mouse()
    local m = mp.get_property_native("mouse-pos")
    if m then state.mouse = { x = m.x, y = m.y, hover = m.hover } end
end

local function restart_hide_timer()
    hide_timer:kill()
    hide_timer:resume()
end

local function finish_press(canceled)
    local press, l = state.press, layout()
    if canceled then
        if press and press.kind == "drag" then
            state[press.key] = press.origin
            if press.key == "bar" then state.snap = press.snap end
        end
        press = nil
    end
    state.dragged = press ~= nil and press.kind == "drag" and press.moved == true
    state.press = nil
    if press and l then
        if press.kind == "drag" and press.moved then
            save_state(press.key)
        elseif press.kind == "seek" then
            mp.commandv("seek", 100 * fraction(l.seek, state.mouse.x), "absolute-percent+exact")
        elseif press.kind == "button" and hit(l, state.mouse.x, state.mouse.y) == press.name then
            ACTIONS[press.name]()
        end
    end
    restart_hide_timer()
    render()
end

-- `routed` is the box whose section mpv chose for the click.
local function on_left(event, routed)
    refresh_mouse()
    if event.event == "down" then
        local l = layout()
        if routed == "sub" then
            local b = l and state.sub_box
            if not b then return end
            state.press = {
                kind = "drag", box = "sub", key = "sub", size = b, origin = state.sub,
                x = state.mouse.x, y = state.mouse.y,
                dx = state.mouse.x - (b.x0 + b.x1) / 2, dy = state.mouse.y - (b.y0 + b.y1) / 2,
            }
            return
        end
        if not (l and state.visible) then return end
        -- mpv routed the click here, so it is on that box even if the pointer
        -- has moved off it since, onto the other one too.
        local name = hit(l, state.mouse.x, state.mouse.y)
        local on_bar = name == "bar" or name == "vvolume" or name == "vmute"
        if not name or on_bar ~= (routed == "bar") then name = routed or "panel" end
        if name == "seek" or name == "vvolume" then
            state.press = { kind = name }
            apply_press(l)
        elseif name == "panel" or name == "bar" then
            local key = name == "bar" and "bar" or "pos"
            state.press = {
                kind = "drag",
                box = name,
                key = key,
                origin = state[key],
                snap = state.snap,
                x = state.mouse.x,
                y = state.mouse.y,
                dx = state.mouse.x - (l[name].x0 + l[name].x1) / 2,
                dy = state.mouse.y - (l[name].y0 + l[name].y1) / 2,
            }
        else
            state.press = { kind = "button", name = name }
        end
        render()
    elseif event.event == "up" and state.press then
        finish_press(event.canceled)
    end
end

local function on_double()
    refresh_mouse()
    local l = layout()
    local name = l and hit(l, state.mouse.x, state.mouse.y)
    if not state.dragged and (name == "panel" or name == "bar") then
        state.press = nil -- the second click has already started a drag
        if name == "panel" then
            state.pos = { x = 0.5, y = 0.82 }
        else
            state.bar, state.snap = { x = 0.97, y = 0.45 }, nil
        end
        save_state(name == "panel" and "pos" or "bar")
        render()
    end
end

local function on_sub_double()
    if not state.dragged then
        state.press = nil -- the second click has already started a drag
        state.sub = nil
        save_state("sub")
        render_subs()
    end
end

local function on_wheel(direction, event)
    if event.event == "up" then return end
    direction = direction * (event.scale or 1)
    refresh_mouse()
    local l = layout()
    local name = l and hit(l, state.mouse.x, state.mouse.y)
    if name == "seek" then
        mp.commandv("seek", direction * opts.seek_step, "relative+exact")
    elseif name == "vvolume" or name == "vmute" or name == "bar" then
        mp.commandv("add", "volume", direction * 2)
    end
end

---------------------------------------------------------------------------
-- Shuttle: the button held on the picture and dragged sideways seeks, the
-- faster the farther. A click without a drag pauses, as before.

local DRAG_SECTION = SECTION .. "-drag"
local DRAG_DEAD = 12        -- points the pointer may move and still click
local DRAG_REACH = 0.45     -- of the window's width, to the top speed
local DRAG_SLOWEST, DRAG_DOUBLINGS = 2, 6 -- 2x to 128x
local DRAG_EASE = 0.4       -- seconds the speed takes to close most of a change (UI feel)
local DRAG_FRAME = 0.05     -- seconds between steps of the motion (UI animation)
local drag

local function draw_shuttle()
    local w, h = mp.get_osd_size()
    if not w or w <= 0 or h <= 0 then return end
    local unit = mp.get_property_number("display-hidpi-scale", 1) * opts.scale
    local speed = math.abs(drag.rate)
    local label
    if speed < 0.5 then
        label = "II"
    else
        label = string.format(drag.rate < 0 and "\226\151\128\226\151\128  %d\195\151" or "%d\195\151  \226\150\182\226\150\182",
            math.floor(speed + 0.5))
    end
    local moved = drag.target - drag.from
    local where = format_time(drag.target) .. "   " .. (moved < 0 and "\226\136\146" or "+") .. format_time(math.abs(moved))
    local function line(y, size, str)
        return string.format("{\\an5\\pos(%.1f,%.1f)\\fs%.1f\\bord%.1f\\shad0\\1c&HFFFFFF&\\3c&H000000&}%s",
            w / 2, y, size, 2 * unit, str)
    end
    drag_overlay.res_x, drag_overlay.res_y = w, h
    drag_overlay.data = line(h * 0.2, 44 * unit, label) .. "\n" .. line(h * 0.2 + 40 * unit, 22 * unit, where)
    drag_overlay:update()
end

-- One seek at a time: the next goes where the time has got to meanwhile, when
-- mpv says the last one is done.
local function shuttle_seek()
    if not drag or not drag.active or drag.flying or drag.failed or math.abs(drag.target - drag.sought) < 0.1 then return end
    if mp.commandv("seek", drag.target, math.abs(drag.rate) > 4 and "absolute+keyframes" or "absolute+exact") then
        drag.sought, drag.flying = drag.target, true
    else
        drag.failed = true -- mpv has logged why; nothing to try again
    end
end

local function shuttle_step()
    if not drag or not drag.active then return end
    local now = mp.get_time()
    local dt = now - drag.at
    drag.at = now
    local w = mp.get_osd_size()
    if not w or w <= 0 then return end
    local dead = DRAG_DEAD * mp.get_property_number("display-hidpi-scale", 1)
    local dx = state.mouse.x - drag.x
    local goal = 0
    if math.abs(dx) > dead then
        local far = clamp((math.abs(dx) - dead) / (w * DRAG_REACH), 0, 1)
        goal = (dx < 0 and -1 or 1) * DRAG_SLOWEST * 2 ^ (DRAG_DOUBLINGS * far)
    end
    drag.rate = drag.rate + (goal - drag.rate) * (1 - math.exp(-dt / DRAG_EASE))
    -- A stream may not know its length: then only the start bounds it.
    local duration = mp.get_property_number("duration")
    drag.target = math.max(drag.target + drag.rate * dt, 0)
    if duration then drag.target = math.min(drag.target, math.max(duration - 0.5, 0)) end
    shuttle_seek()
    draw_shuttle()
end

local function shuttle_move()
    if not drag or drag.active then return end
    local dead = DRAG_DEAD * mp.get_property_number("display-hidpi-scale", 1)
    local position = mp.get_property_number("time-pos")
    if math.abs(state.mouse.x - drag.x) <= dead then return end
    drag.moved = true -- no longer a click, whether or not the file can be shuttled
    if not position or not mp.get_property_bool("seekable", true) then return end
    drag.active = true
    drag.paused = mp.get_property_bool("pause", false)
    drag.from, drag.target, drag.sought, drag.rate, drag.at = position, position, position, 0, mp.get_time()
    mp.set_property_bool("pause", true)
    drag.timer = mp.add_periodic_timer(DRAG_FRAME, shuttle_step)
    draw_shuttle()
end

local function shuttle_end(canceled)
    local held = drag
    drag = nil
    if not held then return end
    if held.active then
        held.timer:kill()
        drag_overlay:remove()
        -- Land on the time last shown, whatever is still on its way.
        if not canceled and not held.failed then mp.commandv("seek", held.target, "absolute+exact") end
        mp.set_property_bool("pause", held.paused)
    elseif not canceled and not held.moved then
        mp.commandv("cycle", "pause")
    end
end

local function on_drag(e)
    if e.event == "up" then
        shuttle_end(e.canceled)
    elseif e.event == "down" or e.event == "press" then
        shuttle_end(true)
        refresh_mouse()
        drag = { x = state.mouse.x }
        if e.event == "press" then shuttle_end(false) end
    end
end

mp.register_event("playback-restart", function()
    if drag then drag.flying = false end
    shuttle_seek()
end)
mp.register_event("end-file", function() shuttle_end(true) end)

-- A forced input section limited to the panel: mpv itself decides at the time of
-- each click whether it belongs to the panel, and does not drag the window
-- from there. The user's own bindings work everywhere else.
local HANDLERS = {
    { "MBTN_LEFT", "left", on_left, { complex = true } },
    { "MBTN_LEFT_DBL", "left-double", on_double },
    -- Does nothing, so that a right click on the panel does not reach the player.
    { "MBTN_RIGHT", "right", function() end },
    { "WHEEL_UP", "wheel-up", function(e) on_wheel(1, e) end, { complex = true, scalable = true } },
    { "WHEEL_DOWN", "wheel-down", function(e) on_wheel(-1, e) end, { complex = true, scalable = true } },
}

do
    for _, h in ipairs(HANDLERS) do
        mp.add_key_binding(nil, h[2], h[3], h[4])
    end
    mp.add_key_binding(nil, "bar-left", function(e) on_left(e, "bar") end, { complex = true })
    -- The whole picture, under every section enabled after it.
    if opts.drag_seek then
        mp.add_key_binding(nil, "drag", on_drag, { complex = true })
        mp.commandv("define-section", DRAG_SECTION,
            string.format("MBTN_LEFT script-binding %s/drag\n", mp.get_script_name()), "force")
        mp.commandv("enable-section", DRAG_SECTION)
    end
    -- The subtitle panel takes only the button that drags it. Enabled first: the
    -- OSC's sections win where they overlap, as the OSC is drawn on top.
    mp.add_key_binding(nil, "sub-left", function(e) on_left(e, "sub") end, { complex = true })
    mp.add_key_binding(nil, "sub-double", on_sub_double)
    mp.commandv("define-section", SUB_SECTION, string.format(
        "MBTN_LEFT script-binding %s/sub-left\nMBTN_LEFT_DBL script-binding %s/sub-double\n",
        mp.get_script_name(), mp.get_script_name()), "force")
    mp.set_mouse_area(0, 0, 0, 0, SUB_SECTION)
    mp.commandv("enable-section", SUB_SECTION)
    -- The same keys in both, but a click tells which box it was on. The vertical
    -- slider's section is enabled last: where the two overlap, mpv prefers it,
    -- as it is drawn on top.
    for _, pair in ipairs({ { SECTION, "left" }, { BAR_SECTION, "bar-left" } }) do
        local section, left = pair[1], pair[2]
        local lines = {}
        for _, h in ipairs(HANDLERS) do
            local name = h[2] == "left" and left or h[2]
            lines[#lines + 1] = string.format("%s script-binding %s/%s", h[1], mp.get_script_name(), name)
        end
        mp.commandv("define-section", section, table.concat(lines, "\n") .. "\n", "force")
        mp.set_mouse_area(0, 0, 0, 0, section)
        mp.commandv("enable-section", section)
    end
end

local function fade_out()
    if state.visible and opts.fade_duration > 0 then
        fade_start = mp.get_time()
        fade_timer:resume()
    end
    state.visible = false
end

local function hide()
    local l, m = layout(), state.mouse
    if state.press or (l and m.hover and hit(l, m.x, m.y)) then return end
    fade_out()
    render()
end

---------------------------------------------------------------------------
-- Events

hide_timer = mp.add_timeout(opts.hide_timeout, hide)
hide_timer:kill()
-- Redraws the fade-out; runs only while one is in progress.
fade_timer = mp.add_periodic_timer(1 / 60, render)
fade_timer:kill()

-- While the window switches to or from fullscreen mpv reports for a moment that
-- the pointer has left it; the panel stays.
local switching_until = 0

mp.observe_property("fullscreen", "bool", function()
    switching_until = mp.get_time() + 1
    if state.visible then
        restart_hide_timer()
        render() -- the fullscreen button shows the state
    end
end)

mp.observe_property("mouse-pos", "native", function(_, mouse)
    if not mouse then return end
    local moved = mouse.x ~= state.mouse.x or mouse.y ~= state.mouse.y
    state.mouse = { x = mouse.x, y = mouse.y, hover = mouse.hover }
    shuttle_move()
    if state.press then
        local l = layout()
        if l then apply_press(l) end
    elseif not mouse.hover then
        if mp.get_time() >= switching_until then fade_out() end
    elseif moved and not mp.get_property_bool("idle-active", false) then
        state.visible = true
        restart_hide_timer()
    end
    render()
end)

local function redraw()
    render_subs()
    if state.visible then render() end
end

-- A resize can move the panel away from a resting pointer.
mp.observe_property("osd-dimensions", "native", function()
    render_subs()
    if state.visible then
        restart_hide_timer()
        render()
    end
end)

for _, name in ipairs({ "time-pos", "duration", "pause", "mute", "volume", "chapter-list",
    "display-hidpi-scale", "sid", "secondary-sid", "sub-visibility", "secondary-sub-visibility",
    "track-list", "sub-text", "secondary-sub-text", "sub-scale", "sub-font-size", "sub-font",
    "sub-color", "sub-outline-color", "sub-outline-size", "sub-margin-y", "sub-pos" }) do
    mp.observe_property(name, "native", redraw)
end
-- The cache grows many times a second: only the shown panel follows it.
mp.observe_property("demuxer-cache-state", "native", function()
    if state.visible then render() end
end)

mp.observe_property("idle-active", "bool", function(_, idle)
    if idle then
        if state.press then finish_press(true) end
        state.visible = false
        stop_fade()
        render()
    end
end)

mp.register_script_message("thumbfast-info", function(json)
    local data = utils.parse_json(json)
    if type(data) == "table" and data.width and data.height then
        thumbfast = data
    else
        msg.error("thumbfast-info: unexpected payload")
    end
end)

load_position()
mp.set_property("osc", "no")
