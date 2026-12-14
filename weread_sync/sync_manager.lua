-- Manual synchronization coordinator.
-- It never decides a conflict silently: callers must explicitly choose
-- use_local, use_cloud, or cancel after inspecting the current binding.
local Position = require("weread_sync/position")
local PositionMapper = require("weread_sync/position_mapper")
local Identity = require("weread_sync/identity")

local SyncManager = {}
SyncManager.__index = SyncManager

function SyncManager:new(settings, reader_context, uploader, options)
    options = options or {}
    return setmetatable({
        settings = assert(settings),
        reader_context = assert(reader_context),
        uploader = assert(uploader),
        tolerance = math.max(0, tonumber(options.tolerance) or 0.5),
        identity = options.identity or Identity,
        busy = false,
    }, self)
end

function SyncManager:inspect(ui, callback)
    assert(type(callback) == "function", "callback is required")
    if self.busy then
        callback(nil, "sync_inspection_busy")
        return false
    end

    local position, position_err = Position.fromUI(ui)
    if not position then
        callback(nil, position_err)
        return false
    end
    if type(position.file_path) ~= "string" or position.file_path == "" then
        callback(nil, "document_path_unavailable")
        return false
    end

    local binding = self.settings:getBookBinding(position.file_path)
    if type(binding) ~= "table" or tostring(binding.book_id or "") == "" then
        callback({
            status = "unbound",
            file_path = position.file_path,
            local_position = position,
            binding = nil,
        })
        return true
    end

    local book_id = tostring(binding.book_id)
    local identity_reader = binding.file_quick_sha256
        and self.identity.quickFromFile or self.identity.fromFile
    local file_identity, identity_err = identity_reader(position.file_path)
    if not file_identity then
        callback(nil, "file_identity_failed: " .. tostring(identity_err))
        return false
    end
    if binding.file_size and (binding.file_quick_sha256 or binding.file_sha256)
        and not self.identity.matches({
            size = binding.file_size,
            sha256 = binding.file_sha256,
            quick_sha256 = binding.file_quick_sha256,
            mtime = binding.file_mtime,
        }, file_identity) then
        callback({
            status = "file_changed",
            file_path = position.file_path,
            book_id = book_id,
            binding = binding,
            local_position = position,
        })
        return true
    end
    if not binding.file_size or not binding.file_quick_sha256 then
        if type(self.settings.updateBookFingerprint) == "function" then
            self.settings:updateBookFingerprint(position.file_path, file_identity)
            binding.file_size = file_identity.size
            binding.file_sha256 = file_identity.sha256
        end
    end
    self.busy = true
    local finished = false
    local function finish(snapshot, err)
        if finished then return end
        finished = true
        self.busy = false
        callback(snapshot, err)
    end

    local function on_cloud(cloud, cloud_err)
        if not cloud then
            finish(nil, "cloud_progress_fetch_failed: " .. tostring(cloud_err))
            return
        end

        local cloud_percent = tonumber(cloud.percent)
        local has_cloud_progress = cloud.cloud_progress_available == true
            and cloud_percent ~= nil and cloud_percent >= 0 and cloud_percent <= 100
        local delta
        local status
        local cloud_fraction
        local cloud_position_source
        if not has_cloud_progress then
            status = "cloud_missing"
        else
            local mapped = PositionMapper.remoteToLocal(cloud.chapters, {
                chapter_uid = cloud.chapter_uid,
                chapter_idx = cloud.chapter_idx,
                chapter_offset = cloud.chapter_offset,
            })
            if mapped then
                cloud_fraction = mapped.fraction
                cloud_position_source = mapped.source
            else
                cloud_fraction = cloud_percent / 100
                cloud_position_source = "whole_book_percent"
            end
            local cloud_position_percent = cloud_fraction * 100
            delta = cloud_position_percent - position.percent
            status = math.abs(delta) <= self.tolerance and "same" or "conflict"
        end

        finish({
            status = status,
            file_path = position.file_path,
            book_id = book_id,
            binding = binding,
            file_identity = file_identity,
            local_position = position,
            cloud_context = cloud,
            cloud_percent = has_cloud_progress and cloud_percent or nil,
            cloud_fraction = cloud_fraction,
            cloud_position_percent = cloud_fraction and cloud_fraction * 100 or nil,
            cloud_position_source = cloud_position_source,
            cloud_progress_available = has_cloud_progress,
            delta = delta,
            tolerance = self.tolerance,
        })
    end

    local ok, fetch_err = pcall(
        self.reader_context.fetchCloud,
        self.reader_context,
        book_id,
        on_cloud
    )
    if not ok then
        finish(nil, "cloud_progress_fetch_exception: " .. tostring(fetch_err))
    end
    return true
end

function SyncManager:resolve(ui, snapshot, choice, callback)
    callback = callback or function() end
    if type(snapshot) ~= "table" then
        callback(nil, "sync_snapshot_required")
        return false
    end
    if choice == "cancel" then
        callback({ action = "cancelled" })
        return true
    end
    if choice ~= "use_local" and choice ~= "use_cloud" then
        callback(nil, "invalid_sync_choice")
        return false
    end
    if snapshot.status == "unbound" or not snapshot.binding then
        callback(nil, "book_not_bound")
        return false
    end
    if choice == "use_cloud" and not snapshot.cloud_progress_available then
        callback(nil, "cloud_progress_unavailable")
        return false
    end

    local current_position, position_err = Position.fromUI(ui)
    if not current_position then
        callback(nil, "cannot_recheck_local_position: " .. tostring(position_err))
        return false
    end
    if current_position.file_path ~= snapshot.file_path then
        callback(nil, "document_changed")
        return false
    end
    if math.abs(current_position.percent - snapshot.local_position.percent) > 0.01 then
        callback(nil, "local_position_changed")
        return false
    end

    local current_identity, identity_err = self.identity.quickFromFile(snapshot.file_path)
    if not current_identity then
        callback(nil, "file_identity_recheck_failed: " .. tostring(identity_err))
        return false
    end
    local expected_identity = snapshot.file_identity
        or (snapshot.binding.file_sha256 and {
            size = snapshot.binding.file_size,
            sha256 = snapshot.binding.file_sha256,
            quick_sha256 = snapshot.binding.file_quick_sha256,
            mtime = snapshot.binding.file_mtime,
        })
    if expected_identity and not self.identity.matches(expected_identity, current_identity) then
        callback(nil, "local_file_changed_after_inspection")
        return false
    end

    local current_binding = self.settings:getBookBinding(snapshot.file_path)
    if type(current_binding) ~= "table"
        or tostring(current_binding.book_id or "") ~= tostring(snapshot.book_id or "") then
        callback(nil, "book_binding_changed")
        return false
    end

    if choice == "use_cloud" then
        local fraction = tonumber(snapshot.cloud_fraction)
            or (snapshot.cloud_percent / 100)
        local ok, jumped, goto_err = pcall(Position.gotoFraction, ui, fraction)
        if not ok then
            callback(nil, "cloud_jump_exception: " .. tostring(jumped))
            return false
        end
        if not jumped then
            callback(nil, "cloud_jump_failed: " .. tostring(goto_err))
            return false
        end
        callback({
            action = "downloaded",
            book_id = snapshot.book_id,
            percent = fraction * 100,
            gateway_percent = snapshot.cloud_percent,
            position_source = snapshot.cloud_position_source,
            rt = 0,
        })
        return true
    end

    local ok, started = pcall(
        self.uploader.upload,
        self.uploader,
        snapshot.book_id,
        current_position,
        function(result, upload_err)
            if not result then
                callback(nil, upload_err)
                return
            end
            callback({
                action = "uploaded",
                book_id = snapshot.book_id,
                percent = current_position.percent,
                rt = 0,
                upload_result = result,
            })
        end
    )
    if not ok then
        callback(nil, "local_upload_exception: " .. tostring(started))
        return false
    end
    return started
end

return SyncManager
