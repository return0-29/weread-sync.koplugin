local Position = require("weread_sync/position")

package.preload["ui/event"] = function()
    return { new = function(_, name, value) return { name = name, value = value } end }
end

local fake_ui = {
    document = {
        file = "/books/sample.epub",
        getPageCount = function() return 200 end,
    },
    getCurrentPage = function() return 50 end,
    handleEvent = function(self, event) self.last_event = event end,
}

local position = assert(Position.fromUI(fake_ui))
assert(position.percent == 25)
assert(position.fraction == 0.25)
assert(position.current_page == 50)
assert(position.total_pages == 200)

assert(Position.fromUI({ document = nil }) == nil)
assert(Position.gotoFraction({}, 0.5) == nil)
assert(Position.gotoPage(fake_ui, 145) == true)
assert(fake_ui.last_event.name == "GotoPage" and fake_ui.last_event.value == 145)
assert(Position.gotoPage(fake_ui, 201) == nil)
assert(Position.gotoFraction(fake_ui, 0.5) == true)
assert(fake_ui.last_event.name == "GotoPercent" and fake_ui.last_event.value == 50)

-- Rolling documents report a finer fraction from layout pos/doc_height.
local rolling_ui = {
    document = {
        file = "/books/sample.epub",
        info = { doc_height = 100000 },
        getPageCount = function() return 496 end,
        getXPointer = function() return "/body/DocFragment[8]/body/p[10].3" end,
        getPosFromXPointer = function() return 15432, 0 end,
    },
    getCurrentPage = function() return 79 end,
    handleEvent = function(self, event) self.last_event = event end,
}
local rolling_position = assert(Position.fromUI(rolling_ui))
assert(math.abs(rolling_position.percent - 15.432) < 0.000001)
assert(rolling_position.pos == 15432 and rolling_position.doc_height == 100000)
assert(Position.gotoXPointer(rolling_ui, "/body/DocFragment[8]/body/p[10].3") == true)
assert(rolling_ui.last_event.name == "GotoLink")
assert(rolling_ui.last_event.value.xpointer == "/body/DocFragment[8]/body/p[10].3")

print("position_spec: OK")
