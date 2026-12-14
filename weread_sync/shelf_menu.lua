-- Cover-grid bookshelf built on KOReader's Menu paging and focus management.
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

local function createCard(menu, item, width, height, cover_width, cover_height)
    local padding = Screen:scaleBySize(6)
    local text_width = math.max(1, width - 2 * padding)
    local title_height = Screen:scaleBySize(42)
    local author_height = Screen:scaleBySize(24)
    local category_height = Screen:scaleBySize(20)
    local gap = Screen:scaleBySize(5)
    local top_label = item.is_top and (_("置顶") .. " · ") or ""
    local title_text = top_label .. tostring(item.title or item.book_id or "")
    local category_text = tostring(item.category or "")

    local content = VerticalGroup:new{
        CenterContainer:new{
            dimen = Geom:new{ w = text_width, h = cover_height },
            createCover(item.cover_path, cover_width, cover_height,
                item.cover_loaded or not item.cover_url),
        },
        VerticalSpan:new{ width = gap },
        CenterContainer:new{
            dimen = Geom:new{ w = text_width, h = title_height },
            TextBoxWidget:new{
                text = title_text,
                width = text_width,
                height = title_height,
                face = Font:getFace("infofont", 20),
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
                face = Font:getFace("smallinfofont", 16),
                alignment = "center",
            },
        },
        CenterContainer:new{
            dimen = Geom:new{ w = text_width, h = category_height },
            TextWidget:new{
                text = category_text,
                max_width = text_width,
                face = Font:getFace("smallinfofont", 14),
                alignment = "center",
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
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

function ShelfMenu:init()
    local screen_width, screen_height = Screen:getWidth(), Screen:getHeight()
    self.grid_columns = screen_width >= 1300 and 4 or (screen_width >= 650 and 3 or 2)
    self.grid_rows = screen_height >= 700 and 2 or 1
    self.grid_page_size = self.grid_columns * self.grid_rows
    self.items_per_page = self.grid_page_size
    self.items_per_page_default = self.grid_page_size
    self.items_font_size = 20
    Menu.init(self)
end

function ShelfMenu:updateItems(select_number, no_recalculate_dimen)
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
    local text_budget = Screen:scaleBySize(42 + 24 + 20 + 32)
    local cover_height = math.max(Screen:scaleBySize(90), cell_height - text_budget)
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
