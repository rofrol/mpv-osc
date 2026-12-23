-- A draggable on-screen controller for mpv, with thumbfast support, in four
-- looks: "iina", "uosc", after https://github.com/tomasklaen/uosc, and the
-- uosc one with slightly rounded corners, "soft", or none, "square".
-- Drag the panel by its background; double-click the background to reset it.

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"
local options = require "mp.options"

local opts = {
    style = "iina",     -- "iina", "uosc", "soft" or "square"
    scale = 1,          -- extra size factor
    hide_timeout = 1.5, -- seconds without mouse movement before the panel hides (UI behaviour)
    seek_step = 10,     -- seconds for the rewind and forward buttons
    bg_alpha = 40,      -- panel transparency, 0 (opaque) to 255
    fade_duration = 0.2, -- seconds of the fade-out, 0 to hide at once (UI animation)
}
options.read_options(opts, "iina-osc")
-- The looks, in the order the style button goes through them.
local NEXT_STYLE = { iina = "uosc", uosc = "soft", soft = "square", square = "iina" }
local STYLE_NAME = { iina = "IINA", uosc = "uosc", soft = "soft", square = "square" }
if not NEXT_STYLE[opts.style] then
    msg.warn("unknown style '" .. tostring(opts.style) .. "', using iina")
    opts.style = "iina"
end
if not (opts.scale > 0) then opts.scale = 1 end
if not (opts.hide_timeout > 0) then opts.hide_timeout = 1.5 end
if not (opts.seek_step > 0) then opts.seek_step = 10 end
if not (opts.bg_alpha >= 0 and opts.bg_alpha <= 255) then opts.bg_alpha = 40 end
if not (opts.fade_duration >= 0 and opts.fade_duration <= 10) then opts.fade_duration = 0.2 end

-- Panel geometry in layout units; one unit is `s` OSD pixels.
local PANEL_W, PANEL_H = 460, 79
local UOSC_TIMELINE_H = 36

local overlay = mp.create_osd_overlay("ass-events")
local thumbfast = { width = 0, height = 0, disabled = true }

local state = {
    visible = false,
    mouse = { x = -1, y = -1, hover = false },
    -- Panel centre as a fraction of the window, so it survives resizes.
    pos = { x = 0.5, y = 0.82 },
    dragged = false, -- the last finished press moved the panel
    press = nil,  -- nil, or { kind = "drag" | "seek" | "volume" | "button", ... }
    thumb_shown = false,
    remaining = false,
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

local function saved_style(data)
    if data and NEXT_STYLE[data.style] then return data.style end
    return nil
end

local function load_position()
    local path = state_path()
    local data = read_state(path)
    if not data then return end
    opts.style = saved_style(data) or opts.style
    if type(data.x) == "number" and type(data.y) == "number" then
        state.pos = { x = clamp(data.x, 0, 1), y = clamp(data.y, 0, 1) }
    else
        msg.warn("ignoring unreadable " .. path)
    end
end

-- Writes only what was just changed: the style, given by the button that picks
-- one, or else the position. The other stays as in the file, where another
-- player may have changed it.
local function save_state(style)
    local path = state_path()
    if not path then return end
    local data, pos = read_state(path), state.pos
    if style and data and type(data.x) == "number" and type(data.y) == "number" then pos = data end
    style = style or saved_style(data)
    local tmp = path .. ".tmp"
    local file, err = io.open(tmp, "w")
    if not file then
        -- mpv creates its state directory only when it first needs it.
        mp.command_native({ name = "subprocess", playback_only = false,
            args = { "mkdir", "-p", (utils.split_path(path)) } })
        file, err = io.open(tmp, "w")
    end
    if not file then
        msg.warn("cannot save the panel state: " .. tostring(err))
        return
    end
    local ok = file:write(utils.format_json({ x = pos.x, y = pos.y, style = style }))
    ok = file:close() and ok
    if ok then ok, err = os.rename(tmp, path) end
    if not ok then msg.warn("cannot save the panel state: " .. tostring(err)) end
end

---------------------------------------------------------------------------
-- Layout

local function layout()
    local w, h = mp.get_osd_size()
    if not w or w <= 0 or h <= 0 then return nil end
    local hidpi = mp.get_property_number("display-hidpi-scale", 1)
    -- Constant in points, like IINA: the same size windowed and in fullscreen.
    local s = hidpi * opts.scale
    s = math.min(s, w / (PANEL_W + 8), h / (PANEL_H + 8))

    local pw, ph = PANEL_W * s, PANEL_H * s
    local x = clamp(state.pos.x * w - pw / 2, 0, w - pw)
    local y = clamp(state.pos.y * h - ph / 2, 0, h - ph)

    local function box(ux, uy, uw, uh)
        return { x0 = x + ux * s, y0 = y + uy * s, x1 = x + (ux + uw) * s, y1 = y + (uy + uh) * s }
    end

    -- Both looks have the same panel and style button, so that the button stays
    -- under the pointer after a switch.
    local style = box(132, 14, 24, 24)

    if opts.style ~= "iina" then
        local function button(ux) return box(ux, 10, 32, 32) end
        local timeline = box(0, PANEL_H - UOSC_TIMELINE_H, PANEL_W, UOSC_TIMELINE_H)
        return {
            w = w, h = h, s = s,
            panel = box(0, 0, PANEL_W, PANEL_H),
            -- A button is 32 units and its icon 22, so 4 between buttons leaves
            -- 14 between icons; the slider has no padding, so 9 on its sides
            -- leaves 14 there too. The style button stays over the IINA one.
            play = button(8), mute = button(44), volume = box(85, 14, 38, 24),
            style = button(132),
            subs = button(168), subs2 = button(204), audio = button(240),
            prev = button(312), list = button(348), next = button(384), full = button(420),
            timeline = timeline, seek = timeline,
        }
    end

    return {
        w = w, h = h, s = s,
        panel = box(0, 0, PANEL_W, PANEL_H),
        style = style,
        mute = box(14, 14, 24, 24),
        volume = box(44, 18, 70, 16),
        back = box(168, 9, 34, 34),
        play = box(212, 8, 36, 36),
        forward = box(258, 9, 34, 34),
        audio = box(314, 14, 24, 24),
        subs = box(342, 14, 24, 24),
        subs2 = box(370, 14, 24, 24),
        list = box(398, 14, 24, 24),
        full = box(426, 14, 24, 24),
        time_left = box(12, 51, 62, 16),
        seek = box(80, 51, 300, 16),
        time_right = box(386, 51, 62, 16),
    }
end

local function inside(box, x, y)
    return x >= box.x0 and x <= box.x1 and y >= box.y0 and y <= box.y1
end

local BUTTONS = { "mute", "back", "play", "forward", "audio", "subs", "subs2", "list", "full", "time_right",
    "prev", "next", "style" }
local SLIDERS = { "seek", "volume" }

local function hit(l, x, y)
    for _, name in ipairs(SLIDERS) do
        if inside(l[name], x, y) then return name end
    end
    for _, name in ipairs(BUTTONS) do
        -- A style lays out only its own buttons.
        if l[name] and inside(l[name], x, y) then return name end
    end
    if inside(l.panel, x, y) then return "panel" end
    return nil
end

local function fraction(box, x)
    return clamp((x - box.x0) / (box.x1 - box.x0), 0, 1)
end

---------------------------------------------------------------------------
-- Drawing

local WHITE, GREY, LIGHT, DARK, BLACK = "FFFFFF", "A0A0A0", "C8C8C8", "555555", "1E1A1A"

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
    if opts.style == "square" then r = 0 elseif opts.style == "soft" and r then r = r / 2 end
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

-- A thin line around a rounded rectangle: the outline of an invisible fill.
local function outline(out, color, alpha, box, r, width)
    out[#out + 1] = string.format(
        "{\\an7\\pos(0,0)\\shad0\\1a&HFF&\\bord%.1f\\3c&H%s&\\3a&H%02X&\\p1}%s{\\p0}",
        width, color, faded(alpha), rounded_path(box.x0, box.y0, box.x1, box.y1, r))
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

-- A line through the points, `width` thick with round ends and joints.
local function stroke(width, p)
    local parts, half = {}, width / 2
    for i = 1, #p - 3, 2 do
        local x0, y0, x1, y1 = p[i], p[i + 1], p[i + 2], p[i + 3]
        local angle = math.atan2(y1 - y0, x1 - x0)
        local outlined = {}
        for _, cap in ipairs({ { x0, y0, math.pi / 2 }, { x1, y1, -math.pi / 2 } }) do
            for step = 0, 6 do
                local a = angle + cap[3] + step * math.pi / 6
                outlined[#outlined + 1] = point(cap[1] + half * math.cos(a), cap[2] + half * math.sin(a))
            end
        end
        parts[#parts + 1] = "m " .. outlined[1] .. " l " .. table.concat(outlined, " ", 2)
    end
    return table.concat(parts, " ")
end

-- The same line with square ends and pointed (miter) joints. The path is closed
-- when it ends where it starts.
local function sharp_stroke(width, p)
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

-- One line weight for every icon; only play, pause and the speaker's body are
-- filled. "square" leaves no corner or line end rounded; "soft" rounds corners
-- less than "uosc".
local function icon_set(look)
    local square, soft = look == "square", look == "soft"
    local LINE, CORNER = 2, square and 0 or soft and 0.7 or 1.5
    local stroke = square and sharp_stroke or stroke
    local function line(p) return stroke(LINE, p) end

    -- A screen-like frame.
    local function frame(x0, y0, x1, y1, r)
        if square then return line({ x0, y0, x1, y0, x1, y1, x0, y1, x0, y0 }) end
        if soft then r = r / 2 end
        local p = {}
        for _, c in ipairs({ { x0 + r, y0 + r, 180 }, { x1 - r, y0 + r, 270 }, { x1 - r, y1 - r, 0 },
            { x0 + r, y1 - r, 90 } }) do
            for _, v in ipairs(arc(c[1], c[2], r, c[3], c[3] + 90)) do p[#p + 1] = v end
        end
        p[#p + 1], p[#p + 2] = p[1], p[2]
        return line(p)
    end

    local SPEAKER = polygon(CORNER, { 2, 8.5, 6, 8.5, 12, 3.5, 12, 20.5, 6, 15.5, 2, 15.5 })
    -- A circle open at the top with an arrow head; the seek step is written inside.
    local FORWARD = join(line(arc(12, 13, 9.5, -35, 270)), polygon(CORNER, { 11, -0.5, 17, 3.5, 11, 7.5 }))
    -- Mirrored, so its subpaths all run the other way together.
    local BACK = FORWARD:gsub("(%-?[%d.]+) (%-?[%d.]+)", function(x, y) return point(24 - x, y) end)

    return {
        play = polygon(CORNER, { 6, 3, 21, 12, 6, 21 }),
        pause = join(polygon(CORNER, { 5, 3, 10, 3, 10, 21, 5, 21 }), polygon(CORNER, { 14, 3, 19, 3, 19, 21, 14, 21 })),
        back = BACK,
        forward = FORWARD,
        speaker = join(SPEAKER, line(arc(11, 12, 5.5, -45, 45)), line(arc(11, 12, 10, -48, 48))),
        muted = join(SPEAKER, line({ 15.5, 9, 21.5, 15 }), line({ 21.5, 9, 15.5, 15 })),
        audio = join(line({ 4, 10, 4, 14 }), line({ 9.3, 6, 9.3, 18 }), line({ 14.6, 3, 14.6, 21 }),
            line({ 20, 8, 20, 16 })),
        subs = join(frame(2, 4, 22, 20, 4), line({ 6.5, 14.5, 10, 14.5 }), line({ 14, 14.5, 17.5, 14.5 })),
        -- The second subtitle track: an empty frame with "2" written inside.
        subs2 = frame(2, 4, 22, 20, 4),
        list = join(line({ 4, 6, 4, 6 }), line({ 4, 12, 4, 12 }), line({ 4, 18, 4, 18 }),
            line({ 9, 6, 21, 6 }), line({ 9, 12, 21, 12 }), line({ 9, 18, 21, 18 })),
        full = join(line({ 3, 9, 3, 3, 9, 3 }), line({ 15, 3, 21, 3, 21, 9 }),
            line({ 21, 15, 21, 21, 15, 21 }), line({ 9, 21, 3, 21, 3, 15 })),
        prev = line({ 15, 5, 8, 12, 15, 19 }),
        next = line({ 9, 5, 16, 12, 9, 19 }),
        -- A painter's palette: the style switch.
        style = join((square or soft) and frame(2, 2, 22, 22, 4) or line(arc(12, 12, 10, 0, 360)), stroke(3, { 7.5, 10, 7.5, 10 }),
            stroke(3, { 12, 7, 12, 7 }), stroke(3, { 16.5, 10, 16.5, 10 }), stroke(3, { 14, 16.5, 14, 16.5 })),
    }
end

local ICON_SETS = { uosc = icon_set("uosc"), soft = icon_set("soft"), square = icon_set("square") }

local function icons()
    return ICON_SETS[opts.style] or ICON_SETS.uosc
end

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

    rect(out, BLACK, opts.bg_alpha, cx - half - 3 * s, top - 3 * s, cx + half + 3 * s, top + height, 4 * s)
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

local function stop_fade()
    fade_start = nil
    fade_timer:kill()
end

local function padded(b, pad)
    return { x0 = b.x0 + pad, y0 = b.y0 + pad, x1 = b.x1 - pad, y1 = b.y1 - pad }
end

-- The button under the pointer, or the one being pressed, is highlighted.
local function draw_highlight(out, l, radius)
    local s = l.s
    local m, press = state.mouse, state.press
    local hovered = state.visible and m.hover and hit(l, m.x, m.y)
    if press and not (press.kind == "button" and press.name == hovered) then hovered = nil end
    for _, name in ipairs(BUTTONS) do
        if name == hovered and l[name] then
            local b = l[name]
            rect(out, WHITE, 215, b.x0 - s, b.y0 - s, b.x1 + s, b.y1 + s, radius * s)
        end
    end
    return hovered
end

-- Says what the style button does, above it where there is room.
local function draw_style_tip(out, l)
    local s, b = l.s, l.style
    local label = "Switch to " .. STYLE_NAME[NEXT_STYLE[opts.style]] .. " style"
    local half, height = 64 * s, 18 * s
    local cx = clamp((b.x0 + b.x1) / 2, half, l.w - half)
    local top = l.panel.y0 - height - 4 * s
    if top < 0 then top = l.panel.y1 + 4 * s end
    rect(out, BLACK, 0, cx - half, top, cx + half, top + height, 4 * s)
    text(out, cx, top + height / 2, 12 * s, WHITE, label)
end

local function draw_iina(out, l)
    local s = l.s
    local p = l.panel
    rect(out, BLACK, opts.bg_alpha, p.x0, p.y0, p.x1, p.y1, 16 * s)
    outline(out, WHITE, 215, p, 16 * s, 0.7 * s)
    local hovered = draw_highlight(out, l, 7)
    local m, press = state.mouse, state.press

    local muted = mp.get_property_bool("mute", false)
    icon(out, LIGHT, padded(l.mute, 3 * s), muted and icons().muted or icons().speaker)

    local function slider(box, value, knob_w, knob_h)
        local cy = (box.y0 + box.y1) / 2
        local x = box.x0 + (box.x1 - box.x0) * value
        rect(out, DARK, 0, box.x0, cy - 2 * s, box.x1, cy + 2 * s, 2 * s)
        rect(out, GREY, 0, box.x0, cy - 2 * s, x, cy + 2 * s, 2 * s)
        return x, cy, function()
            rect(out, WHITE, 0, x - knob_w * s / 2, cy - knob_h * s / 2,
                x + knob_w * s / 2, cy + knob_h * s / 2, math.min(knob_w, knob_h) * s / 2)
        end
    end

    local volume_max = mp.get_property_number("volume-max", 100)
    local volume = mp.get_property_number("volume", 0)
    local _, _, volume_knob = slider(l.volume, clamp(volume / volume_max, 0, 1), 12, 9)
    volume_knob()

    for _, name in ipairs({ "back", "forward" }) do
        local b = l[name]
        icon(out, LIGHT, padded(b, 4 * s), icons()[name])
        text(out, (b.x0 + b.x1) / 2, (b.y0 + b.y1) / 2 + 1.5 * s, 11 * s, LIGHT,
            string.format("%g", opts.seek_step))
    end
    icon(out, WHITE, padded(l.play, 6 * s), mp.get_property_bool("pause", false) and icons().play or icons().pause)
    for _, name in ipairs({ "style", "audio", "subs", "subs2", "list", "full" }) do
        icon(out, LIGHT, padded(l[name], 3 * s), icons()[name])
    end
    text(out, (l.subs2.x0 + l.subs2.x1) / 2, (l.subs2.y0 + l.subs2.y1) / 2, 12 * s, LIGHT, "2")

    local time = mp.get_property_number("time-pos", 0)
    local duration = mp.get_property_number("duration", 0)
    local _, cy, seek_knob = slider(l.seek, duration > 0 and clamp(time / duration, 0, 1) or 0, 4, 14)
    -- Chapter marks show only while the pointer is at the seek bar, so that a
    -- film with many of them keeps a smooth bar.
    local at_seek
    if press then at_seek = press.kind == "seek" else at_seek = m.hover and inside(l.seek, m.x, m.y) end
    if state.visible and at_seek and duration > 0 then
        for _, c in ipairs(mp.get_property_native("chapter-list") or {}) do
            if c.time > 0 and c.time < duration then
                local x = l.seek.x0 + (l.seek.x1 - l.seek.x0) * c.time / duration
                rect(out, GREY, 0, x - 0.6 * s, cy - 8 * s, x + 0.6 * s, cy - 4 * s)
            end
        end
    end
    seek_knob()

    local right = state.remaining and ("-" .. format_time(duration - time)) or format_time(duration)
    text(out, (l.time_left.x0 + l.time_left.x1) / 2, cy, 15 * s, LIGHT, format_time(time))
    text(out, (l.time_right.x0 + l.time_right.x1) / 2, cy, 15 * s, LIGHT, right)

    return hovered
end

-- uosc's look: flat black, small corners, a tall timeline with a thin position
-- line.
local function draw_uosc(out, l)
    local s = l.s
    local p, tl, v = l.panel, l.timeline, l.volume
    rect(out, BLACK, opts.bg_alpha, p.x0, p.y0, p.x1, p.y1, 4 * s)
    local hovered = draw_highlight(out, l, 4)

    icon(out, WHITE, padded(l.play, 5 * s), mp.get_property_bool("pause", false) and icons().play or icons().pause)
    icon(out, WHITE, padded(l.mute, 5 * s), mp.get_property_bool("mute", false) and icons().muted or icons().speaker)
    for _, name in ipairs({ "subs", "subs2", "audio", "prev", "list", "next", "full" }) do
        icon(out, WHITE, padded(l[name], 5 * s), icons()[name])
    end
    icon(out, WHITE, padded(l.style, 5 * s), icons().style)
    text(out, (l.subs2.x0 + l.subs2.x1) / 2, (l.subs2.y0 + l.subs2.y1) / 2, 13 * s, WHITE, "2")

    local volume_max = mp.get_property_number("volume-max", 100)
    local level = clamp(mp.get_property_number("volume", 0) / volume_max, 0, 1)
    -- The volume is a small timeline: a thin position line over the panel, the
    -- number at the other end, and a mark at 100% like a chapter's. It is lighter
    -- than the panel, and lighter still up to the level, so that it does not
    -- read as a part of the timeline under it.
    local vx = v.x0 + (v.x1 - v.x0) * level
    rect(out, WHITE, 228, v.x0, v.y0, v.x1, v.y1, 4 * s)
    if level > 0 then rect(out, WHITE, 228, v.x0, v.y0, vx, v.y1, 4 * s) end
    if volume_max > 100 then
        local nx = v.x0 + (v.x1 - v.x0) * 100 / volume_max
        rect(out, GREY, 0, nx - 0.8 * s, v.y0, nx + 0.8 * s, v.y0 + 6 * s)
    end
    rect(out, WHITE, 0, clamp(vx - s, v.x0, v.x1 - 2 * s), v.y0, clamp(vx + s, v.x0 + 2 * s, v.x1), v.y1)
    local pointer = state.mouse
    if state.visible and pointer.hover and inside(v, pointer.x, pointer.y) then
        rect(out, WHITE, 150, pointer.x - 0.5 * s, v.y0, pointer.x + 0.5 * s, v.y1)
    end
    text(out, level > 0.5 and v.x0 + 11 * s or v.x1 - 11 * s, (v.y0 + v.y1) / 2, 13 * s, WHITE,
        string.format("%.0f", mp.get_property_number("volume", 0)))

    local time = mp.get_property_number("time-pos", 0)
    local duration = mp.get_property_number("duration", 0)
    local x = tl.x0 + (tl.x1 - tl.x0) * (duration > 0 and clamp(time / duration, 0, 1) or 0)
    rect(out, WHITE, 0, clamp(x - s, tl.x0, tl.x1 - 2 * s), tl.y0, clamp(x + s, tl.x0 + 2 * s, tl.x1), tl.y1)
    local m = state.mouse
    if state.visible and m.hover and inside(tl, m.x, m.y) then
        rect(out, WHITE, 150, m.x - 0.5 * s, tl.y0, m.x + 0.5 * s, tl.y1)
    end
    -- Chapter marks: short lines inside the timeline, only with the pointer at it.
    local press, at_seek = state.press
    if press then at_seek = press.kind == "seek" else at_seek = m.hover and inside(tl, m.x, m.y) end
    if state.visible and at_seek and duration > 0 then
        for _, c in ipairs(mp.get_property_native("chapter-list") or {}) do
            if c.time > 0 and c.time < duration then
                local cx = tl.x0 + (tl.x1 - tl.x0) * c.time / duration
                rect(out, GREY, 0, cx - 0.8 * s, tl.y0, cx + 0.8 * s, tl.y0 + 9 * s)
            end
        end
    end
    local cy = (tl.y0 + tl.y1) / 2
    text(out, tl.x0 + 36 * s, cy, 15 * s, WHITE, format_time(time))
    text(out, tl.x1 - 36 * s, cy, 15 * s, WHITE,
        duration > 0 and ("-" .. format_time(duration - time)) or format_time(0))

    return hovered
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
        local p = l.panel
        mp.set_mouse_area(p.x0, p.y0, p.x1, p.y1, SECTION)
    else
        mp.set_mouse_area(0, 0, 0, 0, SECTION)
    end
    if not l then
        clear_thumb()
        overlay:remove()
        return
    end

    local out = {}
    local hovered = (opts.style == "iina" and draw_iina or draw_uosc)(out, l)

    if state.visible then draw_preview(out, l) else clear_thumb() end
    if hovered == "style" then draw_style_tip(out, l) end

    overlay.res_x, overlay.res_y = l.w, l.h
    overlay.data = table.concat(out, "\n")
    overlay:update()
end

---------------------------------------------------------------------------
-- Actions

local ACTIONS = {
    mute = function() mp.commandv("cycle", "mute") end,
    play = function() mp.commandv("cycle", "pause") end,
    back = function() mp.commandv("seek", -opts.seek_step, "relative+exact") end,
    forward = function() mp.commandv("seek", opts.seek_step, "relative+exact") end,
    audio = function() mp.commandv("script-binding", "select/select-aid") end,
    subs = function() mp.commandv("script-binding", "select/select-sid") end,
    subs2 = function() mp.commandv("script-binding", "select/select-secondary-sid") end,
    list = function() mp.commandv("script-binding", "select/select-playlist") end,
    full = function() mp.commandv("cycle", "fullscreen") end,
    time_right = function() state.remaining = not state.remaining end,
    prev = function() mp.commandv("playlist-prev") end,
    next = function() mp.commandv("playlist-next") end,
    style = function()
        opts.style = NEXT_STYLE[opts.style]
        save_state(opts.style)
    end,
}

-- Right click on the arrows changes the playlist item.
local ALT_ACTIONS = {
    back = function() mp.commandv("playlist-prev") end,
    forward = function() mp.commandv("playlist-next") end,
}

local function drag_to(l, x, y)
    local press = state.press
    -- A click that jitters is not a drag.
    if not press.moved and math.abs(x - press.x) <= 3 * l.s and math.abs(y - press.y) <= 3 * l.s then
        return
    end
    local pw, ph = l.panel.x1 - l.panel.x0, l.panel.y1 - l.panel.y0
    local cx = clamp(x - press.dx, pw / 2, l.w - pw / 2)
    local cy = clamp(y - press.dy, ph / 2, l.h - ph / 2)
    state.pos = { x = cx / l.w, y = cy / l.h }
    press.moved = true
end

local function apply_press(l)
    local press, m = state.press, state.mouse
    if press.kind == "drag" then
        drag_to(l, m.x, m.y)
    elseif press.kind == "seek" then
        mp.commandv("seek", 100 * fraction(l.seek, m.x), "absolute-percent+keyframes")
    elseif press.kind == "volume" then
        mp.set_property_number("volume", mp.get_property_number("volume-max", 100) * fraction(l.volume, m.x))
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
        if press and press.kind == "drag" then state.pos = press.origin end
        press = nil
    end
    state.dragged = press ~= nil and press.kind == "drag" and press.moved == true
    state.press = nil
    if press and l then
        if press.kind == "drag" and press.moved then
            save_state()
        elseif press.kind == "seek" then
            mp.commandv("seek", 100 * fraction(l.seek, state.mouse.x), "absolute-percent+exact")
        elseif press.kind == "button" and hit(l, state.mouse.x, state.mouse.y) == press.name then
            ACTIONS[press.name]()
        end
    end
    restart_hide_timer()
    render()
end

local function on_left(event)
    refresh_mouse()
    if event.event == "down" then
        local l = layout()
        if not (l and state.visible) then return end
        -- mpv routed the click here, so it is on the panel even if the pointer
        -- has moved off it since.
        local name = hit(l, state.mouse.x, state.mouse.y) or "panel"
        if name == "seek" or name == "volume" then
            state.press = { kind = name }
            apply_press(l)
        elseif name == "panel" then
            state.press = {
                kind = "drag",
                origin = state.pos,
                x = state.mouse.x,
                y = state.mouse.y,
                dx = state.mouse.x - (l.panel.x0 + l.panel.x1) / 2,
                dy = state.mouse.y - (l.panel.y0 + l.panel.y1) / 2,
            }
        else
            state.press = { kind = "button", name = name }
        end
        render()
    elseif event.event == "up" and state.press then
        finish_press(event.canceled)
    end
end

local function on_right()
    refresh_mouse()
    local l = layout()
    local name = l and hit(l, state.mouse.x, state.mouse.y)
    if ALT_ACTIONS[name] then ALT_ACTIONS[name]() end
end

local function on_double()
    refresh_mouse()
    local l = layout()
    if l and not state.dragged and hit(l, state.mouse.x, state.mouse.y) == "panel" then
        state.press = nil -- the second click has already started a drag
        state.pos = { x = 0.5, y = 0.82 }
        save_state()
        render()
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
    elseif name == "volume" or name == "mute" then
        mp.commandv("add", "volume", direction * 2)
    end
end

-- A forced input section limited to the panel: mpv itself decides at the time of
-- each click whether it belongs to the panel, and does not drag the window
-- from there. The user's own bindings work everywhere else.
local HANDLERS = {
    { "MBTN_LEFT", "left", on_left, { complex = true } },
    { "MBTN_LEFT_DBL", "left-double", on_double },
    { "MBTN_RIGHT", "right", on_right },
    { "WHEEL_UP", "wheel-up", function(e) on_wheel(1, e) end, { complex = true, scalable = true } },
    { "WHEEL_DOWN", "wheel-down", function(e) on_wheel(-1, e) end, { complex = true, scalable = true } },
}

do
    local lines = {}
    for _, h in ipairs(HANDLERS) do
        mp.add_key_binding(nil, h[2], h[3], h[4])
        lines[#lines + 1] = string.format("%s script-binding %s/%s", h[1], mp.get_script_name(), h[2])
    end
    mp.commandv("define-section", SECTION, table.concat(lines, "\n") .. "\n", "force")
    mp.set_mouse_area(0, 0, 0, 0, SECTION)
    mp.commandv("enable-section", SECTION)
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
    if state.press or (l and m.hover and inside(l.panel, m.x, m.y)) then return end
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
-- the pointer has left it; the panel stays, like IINA's.
local switching_until = 0

mp.observe_property("fullscreen", "bool", function()
    switching_until = mp.get_time() + 1
    if state.visible then restart_hide_timer() end
end)

mp.observe_property("mouse-pos", "native", function(_, mouse)
    if not mouse then return end
    local moved = mouse.x ~= state.mouse.x or mouse.y ~= state.mouse.y
    state.mouse = { x = mouse.x, y = mouse.y, hover = mouse.hover }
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
    if state.visible then render() end
end

-- A resize can move the panel away from a resting pointer.
mp.observe_property("osd-dimensions", "native", function()
    if state.visible then
        restart_hide_timer()
        render()
    end
end)

for _, name in ipairs({ "time-pos", "duration", "pause", "mute", "volume", "chapter-list",
    "display-hidpi-scale" }) do
    mp.observe_property(name, "native", redraw)
end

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
