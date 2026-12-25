local AutoSync = require("weread_sync/auto_sync")

local function make_ui()
    local ui = { tasks = {}, now = 0 }
    function ui:scheduleIn(delay, task) self.tasks[task] = delay end
    function ui:unschedule(task) self.tasks[task] = nil end
    function ui:getElapsedTimeSinceBoot() return self.now end
    function ui:run(task)
        assert(self.tasks[task] ~= nil, "task is not scheduled")
        self.tasks[task] = nil
        task()
    end
    return ui
end

local ui = make_ui()
local online = true
local calls = {}
local auto = AutoSync:new(ui, function(reason)
    calls[#calls + 1] = reason
end, {
    page_threshold = 3, idle_delay = 5, min_interval = 30,
    is_online = function() return online end,
})

assert(auto:onReaderReady("book.epub", 1) == false)
assert(next(ui.tasks) == nil and #calls == 0)
auto:setEnabled(true)
assert(auto:onReaderReady("book.epub", 1) == true)
assert(ui.tasks[auto.initial_task] == 0.1)
ui:run(auto.initial_task)
assert(calls[1] == "reader_ready" and auto.last_check_at == 0)

assert(auto:onReaderReady("book.epub", 1) == false)
assert(next(ui.tasks) == nil and #calls == 1)
assert(auto:onPageUpdate(1) == false)
assert(auto:onPageUpdate(2) == true)
assert(auto:onPageUpdate(2) == false)
assert(auto:onPageUpdate(3) == true)
assert(auto.page_changes == 2 and next(ui.tasks) == nil)
assert(auto:onPageUpdate(4) == true)
assert(ui.tasks[auto.idle_task] == 5)
assert(auto:onPageUpdate(5) == true)
ui.now = 10
ui:run(auto.idle_task)
assert(#calls == 1 and ui.tasks[auto.idle_task] == 20)
ui.now = 30
ui:run(auto.idle_task)
assert(calls[2] == "page_idle" and auto.page_changes == 0)

auto:onPageUpdate(6)
auto:onPageUpdate(7)
auto:onPageUpdate(8)
assert(ui.tasks[auto.idle_task] == 5)
auto:onCloseDocument()
assert(next(ui.tasks) == nil and auto.document_path == nil)

-- Offline open is deferred without issuing a doomed request.
online = false
assert(auto:onReaderReady("offline.epub", 1) == true)
ui:run(auto.initial_task)
assert(#calls == 2 and auto.awaiting_network == true)

-- A network-connected event retries once the device is online.
online = true
assert(auto:onNetworkConnected() == true)
assert(ui.tasks[auto.recovery_task] == 0.5)
ui:run(auto.recovery_task)
assert(calls[3] == "recovery" and auto.awaiting_network == false)

-- Suspend cancels timers but preserves document identity and page state.
auto:onPageUpdate(2)
auto:onPageUpdate(3)
auto:onPageUpdate(4)
assert(ui.tasks[auto.idle_task] == 5)
assert(auto:onSuspend() == true)
assert(next(ui.tasks) == nil and auto.document_path == "offline.epub")
assert(auto:onPageUpdate(5) == false)
assert(auto:onResume() == true)
assert(ui.tasks[auto.recovery_task] == 1)
ui:run(auto.recovery_task)
-- Recovery checks are throttled to one per recovery_min_interval (30s
-- default, as configured in main.lua): the resume check reschedules
-- instead of firing immediately after the previous recovery.
assert(calls[4] == nil and ui.tasks[auto.recovery_task] == 30)
ui.now = ui.now + 30
ui:run(auto.recovery_task)
assert(calls[4] == "recovery")

-- Resume while offline waits for the network event.
online = false
assert(auto:onSuspend() == true)
assert(auto:onResume() == true)
assert(next(ui.tasks) == nil and auto.awaiting_network == true)
online = true
assert(auto:onNetworkConnected() == true)
ui.now = ui.now + 30 -- past the recovery throttle window
ui:run(auto.recovery_task)
assert(calls[5] == "recovery")

-- Disconnecting cancels a pending idle timer; reconnect creates one recovery check.
auto:onPageUpdate(5)
auto:onPageUpdate(6)
auto:onPageUpdate(7)
assert(ui.tasks[auto.idle_task] == 5)
auto:onNetworkDisconnecting()
assert(ui.tasks[auto.idle_task] == nil)

-- Duplicate recovery events are coalesced.
auto:onNetworkDisconnecting()
assert(auto:onNetworkConnected() == true)
assert(auto:onNetworkConnected() == true)
assert(ui.tasks[auto.recovery_task] == 0.5)
ui.now = ui.now + 30
ui:run(auto.recovery_task)
assert(calls[6] == "recovery")

auto:onCloseDocument()
auto:setEnabled(false)
assert(next(ui.tasks) == nil and auto.document_path == nil)
auto:setEnabled(true)
assert(auto:onReaderReady("next.epub", 1) == true)
assert(ui.tasks[auto.initial_task] == 0.1)
auto:setEnabled(false)
assert(next(ui.tasks) == nil and auto.document_path == nil)

auto:setEnabled(true)
assert(auto:onReaderReady("last.epub", 1) == true)
auto:onCloseWidget()
assert(next(ui.tasks) == nil and auto.enabled == false)

print("auto_sync_spec: OK")
