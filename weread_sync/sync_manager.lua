-- Manual synchronization coordinator.
-- It never decides a conflict silently: callers must explicitly choose
-- use_local, use_cloud, or cancel after inspecting the current binding.
local Position = require("weread_sync/position")
local PositionMapper = require("weread_sync/position_mapper")
local SummaryAnchor = require("weread_sync/summary_anchor")
local Identity = require("weread_sync/identity")

local ok_logger, logger = pcall(require, "logger")
if not ok_logger then logger = { warn = function() end } end

-- Cap a single reported reading session at 4 hours; longer gaps are
-- almost certainly idle/sleep time, not reading.
local MAX_READING_SECONDS = 4 * 60 * 60

local SyncManager = {}
SyncManager.__index = SyncManager

function SyncManager:new(settings, reader_context, uploader, options)
    options = options or {}
    return setmetatable({
        settings = assert(settings),
        reader_context = assert(reader_context),
        uploader = assert(uploader),
        tolerance = math.max(0, tonumber(options.tolerance) or 0.5),
        -- How far the coordinate-mapped percent may drift from a maintained
        -- gateway percent before the mapping is distrusted. chapterOffset
        -- is a raw XHTML source offset, so the mapping inflates position;
        -- a maintained gateway percent wins beyond this gap (after the
        -- summary anchor, which wins over both).
        mapping_tolerance = math.max(0, tonumber(options.mapping_tolerance) or 1.5),
        identity = options.identity or Identity,
        now = options.now or os.time,
        reading_file_path = nil,
        reading_started_at = nil,
        busy = false,
    }, self)
end

-- Track real elapsed reading time for the open book so uploads report a
-- truthful rt instead of the old hard-coded 0 (which left the server
-- record with progress=0 / isStartReading=0 in live testing).
function SyncManager:noteReaderReady(file_path)
    if type(file_path) ~= "string" or file_path == "" then return end
    if self.reading_file_path ~= file_path or not self.reading_started_at then
        self.reading_file_path = file_path
        self.reading_started_at = self.now()
    end
end

function SyncManager:elapsedReadingSeconds(file_path)
    if not self.reading_started_at then return 0 end
    if file_path and self.reading_file_path ~= file_path then return 0 end
    local elapsed = math.floor(self.now() - self.reading_started_at)
    if elapsed < 0 then return 0 end
    return math.min(elapsed, MAX_READING_SECONDS)
end

function SyncManager:resetReadingTimer(file_path)
    if file_path and self.reading_file_path ~= file_path then return end
    self.reading_started_at = self.now()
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
        local record_available = cloud.cloud_progress_available == true
            and cloud_percent ~= nil and cloud_percent >= 0 and cloud_percent <= 100
        -- Live-verified: the gateway percent can be 0 (unmaintained) while
        -- chapter coordinates and summary are real. A 0 percent next to
        -- real coordinates is not a position; never fall back to it.
        local has_coordinates = cloud.chapter_uid ~= nil
            or (tonumber(cloud.chapter_offset) or 0) > 0
            or tostring(cloud.summary or "") ~= ""
        local gateway_reliable = record_available and cloud_percent > 0
        local mapped
        if record_available then
            mapped = PositionMapper.remoteToLocal(cloud.chapters, {
                chapter_uid = cloud.chapter_uid,
                chapter_idx = cloud.chapter_idx,
                chapter_offset = cloud.chapter_offset,
            }, position.toc_entries, position.total_pages)
        end
        -- Root cure: anchor on the summary sentence in the local document.
        -- chapterOffset is a raw XHTML source offset, so the coordinate
        -- mapping alone inflates the position (ratio ~1.50 in testing).
        local anchor
        if record_available and tostring(cloud.summary or "") ~= "" then
            local reference = mapped and mapped.fraction
                or (gateway_reliable and cloud_percent / 100 or nil)
            anchor = SummaryAnchor.find(ui, cloud.summary, reference)
        end

        local delta
        local status
        local cloud_fraction
        local cloud_target_page
        local cloud_position_source
        local has_cloud_progress = record_available
            and (gateway_reliable or mapped ~= nil or anchor ~= nil or has_coordinates)
        if not has_cloud_progress then
            status = "cloud_missing"
        else
            if anchor then
                cloud_fraction = anchor.fraction
                cloud_target_page = anchor.page
                cloud_position_source = "summary_anchor"
            elseif mapped and (not gateway_reliable
                or math.abs(mapped.percent - cloud_percent) <= self.mapping_tolerance) then
                cloud_fraction = mapped.fraction
                cloud_target_page = mapped.target_page
                cloud_position_source = mapped.source
                if not gateway_reliable then
                    logger.warn("WeReadSync: gateway percent unmaintained (0); "
                        .. "using chapter coordinates, whose offset is in "
                        .. "XHTML source units and may read ahead")
                end
            elseif gateway_reliable then
                cloud_fraction = cloud_percent / 100
                cloud_position_source = "whole_book_percent"
                if mapped then
                    logger.warn("WeReadSync: coordinate mapping disagrees with "
                        .. "gateway percent; mapped=" .. tostring(mapped.percent)
                        .. " gateway=" .. tostring(cloud_percent)
                        .. " (chapterOffset is a source offset, not words)")
                end
            elseif mapped then
                cloud_fraction = mapped.fraction
                cloud_target_page = mapped.target_page
                cloud_position_source = mapped.source
            end
            if cloud_fraction then
                local cloud_position_percent = cloud_fraction * 100
                delta = cloud_position_percent - position.percent
                status = math.abs(delta) <= self.tolerance and "same" or "conflict"
            else
                has_cloud_progress = false
                status = "cloud_missing"
            end
        end

        if self.settings and type(self.settings.get) == "function"
            and self.settings:get("diag_log", false) == true and logger then
            logger.warn(string.format(
                "WeReadSync DIAG gateway_percent=%s mapped_percent=%s "
                .. "chapter_uid=%s chapter_idx=%s chapter_offset=%s "
                .. "source=%s cloud_percent=%s local_percent=%s "
                .. "anchor_page=%s summary=%s",
                tostring(cloud_percent),
                tostring(mapped and mapped.percent),
                tostring(cloud.chapter_uid), tostring(cloud.chapter_idx),
                tostring(cloud.chapter_offset),
                tostring(cloud_position_source),
                tostring(cloud_fraction and cloud_fraction * 100),
                tostring(position.percent),
                tostring(anchor and anchor.page),
                tostring(cloud.summary or ""):sub(1, 60)))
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
            cloud_gateway_reliable = gateway_reliable,
            cloud_mapped_percent = mapped and mapped.percent or nil,
            cloud_anchor = anchor,
            cloud_fraction = cloud_fraction,
            cloud_target_page = cloud_target_page,
            cloud_summary = cloud.summary,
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
    -- use_cloud must not be vetoed by local drift: on slow e-ink the
    -- document keeps paginating/restoring after inspect, so the local
    -- percent legitimately moves before resolve. Cloud wins anyway.
    -- use_local keeps the strict guard (never upload a stale position).
    if choice ~= "use_cloud"
        and math.abs(current_position.percent - snapshot.local_position.percent) > 0.01 then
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
        local target_page = tonumber(snapshot.cloud_target_page)
        local summary = snapshot.cloud_summary
            or (snapshot.cloud_context and snapshot.cloud_context.summary)
            or ""
        local ok, jumped, goto_err, landed_page
        if snapshot.cloud_anchor and snapshot.cloud_anchor.xpointer ~= nil then
            ok, jumped, goto_err = pcall(
                Position.gotoXPointer, ui, snapshot.cloud_anchor.xpointer)
            landed_page = snapshot.cloud_anchor.page
            if ok and not jumped then
                -- Stale xpointer (layout changed): fall back to the
                -- anchor fraction rather than failing the pull.
                ok, jumped, goto_err = pcall(Position.gotoFraction, ui, fraction)
            end
        elseif target_page and type(Position.gotoSummaryNearPage) == "function" then
            ok, jumped, goto_err, landed_page = pcall(
                Position.gotoSummaryNearPage, ui, target_page, summary, 4
            )
        elseif target_page and type(Position.gotoPage) == "function" then
            ok, jumped, goto_err = pcall(Position.gotoPage, ui, target_page)
            landed_page = target_page
        else
            ok, jumped, goto_err = pcall(Position.gotoFraction, ui, fraction)
        end
        if not ok then
            callback(nil, "cloud_jump_exception: " .. tostring(jumped))
            return false
        end
        if not jumped then
            callback(nil, "cloud_jump_failed: " .. tostring(goto_err))
            return false
        end
        local final_percent = fraction * 100
        if landed_page and current_position.total_pages and current_position.total_pages > 0 then
            final_percent = (landed_page / current_position.total_pages) * 100
        end
        callback({
            action = "downloaded",
            book_id = snapshot.book_id,
            percent = final_percent,
            page = landed_page,
            gateway_percent = snapshot.cloud_percent,
            position_source = snapshot.cloud_position_source,
        })
        return true
    end

    local elapsed_seconds = self:elapsedReadingSeconds(snapshot.file_path)
    local upload_position = {}
    for key, value in pairs(current_position) do upload_position[key] = value end
    upload_position.elapsed_seconds = elapsed_seconds
    local ok, started = pcall(
        self.uploader.upload,
        self.uploader,
        snapshot.book_id,
        upload_position,
        function(result, upload_err)
            if not result then
                callback(nil, upload_err)
                return
            end
            self:resetReadingTimer(snapshot.file_path)
            callback({
                action = "uploaded",
                book_id = snapshot.book_id,
                percent = current_position.percent,
                rt = tonumber(result.rt) or elapsed_seconds,
                upload_result = result,
            })
        end,
        { elapsed_seconds = elapsed_seconds }
    )
    if not ok then
        callback(nil, "local_upload_exception: " .. tostring(started))
        return false
    end
    return started
end

return SyncManager
