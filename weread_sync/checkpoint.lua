-- Local final-progress checkpoint helpers.
-- A checkpoint is only valid for the same bound book and file fingerprint.
local Checkpoint = {}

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

function Checkpoint.needsRestore(checkpoint, current_position, tolerance)
    if type(checkpoint) ~= "table" or type(current_position) ~= "table" then
        return false
    end
    tolerance = math.max(0, tonumber(tolerance) or 0.01)
    local saved = tonumber(checkpoint.percent)
    local current = tonumber(current_position.percent)
    if not saved or not current then return false end
    return math.abs(saved - current) > tolerance
end

return Checkpoint
