-- Local final-progress checkpoint helpers.
-- A checkpoint is only valid for the same bound book and file fingerprint.
local Checkpoint = {}

-- Only interrupt the reader when the saved close position differs
-- meaningfully from where the book reopened. Tiny drift (e.g. the
-- 0.20% -> 0.51% case seen on device) is silently discarded.
Checkpoint.PROMPT_MIN_PERCENT_POINTS = 2
Checkpoint.PROMPT_MIN_PAGES = 5

function Checkpoint.create(position, binding, identity)
    if type(position) ~= "table" or type(binding) ~= "table"
        or type(position.file_path) ~= "string" or position.file_path == ""
        or tostring(binding.book_id or "") == "" then
        return nil, "checkpoint_context_unavailable"
    end
    if not tonumber(position.fraction) or not tonumber(position.percent) then
        return nil, "checkpoint_position_unavailable"
    end
    if type(identity) ~= "table" or not tonumber(identity.size)
        or type(identity.quick_sha256) ~= "string" then
        return nil, "checkpoint_fingerprint_unavailable"
    end
    return {
        file_path = position.file_path,
        book_id = tostring(binding.book_id),
        fraction = math.max(0, math.min(1, tonumber(position.fraction))),
        percent = math.max(0, math.min(100, tonumber(position.percent))),
        current_page = tonumber(position.current_page),
        total_pages = tonumber(position.total_pages),
        file_size = tonumber(identity.size),
        file_quick_sha256 = identity.quick_sha256,
        saved_at = os.time(),
    }
end

function Checkpoint.matches(checkpoint, file_path, binding, identity)
    if type(checkpoint) ~= "table" or type(binding) ~= "table" then
        return false, "checkpoint_context_unavailable"
    end
    if checkpoint.file_path ~= file_path then
        return false, "checkpoint_path_mismatch"
    end
    if tostring(checkpoint.book_id or "") ~= tostring(binding.book_id or "") then
        return false, "checkpoint_binding_mismatch"
    end
    if not identity or tonumber(checkpoint.file_size) ~= tonumber(identity.size)
        or checkpoint.file_quick_sha256 ~= identity.quick_sha256 then
        return false, "checkpoint_file_changed"
    end
    if not tonumber(checkpoint.fraction) or checkpoint.fraction < 0 or checkpoint.fraction > 1 then
        return false, "checkpoint_position_invalid"
    end
    return true
end

--- True only for a meaningful difference: more than 2 percentage
--- points, or more than 5 pages when page numbers are available.
function Checkpoint.shouldPrompt(checkpoint, current_position)
    if type(checkpoint) ~= "table" or type(current_position) ~= "table" then
        return false
    end
    local saved = tonumber(checkpoint.percent)
    local current = tonumber(current_position.percent)
    if saved and current
        and math.abs(saved - current) > Checkpoint.PROMPT_MIN_PERCENT_POINTS then
        return true
    end
    local saved_page = tonumber(checkpoint.current_page)
    local current_page = tonumber(current_position.current_page)
    if saved_page and current_page
        and math.abs(saved_page - current_page) > Checkpoint.PROMPT_MIN_PAGES then
        return true
    end
    return false
end

--- Decide what to do with a pending checkpoint.
--- options.explicit_cloud_pull: user explicitly chose
--- "打开并拉取云端进度"; the cloud pull supersedes the local
--- checkpoint, so it is consumed without ever prompting.
--- Returns "suppress_pull", "prompt", or "clear_silent".
function Checkpoint.decide(checkpoint, current_position, options)
    options = type(options) == "table" and options or {}
    if options.explicit_cloud_pull == true or options.suppress_checkpoint == true then
        return "suppress_pull"
    end
    if Checkpoint.shouldPrompt(checkpoint, current_position) then
        return "prompt"
    end
    return "clear_silent"
end

function Checkpoint.needsRestore(checkpoint, current_position, tolerance)
    if type(checkpoint) ~= "table" or type(current_position) ~= "table" then
        return false
    end
    if tolerance == nil then
        return Checkpoint.shouldPrompt(checkpoint, current_position)
    end
    tolerance = math.max(0, tonumber(tolerance) or 0)
    local saved = tonumber(checkpoint.percent)
    local current = tonumber(current_position.percent)
    if not saved or not current then return false end
    return math.abs(saved - current) > tolerance
end

--- What to do when a bound book closes. Latest local progress syncs to
--- cloud silently; the checkpoint is only a fallback for offline /
--- failed upload, and a later explicit pull always supersedes it.
--- Returns "silent_upload", "queue_offline", or "none".
function Checkpoint.closeAction(options)
    options = type(options) == "table" and options or {}
    if options.bound ~= true then return "none" end
    if options.online == true and options.logged_in == true then
        return "silent_upload"
    end
    return "queue_offline"
end

return Checkpoint
