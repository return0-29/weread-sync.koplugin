-- Adaptive poster-wall bookshelf (ddys-inspired minimalist E-ink layout)
-- built on KOReader's Menu paging and focus management.
-- Automatically computes optimal (columns, rows), full-column cover dimensions,
-- uniform gutters, and proportional font sizes for any Kindle size / orientation.
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local Menu = require("ui/widget/menu")
local OverlapGroup = require("ui/widget/overlapgroup")
local Screen = Device.screen
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")

local ShelfMenu = Menu:extend{
    covers_fullscreen = true,
    is_borderless = true,
    is_enable_shortcut = false,
    view_mode = "grid", -- "grid" | "list"
}

local function clamp(v, lo, hi)
    return math.max(lo, math.min(hi, v))
end

local function is_valid_image_file(path)
    if type(path) ~= "string" or path == "" then return false end
    local ok, valid = pcall(function()
        local f = io.open(path, "rb")
        if not f then return false end
        local head = f:read(16) or ""
        local size = f:seek("end") or 0
        f:close()
        if size < 32 or #head < 12 then return false end
        if head:sub(1, 3) == "\255\216\255" then return true end
        if head:sub(1, 8) == "\137PNG\r\n\26\n" then return true end
        if head:sub(1, 4) == "GIF8" then return true end
        if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then return true end
        return false
    end)
    return ok and valid == true
end

local function createCover(path, width, height, loaded, title, title_font_size)
    local border = Size.border.thin or 1
    local inner_w = math.max(1, width - 2 * border)
    local inner_h = math.max(1, height - 2 * border)
    local inner
    if is_valid_image_file(path) then
        local ok, widget = pcall(function()
            return ImageWidget:new{
                file = path,
                width = inner_w,
                height = inner_h,
                scale_factor = 0,
                original_in_nightmode = false,
            }
        end)
        if ok and widget then
            inner = widget
        end
    end
    if not inner then
        local placeholder_text = tostring(title or "")
        if placeholder_text == "" then
            placeholder_text = loaded and _("暂无封面") or _("加载中…")
        end
        local pad = Screen:scaleBySize(10)
        inner = FrameContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            padding = pad,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            CenterContainer:new{
                dimen = Geom:new{ w = math.max(1, inner_w - 2 * pad), h = math.max(1, inner_h - 2 * pad) },
                TextBoxWidget:new{
                    text = placeholder_text,
                    width = math.max(1, inner_w - 2 * pad),
                    height = math.max(1, inner_h - 2 * pad),
                    face = Font:getFace("infofont", title_font_size or 13),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    alignment = "center",
                    height_adjust = true,
                    height_overflow_show_ellipsis = true,
                },
            },
        }
    end
    return FrameContainer:new{
        dimen = Geom:new{ w = width, h = height },
        padding = 0,
        margin = 0,
        bordersize = border,
        color = Blitbuffer.COLOR_LIGHT_GRAY,
        background = Blitbuffer.COLOR_WHITE,
        inner,
    }
end

local function createBadge(text, align, bg_color, fg_color)
    return FrameContainer:new{
        overlap_align = align or "right",
        padding = Screen:scaleBySize(3),
        padding_h = Screen:scaleBySize(6),
        margin = 0,
        bordersize = 0,
        background = bg_color or Blitbuffer.COLOR_BLACK,
        TextWidget:new{
            text = text,
            face = Font:getFace("xx_smallinfofont", 10),
            fgcolor = fg_color or Blitbuffer.COLOR_WHITE,
        },
    }
end

local function buildSubtitle(item)
    local author = tostring(item.author or "")
    if author ~= "" then return author end
    if item.linked then return _("已关联") end
    return _("未关联")
end

local function createCard(menu, item, metrics)
    local width = metrics.cell_w
    local height = metrics.card_h
    local cover_w = metrics.cover_w
    local cover_h = metrics.cover_h
    local title_h = metrics.title_h
    local sub_h = metrics.sub_h
    local gap = metrics.gap
    local title_font = metrics.title_font
    local sub_font = metrics.sub_font

    local title_text = tostring(item.title or item.book_id or "")
    local subtitle_text = buildSubtitle(item)

    local cover_widget = createCover(
        item.cover_path,
        cover_w,
        cover_h,
        item.cover_loaded or not item.cover_url,
        title_text,
        title_font
    )
    if item.linked or item.is_top then
        local layers = {
            dimen = Geom:new{ w = cover_w, h = cover_h },
            cover_widget,
        }
        if item.is_top then
            layers[#layers + 1] = createBadge(_("置顶"), "left", Blitbuffer.COLOR_DARK_GRAY, Blitbuffer.COLOR_WHITE)
        end
        if item.linked then
            layers[#layers + 1] = createBadge(_("已关联"), "right", Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE)
        end
        cover_widget = OverlapGroup:new(layers)
    end

    local content = VerticalGroup:new{
        align = "left",
        cover_widget,
        VerticalSpan:new{ width = gap },
        TextBoxWidget:new{
            text = title_text,
            width = cover_w,
            height = title_h,
            face = Font:getFace("infofont", title_font),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            alignment = "left",
            height_adjust = true,
            height_overflow_show_ellipsis = true,
        },
        TextWidget:new{
            text = subtitle_text,
            max_width = cover_w,
            face = Font:getFace("xx_smallinfofont", sub_font),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            alignment = "left",
        },
    }

    local card = Button:new{
        icon = "notice-info",
        icon_width = 1,
        icon_height = 1,
        width = width,
        height = height,
        bordersize = 0,
        padding = 0,
        padding_h = 0,
        padding_v = 0,
        margin = 0,
        show_parent = menu.show_parent,
        callback = function()
            if type(menu.onMenuSelect) == "function" then
                menu:onMenuSelect(item)
            end
        end,
    }

    local visual = FrameContainer:new{
        dimen = Geom:new{ w = width, h = height },
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        show_parent = menu.show_parent,
        content,
    }
    if card.label_widget and type(card.label_widget.free) == "function" then
        pcall(card.label_widget.free, card.label_widget, true)
    end
    card.label_widget = visual
    if type(card.label_container) == "table" then
        card.label_container[1] = visual
        visual.parent = card.label_container
    end
    return card
end

-- Dynamically choose the best (columns, rows) poster-wall geometry
-- for any Kindle screen size, DPI, and orientation.
local function computeAdaptiveGrid(inner_w, avail_h)
    local scale = math.max(0.5, (Screen:scaleBySize(100) or 100) / 100)
    local candidates = (inner_w > avail_h) and { 4, 5, 6 } or { 3, 4 }
    local cover_ratio = 1.38
    local best

    for _, cols in ipairs(candidates) do
        local outer_pad = math.max(8, math.floor(inner_w * 0.025))
        local col_gap = math.max(8, math.floor(inner_w * 0.025))
        local row_gap = math.max(8, math.floor(col_gap * 1.15))
        local top_pad = math.max(6, math.floor(row_gap * 0.6))
        local bottom_pad = math.max(8, math.floor(row_gap * 0.7))
        local cell_w = math.floor((inner_w - 2 * outer_pad - (cols - 1) * col_gap) / cols)

        if cell_w >= Screen:scaleBySize(56) then
            local logical_w = cell_w / scale
            local cover_w = cell_w
            local cover_h = math.floor(cover_w * cover_ratio)
            local title_font = clamp(math.floor(logical_w / 13.5 + 0.5), 12, 16)
            local sub_font = clamp(math.floor(logical_w / 16.5 + 0.5), 10, 13)
            local gap = math.max(3, math.floor(Screen:scaleBySize(4)))
            local title_h = math.max(Screen:scaleBySize(26), math.floor(Screen:scaleBySize(title_font * 2.55)))
            local sub_h = math.max(Screen:scaleBySize(14), math.floor(Screen:scaleBySize(sub_font * 1.35)))
            local card_h = cover_h + gap + title_h + sub_h
            local rows = math.floor((avail_h - top_pad - bottom_pad + row_gap) / (card_h + row_gap))

            if rows >= 1 then
                local poster_util = (cols * rows * cover_w * cover_h) / (inner_w * avail_h)
                local score = poster_util
                if rows >= 2 then score = score + 0.15 end
                if logical_w < 120 then score = score - 0.15 end
                if not best or score > best.score then
                    best = {
                        columns = cols,
                        rows = rows,
                        outer_pad = outer_pad,
                        col_gap = col_gap,
                        row_gap = row_gap,
                        top_pad = top_pad,
                        bottom_pad = bottom_pad,
                        cell_w = cell_w,
                        cover_w = cover_w,
                        cover_h = cover_h,
                        title_font = title_font,
                        sub_font = sub_font,
                        gap = gap,
                        title_h = title_h,
                        sub_h = sub_h,
                        card_h = card_h,
                        score = score,
                    }
                end
            end
        end
    end

    -- Fallback for extremely small/unusual viewports.
    if not best then
        local cols, rows = 3, 2
        local outer_pad = Screen:scaleBySize(8)
        local col_gap = Screen:scaleBySize(8)
        local row_gap = Screen:scaleBySize(8)
        local top_pad = Screen:scaleBySize(6)
        local bottom_pad = Screen:scaleBySize(8)
        local cell_w = math.max(Screen:scaleBySize(56),
            math.floor((inner_w - 2 * outer_pad - (cols - 1) * col_gap) / cols))
        local title_font, sub_font = 12, 10
        local gap = Screen:scaleBySize(3)
        local title_h = Screen:scaleBySize(30)
        local sub_h = Screen:scaleBySize(14)
        local max_cover_h = math.max(Screen:scaleBySize(56),
            math.floor((avail_h - top_pad - bottom_pad - row_gap) / rows) - gap - title_h - sub_h)
        local cover_h = math.min(max_cover_h, math.floor(cell_w * cover_ratio))
        local cover_w = math.max(Screen:scaleBySize(48), math.min(cell_w, math.floor(cover_h / cover_ratio)))
        best = {
            columns = cols,
            rows = rows,
            outer_pad = outer_pad,
            col_gap = col_gap,
            row_gap = row_gap,
            top_pad = top_pad,
            bottom_pad = bottom_pad,
            cell_w = cell_w,
            cover_w = cover_w,
            cover_h = cover_h,
            title_font = title_font,
            sub_font = sub_font,
            gap = gap,
            title_h = title_h,
            sub_h = sub_h,
            card_h = cover_h + gap + title_h + sub_h,
        }
    end
    return best
end

function ShelfMenu:init()
    self.grid_columns = 3
    self.grid_rows = 2
    self.grid_page_size = self.grid_columns * self.grid_rows
    self.items_per_page = self.grid_page_size
    self.items_per_page_default = self.grid_page_size
    self.items_font_size = 16
    self.view_mode = "grid"
    Menu.init(self)
end

--- Renders a cover grid of books. on_select(menu, book) handles taps.
function ShelfMenu:showGrid(books, on_select)
    self.view_mode = "grid"
    self.item_table = books or {}
    self.onMenuSelect = on_select or self.onMenuSelect
    self.page = 1
    self:updateItems()
end

--- Renders a native Menu list. items are fully formed Menu entries.
function ShelfMenu:showList(items)
    self.view_mode = "list"
    self.item_table = items or {}
    self.page = 1
    self:updateItems()
end

function ShelfMenu:updateItems(select_number, no_recalculate_dimen)
    if self.view_mode == "list" then
        Menu.updateItems(self, select_number, no_recalculate_dimen)
        return
    end

    local old_dimen = self.dimen and self.dimen.copy and self.dimen:copy() or nil
    self.layout = {}
    if self.item_group and self.item_group.clear then self.item_group:clear() end
    if self.page_info and self.page_info.resetLayout then self.page_info:resetLayout() end
    if self.return_button and self.return_button.resetLayout then self.return_button:resetLayout() end
    if self.content_group and self.content_group.resetLayout then self.content_group:resetLayout() end
    if self._recalculateDimen then pcall(self._recalculateDimen, self, no_recalculate_dimen) end

    local inner_w = (self.inner_dimen and self.inner_dimen.w) or self.width or Screen:getWidth()
    local avail_h = self.available_height or self.height or Screen:getHeight()
    inner_w = math.max(Screen:scaleBySize(160), inner_w)
    avail_h = math.max(Screen:scaleBySize(180), avail_h)

    local m = computeAdaptiveGrid(inner_w, avail_h)
    local columns, rows = m.columns, m.rows
    local page_size = columns * rows
    self.grid_columns = columns
    self.grid_rows = rows
    self.grid_page_size = page_size
    self.items_per_page = page_size
    self.items_per_page_default = page_size
    self.perpage = page_size

    local total_items = #(self.item_table or {})
    local total_pages = math.max(1, math.ceil(total_items / page_size))
    if not self.page or self.page < 1 then
        self.page = 1
    elseif self.page > total_pages then
        self.page = total_pages
    end

    local page_start = (self.page - 1) * page_size + 1
    if self.item_group then
        table.insert(self.item_group, VerticalSpan:new{ width = m.top_pad })
        for row_index = 1, rows do
            local row = HorizontalGroup:new{}
            local layout_row = {}
            table.insert(row, HorizontalSpan:new{ width = m.outer_pad })
            for column_index = 1, columns do
                local item_index = page_start + (row_index - 1) * columns + column_index - 1
                local item = self.item_table[item_index]
                if item then
                    item.idx = item_index
                    local card = createCard(self, item, m)
                    table.insert(row, card)
                    table.insert(layout_row, card)
                else
                    table.insert(row, HorizontalSpan:new{ width = m.cell_w })
                end
                if column_index < columns then
                    table.insert(row, HorizontalSpan:new{ width = m.col_gap })
                end
            end
            table.insert(row, HorizontalSpan:new{ width = m.outer_pad })
            table.insert(self.item_group, row)
            if row_index < rows then
                table.insert(self.item_group, VerticalSpan:new{ width = m.row_gap })
            end
            if #layout_row > 0 then table.insert(self.layout, layout_row) end
        end
        if m.bottom_pad and m.bottom_pad > 0 then
            table.insert(self.item_group, VerticalSpan:new{ width = m.bottom_pad })
        end
    end

    if self.updatePageInfo then pcall(self.updatePageInfo, self, select_number) end
    if self.mergeTitleBarIntoLayout then pcall(self.mergeTitleBarIntoLayout, self) end

    local dirty_target = self.show_parent or self
    local refresh_dimen = (self.show_parent and self.show_parent ~= self and self.show_parent.dimen)
        or (old_dimen and self.dimen and old_dimen:combine(self.dimen))
        or self.dimen
    if refresh_dimen then
        UIManager:setDirty(dirty_target, function()
            return "ui", refresh_dimen
        end)
    end

    if type(self.on_page_change) == "function" then
        pcall(self.on_page_change, self.page, self.page_num or total_pages)
    end
end

return ShelfMenu
