local Position = require("weread_sync/position")

local fake_ui = {
    document = {
        file = "/books/sample.epub",
        getPageCount = function() return 200 end,
    },
    getCurrentPage = function() return 50 end,
}

local position = assert(Position.fromUI(fake_ui))
assert(position.percent == 25)
assert(position.fraction == 0.25)
assert(position.current_page == 50)
assert(position.total_pages == 200)

assert(Position.fromUI({ document = nil }) == nil)
assert(Position.gotoFraction({}, 0.5) == nil)

print("position_spec: OK")
