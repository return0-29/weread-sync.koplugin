local AutoSync = require("weread_sync/auto_sync")

local function make_ui()
    local ui = { tasks = {}, now = 0 }
    function ui:scheduleIn(delay, task)
        self.tasks[task] = delay
    end
    function ui:unschedule(task)
        self.tasks[task] = nil
    end
    function ui:getElapsedTimeSinceBoot()
        return self.now
    end
    function ui:run(task)
        assert(self.tasks[task] ~= nil, "task is not scheduled")
        self.tasks[task] = nil
        task()
    end
    return ui
end

local ui = make_ui()
local calls = {}
local auto = AutoSync:new(ui, function(reason)
    calls[#calls + 1] = reason
end, { page_threshold = 3, idle_delay = 5, min_interval = 30 })

-- Disabled by default: lifecycle notifications do not schedule network work.
assert(auto:onReaderReady("book.epub", 1) == false)
assert(next(ui.tasks) == nil)
assert(#calls == 0)

auto:setEnabled(true)
assert(auto:onReaderReady("book.epub", 1) == true)
assert(ui.tasks[auto.initial_task] == 0.1)
ui:run(auto.initial_task)
assert(calls[1] == "reader_ready")
assert(auto.last_check_at == 0)

-- A same-document re-render must not trigger a second initial check.
assert(auto:onReaderReady("book.epub", 1) == false)
assert(next(ui.tasks) == nil)
assert(#calls == 1)

-- Count only actual page changes; schedule after threshold and debounce until idle.
assert(auto:onPageUpdate(1) == false)
assert(auto:onPageUpdate(2) == true)
assert(auto:onPageUpdate(2) == false)
assert(auto:onPageUpdate(3) == true)
assert(auto.page_changes == 2)
assert(next(ui.tasks) == nil)
assert(auto:onPageUpdate(4) == true)
assert(auto.page_changes == 3)
assert(ui.tasks[auto.idle_task] == 5)

-- A further page turn restarts the idle timer.
assert(auto:onPageUpdate(5) == true)
assert(ui.tasks[auto.idle_task] == 5)
ui.now = 10
ui:run(auto.idle_task)
-- Initial check was less than min_interval ago, so it reschedules rather than checking.
assert(#calls == 1)
assert(ui.tasks[auto.idle_task] == 20)

-- After the cooldown, one idle check is dispatched.
ui.now = 30
ui:run(auto.idle_task)
assert(calls[2] == "page_idle")
assert(auto.page_changes == 0)

-- Below-threshold page turns do not create extra requests.
auto:onPageUpdate(6)
auto:onPageUpdate(7)
assert(next(ui.tasks) == nil)

-- Closing a document cancels all pending work and resets its identity.
auto:onPageUpdate(8)
assert(ui.tasks[auto.idle_task] == 5)
auto:onCloseDocument()
assert(next(ui.tasks) == nil)
assert(auto.document_path == nil and auto.page_changes == 0)

-- Disabling auto sync cancels scheduled work.
auto:onReaderReady("next.epub", 1)
assert(ui.tasks[auto.initial_task] == 0.1)
auto:setEnabled(false)
assert(next(ui.tasks) == nil)
assert(auto.document_path == nil)
assert(auto:onPageUpdate(2) == false)

-- Re-enabling on the same still-open document must schedule a fresh initial check.
auto:setEnabled(true)
assert(auto:onReaderReady("next.epub", 1) == true)
assert(ui.tasks[auto.initial_task] == 0.1)
ui:run(auto.initial_task)
assert(calls[3] == "reader_ready")

-- Closing the widget releases all scheduled tasks.
auto:onReaderReady("last.epub", 1)
auto:onCloseWidget()
assert(next(ui.tasks) == nil)
assert(auto.enabled == false)

print("auto_sync_spec: OK")
