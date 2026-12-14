-- KOReader 本地阅读位置适配。
-- 第一版统一使用全书百分比；章节位置只作为后续扩展。
local Position = {}

local function clamp(value)
    return math.max(0, math.min(1, value))
end

function Position.fromUI(ui)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    local document = ui.document
    if type(ui.getCurrentPage) ~= "function"
        or type(document.getPageCount) ~= "function" then
        return nil, "page_position_unavailable"
    end

    local ok_page, current_page = pcall(ui.getCurrentPage, ui)
    local ok_total, total_pages = pcall(document.getPageCount, document)
    current_page = ok_page and tonumber(current_page) or nil
    total_pages = ok_total and tonumber(total_pages) or nil

    if not current_page or not total_pages or total_pages <= 0 then
        return nil, "invalid_page_position"
    end

    local fraction = clamp(current_page / total_pages)
    return {
        fraction = fraction,
        percent = fraction * 100,
        current_page = current_page,
        total_pages = total_pages,
        file_path = document.file,
    }
end

function Position.gotoFraction(ui, fraction)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    fraction = tonumber(fraction)
    if not fraction or fraction < 0 or fraction > 1 then
        return nil, "fraction_out_of_range"
    end
    local Event = require("ui/event")
    ui:handleEvent(Event:new("GotoPercent", fraction * 100))
    return true
end

return Position
