-- An on-screen controller for mpv, with thumbfast support, in two styles:
-- "iina", a draggable panel (drag it by its background; double-click the
-- background to reset it), and "uosc", a full-width timeline with controls
-- above it, modelled on the look of https://github.com/tomasklaen/uosc.
-- A button switches between them.

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"
local options = require "mp.options"

local opts = {
    style = "iina",     -- "iina" or "uosc"
    scale = 1,          -- extra size factor
    hide_timeout = 1.5, -- seconds without mouse movement before the panel hides (UI behaviour)
    seek_step = 10,     -- seconds for the rewind and forward buttons
    bg_alpha = 40,      -- panel transparency, 0 (opaque) to 255
    fade_duration = 0.2, -- seconds of the fade-out, 0 to hide at once (UI animation)
}
options.read_options(opts, "iina-osc")
if opts.style ~= "iina" and opts.style ~= "uosc" then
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
-- The uosc style: sizes as in uosc's defaults, and the window it shrinks below.
local TIMELINE_H, BUTTON, MARGIN, SPACING, TOP_H = 40, 32, 8, 2, 40
local UOSC_MIN_W, UOSC_MIN_H = 400, 300
-- Pointer distances at which a uosc element is fully shown and fully hidden.
local PROXIMITY_IN, PROXIMITY_OUT = 40, 120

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
    if data and (data.style == "iina" or data.style == "uosc") then return data.style end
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
        msg.warn("cannot save the panel position and style: " .. tostring(err))
        return
    end
    local ok = file:write(utils.format_json({ x = pos.x, y = pos.y, style = style }))
    ok = file:close() and ok
    if ok then ok, err = os.rename(tmp, path) end
    if not ok then msg.warn("cannot save the panel position and style: " .. tostring(err)) end
end

---------------------------------------------------------------------------
-- Layout

local function iina_layout(w, h, s)
    s = math.min(s, w / (PANEL_W + 8), h / (PANEL_H + 8))

    local pw, ph = PANEL_W * s, PANEL_H * s
    local x = clamp(state.pos.x * w - pw / 2, 0, w - pw)
    local y = clamp(state.pos.y * h - ph / 2, 0, h - ph)

    local function box(ux, uy, uw, uh)
        return { x0 = x + ux * s, y0 = y + uy * s, x1 = x + (ux + uw) * s, y1 = y + (uy + uh) * s }
    end

    return {
        w = w, h = h, s = s,
        panel = box(0, 0, PANEL_W, PANEL_H),
        mute = box(14, 14, 24, 24),
        style = box(132, 14, 24, 24),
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

local function uosc_layout(w, h, s)
    s = math.min(s, w / UOSC_MIN_W, h / UOSC_MIN_H)
    local function box(x0, y0, x1, y1) return { x0 = x0, y0 = y0, x1 = x1, y1 = y1 } end
    local timeline = box(0, h - TIMELINE_H * s, w, h)
    local y1 = timeline.y0 - MARGIN * s
    local y0 = y1 - BUTTON * s
    local function button(x) return box(x, y0, x + BUTTON * s, y1) end
    local step, gap = (BUTTON + SPACING) * s, MARGIN * s
    local left, right = MARGIN * s, w - (MARGIN + BUTTON) * s

    -- Volume: a vertical slider with the mute button under it, at the right
    -- edge, between the top bar and the controls.
    local vx0, vx1 = w - (MARGIN + 40) * s, w - MARGIN * s
    local room = y0 - (TOP_H + 2 * MARGIN) * s
    local tall = math.min(200 * s, room - 40 * s)
    local vy = clamp(h / 2 - (tall + 40 * s) / 2, (TOP_H + MARGIN) * s, y0 - MARGIN * s - tall - 40 * s)

    return {
        w = w, h = h, s = s,
        timeline = timeline, seek = timeline,
        play = button(left),
        subs = button(left + step + gap),
        subs2 = button(left + 2 * step + gap),
        audio = button(left + 3 * step + gap),
        full = button(right),
        style = button(right - step),
        next = button(right - 2 * step - gap),
        list = button(right - 3 * step - gap),
        prev = button(right - 4 * step - gap),
        volume = box(vx0, vy, vx1, vy + tall),
        mute = box(vx0, vy + tall, vx1, vy + tall + 40 * s),
        volume_vertical = true,
        controls_left = box(left, y0, left + 3 * step + gap + BUTTON * s, y1),
        controls_right = box(right - 4 * step - gap, y0, right + BUTTON * s, y1),
        -- What the pointer's distance is measured to.
        groups = {
            bottom = box(0, y0, w, h),
            volume = box(vx0, vy, vx1, vy + tall + 40 * s),
            top = box(0, 0, w, TOP_H * s),
        },
    }
end

local function layout()
    local w, h = mp.get_osd_size()
    if not w or w <= 0 or h <= 0 then return nil end
    local hidpi = mp.get_property_number("display-hidpi-scale", 1)
    -- Constant in points, like IINA: the same size windowed and in fullscreen.
    local s = hidpi * opts.scale
    if opts.style == "uosc" then return uosc_layout(w, h, s) end
    return iina_layout(w, h, s)
end

local function inside(box, x, y)
    return x >= box.x0 and x <= box.x1 and y >= box.y0 and y <= box.y1
end

local BUTTONS = { "mute", "back", "play", "forward", "audio", "subs", "subs2", "list", "full", "time_right",
    "prev", "next", "style" }
local SLIDERS = { "seek", "volume" }

-- A style lays out only its own controls.
local function hit(l, x, y)
    for _, name in ipairs(SLIDERS) do
        if l[name] and inside(l[name], x, y) then return name end
    end
    for _, name in ipairs(BUTTONS) do
        if l[name] and inside(l[name], x, y) then return name end
    end
    if l.panel and inside(l.panel, x, y) then return "panel" end
    return nil
end

local function fraction(box, x)
    return clamp((x - box.x0) / (box.x1 - box.x0), 0, 1)
end

local function volume_fraction(l, m)
    if l.volume_vertical then return clamp((l.volume.y1 - m.y) / (l.volume.y1 - l.volume.y0), 0, 1) end
    return fraction(l.volume, m.x)
end

-- How much of a uosc element shows, 0 to 1, by the pointer's distance from it.
-- A slider being dragged keeps its element shown.
local function proximity(l, group)
    local press, m = state.press, state.mouse
    if press then
        local owner = press.kind == "seek" and "bottom" or press.kind == "volume" and "volume"
        if owner == group then return 1 end
    end
    if not m.hover then
        -- Keeps what was shown while the panel fades out or the window switches.
        m = state.last_mouse
        if not m then return 0 end
    end
    local b = l.groups[group]
    local dx, dy = math.max(b.x0 - m.x, 0, m.x - b.x1), math.max(b.y0 - m.y, 0, m.y - b.y1)
    local d = math.sqrt(dx * dx + dy * dy) / l.s
    return clamp((PROXIMITY_OUT - d) / (PROXIMITY_OUT - PROXIMITY_IN), 0, 1)
end

-- The boxes that take clicks while the controller is shown.
local function regions(l)
    if l.panel then return { l.panel } end
    local boxes = {}
    if proximity(l, "bottom") > 0 then
        boxes = { l.timeline, l.controls_left, l.controls_right }
    end
    if proximity(l, "volume") > 0 then boxes[#boxes + 1] = l.groups.volume end
    return boxes
end

local SECTIONS = {}
-- One per click region; the uosc style uses all four.
for i = 1, 4 do
    SECTIONS[i] = i == 1 and "iina-osc" or "iina-osc-" .. i
end

---------------------------------------------------------------------------
-- Drawing

local WHITE, GREY, LIGHT, DARK, BLACK = "FFFFFF", "A0A0A0", "C8C8C8", "555555", "1E1A1A"

-- An alpha value with the fade applied.
local function faded(alpha)
    return math.floor(255 - (255 - (alpha or 0)) * opacity + 0.5)
end

-- Width of the dark edge around icons and text drawn straight over the video.
local edge = 0

local function border()
    if edge <= 0 then return "\\bord0" end
    return string.format("\\bord%.1f\\3c&H000000&\\3a&H%02X&", edge, faded(0))
end

local function shape(out, color, alpha, x, y, path)
    out[#out + 1] = string.format(
        "{\\an7\\pos(0,0)%s\\shad0\\1c&H%s&\\1a&H%02X&\\p1}%s{\\p0}",
        border(), color, faded(alpha), path(x, y))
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

local SPEAKER = polygon(1.2, { 2, 8.5, 6, 8.5, 12, 3.5, 12, 20.5, 6, 15.5, 2, 15.5 })
-- A circle open at the top with an arrow head; the seek step is written inside.
local FORWARD = join(stroke(2, arc(12, 13, 9.5, -35, 270)), polygon(1, { 11, -0.5, 17, 3.5, 11, 7.5 }))
-- Mirrored, so its subpaths all run the other way together.
local BACK = FORWARD:gsub("(%-?[%d.]+) (%-?[%d.]+)", function(x, y) return point(24 - x, y) end)

local ICONS = {
    play = polygon(3, { 6, 2, 22, 12, 6, 22 }),
    pause = join(polygon(2, { 5, 3, 10, 3, 10, 21, 5, 21 }), polygon(2, { 14, 3, 19, 3, 19, 21, 14, 21 })),
    back = BACK,
    forward = FORWARD,
    speaker = join(SPEAKER, stroke(2, arc(11, 12, 5.5, -45, 45)), stroke(2, arc(11, 12, 10, -48, 48))),
    muted = join(SPEAKER, stroke(2, { 15.5, 9, 21.5, 15 }), stroke(2, { 21.5, 9, 15.5, 15 })),
    audio = join(stroke(2.4, { 4, 10, 4, 14 }), stroke(2.4, { 9.3, 6, 9.3, 18 }),
        stroke(2.4, { 14.6, 3, 14.6, 21 }), stroke(2.4, { 20, 8, 20, 16 })),
    subs = join(stroke(2, { 5, 4, 19, 4, 22, 7, 22, 17, 19, 20, 5, 20, 2, 17, 2, 7, 5, 4 }),
        stroke(2, { 6.5, 14.5, 10, 14.5 }), stroke(2, { 14, 14.5, 17.5, 14.5 })),
    -- The second subtitle track: an empty frame with "2" written inside.
    subs2 = stroke(2, { 5, 4, 19, 4, 22, 7, 22, 17, 19, 20, 5, 20, 2, 17, 2, 7, 5, 4 }),
    list = join(stroke(2.4, { 4, 6, 4, 6 }), stroke(2.4, { 4, 12, 4, 12 }), stroke(2.4, { 4, 18, 4, 18 }),
        stroke(2.2, { 9, 6, 21, 6 }), stroke(2.2, { 9, 12, 21, 12 }), stroke(2.2, { 9, 18, 21, 18 })),
    full = join(stroke(2.2, { 3, 9, 3, 3, 9, 3 }), stroke(2.2, { 15, 3, 21, 3, 21, 9 }),
        stroke(2.2, { 21, 15, 21, 21, 15, 21 }), stroke(2.2, { 9, 21, 3, 21, 3, 15 })),
    prev = stroke(2.6, { 15, 5, 8, 12, 15, 19 }),
    next = stroke(2.6, { 9, 5, 16, 12, 9, 19 }),
    -- A window with a bar near its bottom: the style switch.
    style = join(stroke(2, { 3, 4, 21, 4, 21, 20, 3, 20, 3, 4 }), stroke(3, { 7, 15.5, 17, 15.5 })),
}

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
    out[#out + 1] = string.format("{\\an5\\pos(%.1f,%.1f)%s\\shad0\\fs%.1f\\1c&H%s&\\1a&H%02X&}%s",
        x, y, border(), size, color, faded(0), escape(str))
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
    local top
    if l.panel then
        local above = l.panel.y0 - 6 * s - height >= 0
        top = above and l.panel.y0 - 6 * s - height or l.panel.y1 + 6 * s
    else
        top = math.max(l.groups.bottom.y0 - 6 * s - height, 3 * s)
    end
    local half = math.max(tw / 2, 30 * s)
    local cx = clamp(m.x, half + 4, l.w - half - 4)

    rect(out, BLACK, opts.bg_alpha, cx - half - 3 * s, top - 3 * s, cx + half + 3 * s, top + height, 4 * s)
    -- uosc has the chapter above the picture and the time under it.
    local picture = top + (title and not l.panel and 14 * s or 0)
    if title then
        text(out, cx, l.panel and top + th + 8 * s or top + 7 * s, 11 * s, l.panel and GREY or WHITE, title)
    end
    text(out, cx, top + height - 8 * s, 12 * s, WHITE, format_time(time))

    if thumb then
        mp.commandv("script-message-to", "thumbfast", "thumb", time,
            math.floor(cx - tw / 2 + 0.5), math.floor(picture + 0.5))
        state.thumb_shown = true
    else
        clear_thumb()
    end
end

local function stop_fade()
    fade_start = nil
    fade_timer:kill()
end

local function draw_highlight(out, l)
    local s = l.s
    -- The button under the pointer, or the one being pressed, is highlighted.
    local m, press = state.mouse, state.press
    local hovered = state.visible and m.hover and hit(l, m.x, m.y)
    if press and not (press.kind == "button" and press.name == hovered) then hovered = nil end
    local b = hovered and l[hovered]
    if b and hovered ~= "panel" and hovered ~= "seek" and hovered ~= "volume" then
        rect(out, WHITE, 215, b.x0 - s, b.y0 - s, b.x1 + s, b.y1 + s, 7 * s)
    end
end

local function padded(b, pad)
    return { x0 = b.x0 + pad, y0 = b.y0 + pad, x1 = b.x1 - pad, y1 = b.y1 - pad }
end

local function draw_iina(out, l)
    local s = l.s
    local p = l.panel
    rect(out, BLACK, opts.bg_alpha, p.x0, p.y0, p.x1, p.y1, 16 * s)
    outline(out, WHITE, 215, p, 16 * s, 0.7 * s)

    draw_highlight(out, l)
    local m, press = state.mouse, state.press

    local muted = mp.get_property_bool("mute", false)
    icon(out, LIGHT, padded(l.mute, 3 * s), muted and ICONS.muted or ICONS.speaker)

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
        icon(out, LIGHT, padded(b, 4 * s), ICONS[name])
        text(out, (b.x0 + b.x1) / 2, (b.y0 + b.y1) / 2 + 1.5 * s, 11 * s, LIGHT,
            string.format("%g", opts.seek_step))
    end
    icon(out, WHITE, padded(l.play, 6 * s), mp.get_property_bool("pause", false) and ICONS.play or ICONS.pause)
    for _, name in ipairs({ "style", "audio", "subs", "subs2", "list", "full" }) do
        icon(out, LIGHT, padded(l[name], 3 * s), ICONS[name])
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
end

-- The thin line that stays at the bottom of a window while the timeline is hidden.
local function progress_wanted()
    return opts.style == "uosc" and not mp.get_property_bool("fullscreen", false)
        and not mp.get_property_bool("idle-active", false)
        and mp.get_property_number("duration", 0) > 0
end

local function draw_uosc(out, l, fade)
    local s = l.s
    local time = mp.get_property_number("time-pos", 0)
    local duration = mp.get_property_number("duration", 0)
    local done = duration > 0 and clamp(time / duration, 0, 1) or 0
    local tl = l.timeline
    local bottom = fade > 0 and proximity(l, "bottom") * fade or 0

    if bottom <= 0 and progress_wanted() then
        opacity = 1
        rect(out, "000000", 60, 0, l.h - 2 * s, l.w, l.h)
        rect(out, WHITE, 0, 0, l.h - 2 * s, l.w * done, l.h)
    end

    if bottom > 0 then
        opacity = bottom
        rect(out, "000000", 40, tl.x0, tl.y0, tl.x1, tl.y1)
        local x = tl.x0 + (tl.x1 - tl.x0) * done
        rect(out, WHITE, 0, clamp(x - s, tl.x0, tl.x1 - 2 * s), tl.y0, clamp(x + s, tl.x0 + 2 * s, tl.x1), tl.y1)
        local m = state.mouse
        if m.hover and inside(tl, m.x, m.y) then
            rect(out, WHITE, 150, m.x - 0.5 * s, tl.y0, m.x + 0.5 * s, tl.y1)
        end
        for _, c in ipairs(mp.get_property_native("chapter-list") or {}) do
            if c.time > 0 and c.time < duration then
                local cx = tl.x0 + (tl.x1 - tl.x0) * c.time / duration
                shape(out, WHITE, 50, 0, 0, function()
                    return string.format("m %.1f %.1f l %.1f %.1f %.1f %.1f %.1f %.1f",
                        cx, tl.y0 - 4 * s, cx + 4 * s, tl.y0, cx, tl.y0 + 4 * s, cx - 4 * s, tl.y0)
                end)
            end
        end
        local cy = (tl.y0 + tl.y1) / 2
        edge = 1.2 * s
        text(out, tl.x0 + 36 * s, cy, 17 * s, WHITE, format_time(time))
        text(out, tl.x1 - 36 * s, cy, 17 * s, WHITE,
            duration > 0 and ("-" .. format_time(duration - time)) or format_time(0))
        icon(out, WHITE, padded(l.play, 5 * s), mp.get_property_bool("pause", false) and ICONS.play or ICONS.pause)
        for _, name in ipairs({ "subs", "subs2", "audio", "prev", "list", "next", "style", "full" }) do
            icon(out, WHITE, padded(l[name], 4 * s), ICONS[name])
        end
        text(out, (l.subs2.x0 + l.subs2.x1) / 2, (l.subs2.y0 + l.subs2.y1) / 2, 14 * s, WHITE, "2")
        edge = 0
    end

    local volume_alpha = fade > 0 and proximity(l, "volume") * fade or 0
    if volume_alpha > 0 then
        opacity = volume_alpha
        local v = l.volume
        local max = mp.get_property_number("volume-max", 100)
        local volume = mp.get_property_number("volume", 0)
        local level = v.y1 - (v.y1 - v.y0) * clamp(volume / max, 0, 1)
        rect(out, "000000", 40, v.x0, v.y0, v.x1, v.y1, 4 * s)
        if v.y1 > level then rect(out, WHITE, 0, v.x0 + s, level, v.x1 - s, v.y1 - s, 3 * s) end
        edge = 1.2 * s
        text(out, (v.x0 + v.x1) / 2, v.y1 - 12 * s, 14 * s, WHITE, string.format("%.0f", volume))
        icon(out, WHITE, padded(l.mute, 8 * s), mp.get_property_bool("mute", false) and ICONS.muted or ICONS.speaker)
        edge = 0
    end

    local top = fade > 0 and proximity(l, "top") * fade or 0
    local title = mp.get_property("media-title")
    -- A window with a border shows the title already.
    if top > 0 and title and (mp.get_property_bool("fullscreen", false) or not mp.get_property_bool("border", true)) then
        opacity = top
        local x = MARGIN * s
        local y = TOP_H * s / 2
        local count = mp.get_property_number("playlist-count", 1)
        edge = 1.2 * s
        if count > 1 then
            local position = string.format("%d/%d", mp.get_property_number("playlist-pos-1", 1), count)
            local width = (#position * 9 + 12) * s
            text(out, x + width / 2, y, 16 * s, WHITE, position)
            x = x + width
        end
        -- Left-aligned: the width of a title is not known here.
        out[#out + 1] = string.format("{\\an4\\q2\\pos(%.1f,%.1f)%s\\shad0\\fs%.1f\\1c&H%s&\\1a&H%02X&}%s",
            x + 4 * s, y, border(), 18 * s, WHITE, faded(0), escape(title))
        edge = 0
    end

    opacity = fade
    draw_highlight(out, l)
end

local function render()
    opacity = 1
    if state.visible then
        stop_fade()
    elseif fade_start then
        opacity = 1 - (mp.get_time() - fade_start) / opts.fade_duration
        if opacity <= 0 then stop_fade() end
    end
    local shown = state.visible or fade_start ~= nil
    local l = (shown or progress_wanted()) and layout()
    local boxes = l and state.visible and regions(l) or {}
    for i, section in ipairs(SECTIONS) do
        local b = boxes[i]
        if b then
            mp.set_mouse_area(b.x0, b.y0, b.x1, b.y1, section)
        else
            mp.set_mouse_area(0, 0, 0, 0, section)
        end
    end
    if not l then
        clear_thumb()
        overlay:remove()
        return
    end

    local out = {}
    if opts.style == "uosc" then
        draw_uosc(out, l, shown and opacity or 0)
    else
        draw_iina(out, l)
    end

    if state.visible then draw_preview(out, l) else clear_thumb() end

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
        opts.style = opts.style == "iina" and "uosc" or "iina"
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
        mp.set_property_number("volume", mp.get_property_number("volume-max", 100) * volume_fraction(l, m))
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
    -- A drag released outside the window: no later event hides uosc.
    if opts.style == "uosc" and not state.mouse.hover then state.visible = false end
    render()
end

local function on_left(event)
    refresh_mouse()
    if event.event == "down" then
        local l = layout()
        if not (l and state.visible) then return end
        -- mpv routed the click here, so it is on the panel even if the pointer
        -- has moved off it since.
        local name = hit(l, state.mouse.x, state.mouse.y) or (l.panel and "panel")
        if not name then return end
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
    for _, section in ipairs(SECTIONS) do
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
    -- uosc hides by the pointer's distance and on leaving the window, not by time.
    if opts.style == "uosc" then return end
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
    if opts.style == "uosc" then render() end
end)

mp.observe_property("mouse-pos", "native", function(_, mouse)
    if not mouse then return end
    local moved = mouse.x ~= state.mouse.x or mouse.y ~= state.mouse.y
    state.mouse = { x = mouse.x, y = mouse.y, hover = mouse.hover }
    if mouse.hover then state.last_mouse = state.mouse end
    if state.press then
        local l = layout()
        if l then apply_press(l) end
    elseif not mouse.hover then
        -- Only the IINA panel stays through a switch: nothing would hide uosc
        -- after a real departure that was ignored here.
        if opts.style == "uosc" or mp.get_time() >= switching_until then fade_out() end
    elseif moved and not mp.get_property_bool("idle-active", false) then
        state.visible = true
        restart_hide_timer()
    end
    render()
end)

local function redraw()
    if state.visible or opts.style == "uosc" then render() end
end

-- A resize can move the panel away from a resting pointer.
mp.observe_property("osd-dimensions", "native", function()
    if state.visible then
        restart_hide_timer()
        render()
    else
        redraw()
    end
end)

for _, name in ipairs({ "time-pos", "duration", "pause", "mute", "volume", "chapter-list",
    "display-hidpi-scale", "media-title", "playlist-count", "playlist-pos-1", "border" }) do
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
