-- Lifecycle-driven automatic sync checks.
-- Progress conflicts always remain an explicit user decision.
local AutoSync = {}
AutoSync.__index = AutoSync

function AutoSync:new(ui_manager, run_check, options)
    options = options or {}
    assert(ui_manager and type(ui_manager.scheduleIn) == "function", "ui_manager is required")
    assert(type(run_check) == "function", "run_check is required")
    local self = setmetatable({
        ui = ui_manager,
        run_check = run_check,
        is_online = options.is_online,
        enabled = false,
        page_threshold = math.max(1, math.floor(tonumber(options.page_threshold) or 8)),
        idle_delay = math.max(1, tonumber(options.idle_delay) or 20),
        min_interval = math.max(0, tonumber(options.min_interval) or 180),
        recovery_min_interval = math.max(0, tonumber(options.recovery_min_interval) or 30),
        document_path = nil,
        last_page = nil,
        page_changes = 0,
        last_check_at = nil,
        last_recovery_at = nil,
        initial_task = nil,
        idle_task = nil,
        recovery_task = nil,
        idle_scheduled = false,
        recovery_scheduled = false,
        suspended = false,
        awaiting_network = false,
    }, self)

    self.initial_task = function()
        if not self.enabled or not self.document_path or self.suspended then return end
        if not self:_isOnline() then
            self.awaiting_network = true
            return
        end
        self.page_changes = 0
        self:_runCheck("reader_ready")
    end

    self.idle_task = function()
        self.idle_scheduled = false
        if not self.enabled or not self.document_path or self.suspended
            or self.page_changes < self.page_threshold then
            return
        end
        if not self:_isOnline() then
            self.awaiting_network = true
            return
        end
        local now = self:_now()
        local remaining = self.min_interval - (now - (self.last_check_at or -math.huge))
        if remaining > 0 then
            self:_scheduleIdle(remaining)
            return
        end
        self.page_changes = 0
        self:_runCheck("page_idle")
    end

    self.recovery_task = function()
        self.recovery_scheduled = false
        if not self.enabled or not self.document_path or self.suspended then return end
        if not self:_isOnline() then
            self.awaiting_network = true
            return
        end
        local now = self:_now()
        local remaining = self.recovery_min_interval - (now - (self.last_recovery_at or -math.huge))
        if remaining > 0 then
            self:_scheduleRecovery(remaining)
            return
        end
        self.last_recovery_at = now
        self.awaiting_network = false
        self.page_changes = 0
        self:_runCheck("recovery")
    end
    return self
end

function AutoSync:_now()
    if type(self.ui.getElapsedTimeSinceBoot) == "function" then
        local ok, value = pcall(self.ui.getElapsedTimeSinceBoot, self.ui)
        if ok and tonumber(value) then return tonumber(value) end
    end
    return os.time()
end

function AutoSync:_isOnline()
    if type(self.is_online) ~= "function" then return true end
    local ok, value = pcall(self.is_online)
    return ok and value == true
end

function AutoSync:_runCheck(reason)
    self.last_check_at = self:_now()
    local ok = pcall(self.run_check, reason)
    if not ok then
        -- A later network/lifecycle event may safely retry the inspection.
        self.awaiting_network = true
    end
end

function AutoSync:_cancelInitial()
    if self.initial_task then self.ui:unschedule(self.initial_task) end
end

function AutoSync:_cancelIdle()
    if self.idle_scheduled then
        self.ui:unschedule(self.idle_task)
        self.idle_scheduled = false
    end
end

function AutoSync:_cancelRecovery()
    if self.recovery_scheduled then
        self.ui:unschedule(self.recovery_task)
        self.recovery_scheduled = false
    end
end

function AutoSync:_scheduleIdle(delay)
    self:_cancelIdle()
    self.idle_scheduled = true
    self.ui:scheduleIn(delay or self.idle_delay, self.idle_task)
end

function AutoSync:_scheduleRecovery(delay)
    self:_cancelRecovery()
    self.recovery_scheduled = true
    self.ui:scheduleIn(delay or 0.5, self.recovery_task)
end

function AutoSync:configure(options)
    options = options or {}
    if options.page_threshold ~= nil then
        self.page_threshold = math.max(1, math.floor(tonumber(options.page_threshold) or self.page_threshold))
    end
    if options.idle_delay ~= nil then
        self.idle_delay = math.max(1, tonumber(options.idle_delay) or self.idle_delay)
    end
    if options.min_interval ~= nil then
        self.min_interval = math.max(0, tonumber(options.min_interval) or self.min_interval)
    end
    if options.recovery_min_interval ~= nil then
        self.recovery_min_interval = math.max(0, tonumber(options.recovery_min_interval) or self.recovery_min_interval)
    end
    return self
end

function AutoSync:setEnabled(enabled)
    self.enabled = enabled == true
    if not self.enabled then self:onCloseDocument() end
    return self.enabled
end

function AutoSync:onReaderReady(file_path, current_page, skip_initial_check)
    if not self.enabled or type(file_path) ~= "string" or file_path == "" then
        return false
    end
    if self.document_path == file_path then
        self.last_page = tonumber(current_page) or self.last_page
        if skip_initial_check then
            self:_cancelInitial()
            self.last_check_at = self:_now()
        end
        return false
    end
    self:_cancelInitial()
    self:_cancelIdle()
    self:_cancelRecovery()
    self.document_path = file_path
    self.last_page = tonumber(current_page)
    self.page_changes = 0
    self.suspended = false
    self.awaiting_network = false
    if skip_initial_check then
        self.last_check_at = self:_now()
        return true
    end
    self.ui:scheduleIn(0.1, self.initial_task)
    return true
end

function AutoSync:onPageUpdate(page)
    if not self.enabled or not self.document_path or self.suspended then return false end
    page = tonumber(page)
    if not page then return false end
    if self.last_page == nil then
        self.last_page = page
        return false
    end
    if page == self.last_page then return false end
    self.last_page = page
    self.page_changes = self.page_changes + 1
    if self.page_changes >= self.page_threshold then
        self:_scheduleIdle(self.idle_delay)
    end
    return true
end

function AutoSync:onSuspend()
    if not self.enabled or not self.document_path then return false end
    self.suspended = true
    self:_cancelInitial()
    self:_cancelIdle()
    self:_cancelRecovery()
    return true
end

function AutoSync:onResume()
    if not self.enabled or not self.document_path then return false end
    self.suspended = false
    self:_cancelInitial()
    self:_cancelIdle()
    if self:_isOnline() then
        self.awaiting_network = true
        self:_scheduleRecovery(1)
    else
        self.awaiting_network = true
    end
    return true
end

function AutoSync:onNetworkDisconnecting()
    if not self.enabled or not self.document_path then return false end
    self.awaiting_network = true
    self:_cancelInitial()
    self:_cancelIdle()
    return true
end

function AutoSync:onNetworkConnected()
    if not self.enabled or not self.document_path or self.suspended
        or not self.awaiting_network then
        return false
    end
    self:_cancelInitial()
    self:_cancelIdle()
    self:_scheduleRecovery(0.5)
    return true
end

function AutoSync:onCloseDocument()
    self:_cancelInitial()
    self:_cancelIdle()
    self:_cancelRecovery()
    self.document_path = nil
    self.last_page = nil
    self.page_changes = 0
    self.suspended = false
    self.awaiting_network = false
end

function AutoSync:onCloseWidget()
    self:onCloseDocument()
    self.enabled = false
end

return AutoSync
