-- Pure decisions for book-open progress handling.
-- Kept dependency-free so the Kindle failure modes are spec-testable:
--  * explicit pull intent must survive plugin reload (persisted), and
--  * normal open prompts local-vs-cloud only on a real difference.
local OpenChoice = {}

OpenChoice.PROMPT_THRESHOLD = 2.0 -- percentage points

--- Is a persisted explicit-pull intent still valid for this file?
function OpenChoice.intentValid(intent, file_path, now)
    if type(intent) ~= "table" then return false, "no_intent" end
    if type(file_path) ~= "string" or file_path == "" then
        return false, "no_file_path"
    end
    if intent.file_path ~= file_path then return false, "path_mismatch" end
    now = tonumber(now) or os.time()
    if now > (tonumber(intent.expires_at) or 0) then
        return false, "expired"
    end
    return true
end

--- Decide what a normal book open should do once cloud progress is known.
-- Returns "prompt" (show 本地 vs 云端 choice), "quiet" (difference too
-- small / no cloud progress), based on percentage-point difference.
function OpenChoice.decide(local_percent, cloud_percent, threshold)
    local local_pct = tonumber(local_percent)
    local cloud_pct = tonumber(cloud_percent)
    if local_pct == nil or cloud_pct == nil then return "quiet" end
    threshold = tonumber(threshold) or OpenChoice.PROMPT_THRESHOLD
    if math.abs(cloud_pct - local_pct) > threshold then
        return "prompt"
    end
    return "quiet"
end

--- Did a pull jump actually land near the cloud position?
-- Slow e-ink layout can swallow a GotoLink issued before the document
-- finished paginating; callers retry while this returns false.
function OpenChoice.landed(current_percent, cloud_percent, tolerance)
    local current = tonumber(current_percent)
    local cloud = tonumber(cloud_percent)
    if current == nil or cloud == nil then return false end
    tolerance = tonumber(tolerance) or 2.0
    return math.abs(current - cloud) <= tolerance
end

return OpenChoice
