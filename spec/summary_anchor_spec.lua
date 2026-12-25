local Anchor = require("weread_sync/summary_anchor")

-- Candidates: full summary, then 20-char and 12-char UTF-8 prefixes.
local summary = "每张桌子早坐满了人，三三两两，全是青少年的头颅。他们身上穿着"
local candidates = Anchor.candidates(summary)
assert(candidates[1] == summary)
assert(candidates[2] == "每张桌子早坐满了人，三三两两，全是青少年")
assert(candidates[3] == "每张桌子早坐满了人，三三")
assert(#Anchor.candidates("") == 0)
assert(#Anchor.candidates(nil) == 0)
assert(#Anchor.candidates("短句") == 1)

-- Choose: hit closest to the reference fraction wins; ties go earlier.
local hits = {
    { xpointer = "a", page = 10, fraction = 0.02 },
    { xpointer = "b", page = 80, fraction = 0.16 },
    { xpointer = "c", page = 300, fraction = 0.60 },
}
assert(Anchor.choose(hits, 0.224).xpointer == "b")
assert(Anchor.choose(hits, nil).xpointer == "a")
assert(Anchor.choose({}, 0.5) == nil)
local tie = {
    { xpointer = "late", page = 90, fraction = 0.20 },
    { xpointer = "early", page = 80, fraction = 0.20 },
}
assert(Anchor.choose(tie, 0.20).xpointer == "early")

-- Find: searches full summary first, falls back to prefixes, and reports
-- a finer fraction from layout pos/doc_height when available.
local function make_ui(search_results)
    local ui = { searches = {} }
    ui.document = {
        info = { doc_height = 100000 },
        getPageCount = function() return 496 end,
        findAllText = function(_, text)
            ui.searches[#ui.searches + 1] = text
            return search_results[text]
        end,
        getPageFromXPointer = function(_, xp) return xp.page end,
        getPosFromXPointer = function(_, xp) return xp.pos, 0 end,
    }
    return ui
end

local full_ui = make_ui({
    [summary] = {
        { start = { page = 20, pos = 4000 } },
        { start = { page = 79, pos = 15400 } },
    },
})
local anchor = assert(Anchor.find(full_ui, summary, 0.2242))
assert(anchor.page == 79)
assert(math.abs(anchor.fraction - 0.154) < 0.000001)
assert(math.abs(anchor.percent - 15.4) < 0.000001)
assert(anchor.pos == 15400 and anchor.doc_height == 100000)
assert(anchor.hit_count == 2)
assert(#full_ui.searches == 1)

local prefix_ui = make_ui({
    [candidates[3]] = { { start = { page = 79, pos = 15400 } } },
})
local prefix_anchor = assert(Anchor.find(prefix_ui, summary, 0.2242))
assert(prefix_anchor.page == 79)
assert(#prefix_ui.searches == 3)

local missing_ui = make_ui({})
local missing, missing_err = Anchor.find(missing_ui, summary, 0.2242)
assert(missing == nil and missing_err == "summary_not_found")

-- Without layout pos, fraction falls back to page/total.
local page_ui = make_ui({
    [summary] = { { start = { page = 124, pos = nil } } },
})
page_ui.document.info = nil
local page_anchor = assert(Anchor.find(page_ui, summary, nil))
assert(math.abs(page_anchor.fraction - 0.25) < 0.000001)

print("summary_anchor_spec: OK")
