-- Shared widget helpers for the SimpleUI home screen modules.
-- Kept in one place so both modules build tappable cells the same way.

local CenterContainer = require("ui/widget/container/centercontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local InputContainer  = require("ui/widget/container/inputcontainer")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Device          = require("device")
local Screen          = Device.screen
local logger          = require("logger")

local Bridge = require("weread_sync/simpleui_bridge")

local Widgets = {}

--- Wraps `content` in a container that reacts to taps.
-- `name` must be a unique gesture suffix; the handler becomes on<name>.
function Widgets.tappable(content, w, h, name, on_tap)
    local container = InputContainer:new{
        dimen = Geom:new{ w = w, h = h },
        [1] = content,
    }
    container.ges_events = {
        [name] = {
            GestureRange:new{
                ges = "tap",
                range = function() return container.dimen end,
            },
        },
    }
    container["on" .. name] = function()
        local ok, err = pcall(on_tap)
        if not ok then
            logger.warn("weread_sync: simpleui tap handler failed", tostring(err))
        end
        return true
    end
    return container
end

--- Centered one- or two-line notice, optionally tappable.
function Widgets.notice(w, h, lines, on_tap, ctx)
    local ink = Bridge.ink(ctx)
    local style = Bridge.textStyle()
    local group = VerticalGroup:new{ align = "center" }
    local first = true
    for _, line in ipairs(lines or {}) do
        if type(line) == "table" and line.text and line.text ~= "" then
            if not first then
                group[#group + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
            end
            group[#group + 1] = Bridge.makeText{
                text = line.text,
                face = Bridge.face(line.size or (line.dim and style.FS_DETAIL or style.FS_BODY)),
                fgcolor = line.dim and ink.sub or ink.blk,
                max_width = math.max(1, w - Screen:scaleBySize(16)),
                alignment = "center",
            }
            first = false
        end
    end
    local centered = CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        group,
    }
    if on_tap then
        return Widgets.tappable(centered, w, h, "TapWereadNotice", on_tap)
    end
    return centered
end

--- Stamps a signature on a built widget so onResume can tell whether the
--- data behind it changed without diffing the widget tree.
function Widgets.stamp(widget, signature)
    if type(widget) == "table" then widget._weread_sig = signature end
    return widget
end

return Widgets
