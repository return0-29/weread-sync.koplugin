-- Cover-grid bookshelf built on KOReader's Menu paging and focus management.
-- Supports two render modes:
--   * "grid" (cloud shelf): a cover grid, with an "已关联" badge on books that
--     are bound to a local file.
--   * "list" (local shelf / search results): the native Menu list rendering,
--     the caller supplies fully formed Menu items (text/mandatory/dim/callback).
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

local function createCover(path, width, height, loaded)
    if path then
        local ok, widget = pcall(function()
            return ImageWidget:new{
                file = path,
                width = width,
                height = height,
                scale_factor = 0,
                original_in_nightmode = false,
            }
        end)
        if ok then return widget end
    end
    return FrameContainer:new{
        dimen = Geom:new{ w = width, h = height },
        padding = 0,
        bordersize = Size.border.default,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        CenterContainer:new{
            dimen = Geom:new{ w = width, h = height },
            TextWidget:new{
                text = loaded and _("封面暂不可用") or _("封面加载中"),
                face = Font:getFace("smallinfofont", 16),
                max_width = width - 8,
                alignment = "center",
            },
        },
    }
end

local function createBadge(text)
    return FrameContainer:new{
        overlap_align = "right",
        padding = Screen:scaleBySize(3),
        padding_h = Screen:scaleBySize(6),
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_BLACK,
        TextWidget:new{
            text = text,
            face = Font:getFace("xx_smallinfofont", 12),
            fgcolor = Blitbuffer.COLOR_WHITE,
        },
    }
end

local function createCard(menu, item, width, height, cover_width, cover_height)
    local padding = Screen:scaleBySize(4)
    local text_width = math.max(1, width - 2 * padding)
    local title_height = Screen:scaleBySize(34)
    local author_height = Screen:scaleBySize(20)
    local gap = Screen:scaleBySize(3)
    local top_label = item.is_top and (_("置顶") .. " · ") or ""
    local title_text = top_label .. tostring(item.title or item.book_id or "")

    local cover_widget = createCover(item.cover_path, cover_width, cover_height,
        item.cover_loaded or not item.cover_url)
    if item.linked then
        cover_widget = OverlapGroup:new{
            dimen = Geom:new{ w = cover_width, h = cover_height },
            cover_widget,
            createBadge(_("已关联")),
        }
    end

    local content = VerticalGroup:new{
        CenterContainer:new{
            dimen = Geom:new{ w = text_width, h = cover_height },
            cover_widget,
        },
        VerticalSpan:new{ width = gap },
        CenterContainer:new{
            dimen = Geom:new{ w = text_width, h = title_height },
            TextBoxWidget:new{
                text = title_text,
                width = text_width,
                height = title_height,
                face = Font:getFace("infofont", 18),
                bold = true,
                alignment = "center",
                height_adjust = true,
                height_overflow_show_ellipsis = true,
            },
        },
        CenterContainer:new{
            dimen = Geom:new{ w = text_width, h = author_height },
            TextWidget:new{
                text = tostring(item.author or ""),
                max_width = text_width,
                face = Font:getFace("smallinfofont", 14),
                alignment = "center",
            },
        },
    }

    -- Use Button for KOReader's well-tested tap, focus, and D-pad behavior,
    -- replacing only its tiny icon with the visual book card.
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
        callback = function() menu:onMenuSelect(item) end,
    }
    if card.label_widget then card.label_widget:free(true) end
    card.label_widget = FrameContainer:new{
        dimen = Geom:new{ w = width, h = height },
        padding = padding,
        bordersize = Size.border.default,
        background = Blitbuffer.COLOR_WHITE,
        show_parent = menu.show_parent,
        content,
    }
    card.label_container[1] = card.label_widget
    card.label_widget.parent = card.label_container
    return card
end

-- 依据屏幕可用宽高自适应网格行列数，使不同尺寸/比例的 Kindle 都能铺满
-- 且不裁切：以缩放后的目标卡片尺寸反推行列，再收敛到合理区间。
-- 典型 6 英寸（约 600x800）仍得到约 3 列 x 4 行，与既有观感一致。
function ShelfMenu:_computeGridDim()
    local Screen = require("device").screen
    local sw = self.width or Screen:getWidth()
    -- 优先用实际分配给网格的高度（已扣掉 tab 栏与搜索条），更贴合可用空间。
    local sh = self.height or Screen:getHeight()
    local target_w = Screen:scaleBySize(175) -- 期望单格宽度
    local target_h = Screen:scaleBySize(170) -- 期望单格高度（含书名/作者）
    local columns = math.floor(sw / target_w)
    local rows = math.floor(sh / target_h)
    columns = math.max(2, math.min(5, columns))
    rows = math.max(2, math.min(6, rows))
    return columns, rows
end

function ShelfMenu:init()
    self.grid_columns, self.grid_rows = self:_computeGridDim()
    self.grid_page_size = self.grid_columns * self.grid_rows
    self.items_per_page = self.grid_page_size
    self.items_per_page_default = self.grid_page_size
    self.items_font_size = 20
    self.view_mode = "grid"
    Menu.init(self)
end

--- Renders a cover grid of cloud books. on_select(menu, book) handles taps.
function ShelfMenu:showGrid(books, on_select)
    self.view_mode = "grid"
    self.item_table = books or {}
    self.onMenuSelect = on_select or self.onMenuSelect
    self.page = 1
    self:updateItems()
end

--- Renders a native Menu list. items are fully formed Menu entries
-- ({ text, mandatory, dim, bold, callback, ... }).
function ShelfMenu:showList(items)
    self.view_mode = "list"
    self.item_table = items or {}
    self.page = 1
    self:updateItems()
end

function ShelfMenu:updateItems(select_number, no_recalculate_dimen)
    if self.view_mode == "list" then
        -- Native list rendering: item entries already carry text/callback.
        Menu.updateItems(self, select_number, no_recalculate_dimen)
        return
    end

    local old_dimen = self.dimen and self.dimen:copy()
    self.layout = {}
    self.item_group:clear()
    self.page_info:resetLayout()
    self.return_button:resetLayout()
    self.content_group:resetLayout()
    self:_recalculateDimen(no_recalculate_dimen)

    local columns = self.grid_columns
    local rows = self.grid_rows
    local page_start = (self.page - 1) * self.grid_page_size + 1
    local cell_width = math.floor((self.inner_dimen.w - 2 * Size.padding.fullscreen
        - (columns - 1) * Size.span.horizontal_default) / columns)
    local cell_height = math.floor(self.available_height / rows)
    local text_budget = Screen:scaleBySize(34 + 20 + 24)
    local cover_height = math.max(Screen:scaleBySize(52),
        math.min(Screen:scaleBySize(140), cell_height - text_budget))
    local cover_width = math.min(cell_width - 2 * Screen:scaleBySize(12),
        math.floor(cover_height / 1.45))
    cover_width = math.max(Screen:scaleBySize(50), cover_width)
    cover_height = math.floor(cover_width * 1.45)

    for row_index = 1, rows do
        local row = HorizontalGroup:new{}
        local layout_row = {}
        table.insert(row, HorizontalSpan:new{ width = Size.padding.fullscreen })
        for column_index = 1, columns do
            local item_index = page_start + (row_index - 1) * columns + column_index - 1
            local item = self.item_table[item_index]
            if item then
                item.idx = item_index
                local card = createCard(self, item, cell_width, cell_height,
                    cover_width, cover_height)
                table.insert(row, card)
                table.insert(layout_row, card)
            else
                table.insert(row, HorizontalSpan:new{ width = cell_width })
            end
            if column_index < columns then
                table.insert(row, HorizontalSpan:new{ width = Size.span.horizontal_default })
            end
        end
        table.insert(row, HorizontalSpan:new{ width = Size.padding.fullscreen })
        table.insert(self.item_group, row)
        if #layout_row > 0 then table.insert(self.layout, layout_row) end
    end

    self:updatePageInfo(select_number)
    self:mergeTitleBarIntoLayout()
    UIManager:setDirty(self.show_parent, function()
        local refresh_dimen = old_dimen and old_dimen:combine(self.dimen) or self.dimen
        return "ui", refresh_dimen
    end)
end

return ShelfMenu
