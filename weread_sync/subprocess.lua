-- Shared background-worker runner.
--
-- Runs `task` (a function returning a JSON-serialisable table) in a forked
-- subprocess and delivers the result to `on_done(packet, err)` on the UI thread.
--
-- The result travels back through a temporary file, NOT through the
-- runInSubProcess pipe: util.writeToFD performs a single blocking C.write, and
-- the kernel pipe buffer is only ~64 KiB. Writing a large response body while
-- the parent reads only after the child exits deadlocks (the child blocks on
-- the full pipe, the parent waits for the child to exit). A temporary file
-- removes that limit, and a poll-count watchdog bounds any still-stuck worker.
--
-- os.tmpname() is NOT used: on Android KOReader's LuaJIT builds it on mkstemp
-- against /tmp, which does not exist, so it throws and the whole worker dies
-- silently (surfacing as "worker_result_missing"). Instead the temp file lives
-- in KOReader's writable data directory (DataStorage:getDataDir, with env/-
-- /tmp fallbacks), and small payloads degrade to the pipe itself.
--
-- Protocol (child -> parent, through the pipe):
--   F:<tmp_path>     task produced a serialised packet in this temp file
--   D:<json>         small payload sent inline (never used above ~60 KiB)
--   E:<message>      the worker failed (short error string)

local Subprocess = {}

local POLL_INTERVAL = 0.15
local DEFAULT_MAX_SECONDS = 30 -- watchdog: kill a stuck worker after this long.
local INLINE_LIMIT = 60 * 1024 -- payloads below this may skip the temp file.

local function temp_dir()
    -- Preferred: KOReader's writable data directory (always exists on device).
    local ok, ds = pcall(require, "datastorage")
    if ok and type(ds) == "table" and ds.getDataDir then
        local ok2, dir = pcall(ds.getDataDir, ds)
        if ok2 and type(dir) == "string" and dir ~= "" then
            return dir
        end
    end
    for _, key in ipairs({ "TMPDIR", "TMP", "TEMP", "XDG_RUNTIME_DIR", "KO_HOME" }) do
        local v = os.getenv(key)
        if type(v) == "string" and v ~= "" then
            return v
        end
    end
    return "/tmp"
end

function Subprocess.run(task, on_done, max_seconds)
    assert(type(task) == "function", "task is required")
    assert(type(on_done) == "function", "on_done is required")

    -- Watchdog budget. Long-poll requests (e.g. the QR login getLoginInfo call
    -- that the official page keeps open for up to 60 s) pass a larger budget;
    -- everything else keeps the 30 s default.
    local limit_seconds = tonumber(max_seconds) or DEFAULT_MAX_SECONDS
    if limit_seconds < DEFAULT_MAX_SECONDS then limit_seconds = DEFAULT_MAX_SECONDS end
    local poll_limit = math.ceil(limit_seconds / POLL_INTERVAL)

    local FFIUtil = require("ffi/util")
    local UIManager = require("ui/uimanager")

    local ok_json, json = pcall(require, "json")
    if not ok_json then ok_json, json = pcall(require, "rapidjson") end
    local function encode(value)
        if not ok_json then error("JSON module unavailable") end
        if json.encode then return json.encode(value) end
        return json:encode(value)
    end
    local function decode(value)
        if not ok_json then error("JSON module unavailable") end
        if json.decode then return json.decode(value) end
        return json:decode(value)
    end

    -- Resolve the temp directory once, on the UI thread, before forking.
    local dir = temp_dir()

    local pid, read_fd = FFIUtil.runInSubProcess(function(child_pid, write_fd)
        local function emit(msg)
            pcall(FFIUtil.writeToFD, write_fd, msg, true)
        end

        local ok, result = pcall(function()
            local ok_task, packet = pcall(task)
            if not ok_task then packet = { ok = false, error = tostring(packet) } end
            if type(packet) ~= "table" then
                packet = { ok = false, error = "invalid_worker_result" }
            end
            local body = encode(packet)

            -- Preferred path: a temp file in the writable data directory.
            if dir and dir ~= "" then
                local pid_part = tonumber(child_pid) or 0
                local tmp_path = string.format(
                    "%s/.weread_sync_%d_%d.tmp", dir, pid_part, os.time())
                local ok_file, file = pcall(io.open, tmp_path, "wb")
                if ok_file and file then
                    local ok_write = pcall(file.write, file, body)
                    pcall(file.close, file)
                    if ok_write then
                        return "F:" .. tmp_path
                    end
                end
            end

            -- Degraded path: small payloads fit the pipe buffer safely.
            if #body < INLINE_LIMIT then
                return "D:" .. body
            end
            return "E:temp_file_unavailable"
        end)

        if ok and type(result) == "string" then
            emit(result)
        else
            emit("E:" .. tostring(result or "worker_failed"))
        end
    end, true)

    if not pid then
        on_done(nil, "Unable to start background worker: " .. tostring(read_fd))
        return nil
    end

    UIManager:preventStandby()
    local finished = false
    local polls = 0
    local function finish(packet, err)
        if finished then return end
        finished = true
        UIManager:allowStandby()
        on_done(packet, err)
    end

    local function poll()
        if finished then return end
        polls = polls + 1
        if polls > poll_limit then
            -- Watchdog: the worker never finished. Kill it so the UI is never
            -- stuck on a hung request, drain the pipe and surface an error.
            if FFIUtil.terminateSubProcess then
                FFIUtil.terminateSubProcess(pid)
            end
            pcall(FFIUtil.readAllFromFD, read_fd)
            finish(nil, "background_request_timeout")
            return
        end
        if not FFIUtil.isSubProcessDone(pid) then
            UIManager:scheduleIn(POLL_INTERVAL, poll)
            return
        end
        local raw = FFIUtil.readAllFromFD(read_fd) or ""
        local tag = raw:sub(1, 2)
        local payload = raw:sub(3)

        local packet_raw
        if tag == "E:" then
            finish(nil, payload ~= "" and payload or "background_worker_failed")
            return
        elseif tag == "D:" then
            packet_raw = payload
        elseif tag == "F:" then
            local file = io.open(payload, "rb")
            if not file then
                finish(nil, "worker_result_missing")
                return
            end
            packet_raw = file:read("*a")
            file:close()
            os.remove(payload)
        else
            finish(nil, "worker_result_missing")
            return
        end

        local ok, packet = pcall(decode, packet_raw or "")
        if not ok or type(packet) ~= "table" then
            finish(nil, "invalid_worker_result")
        else
            finish(packet, nil)
        end
    end
    UIManager:scheduleIn(POLL_INTERVAL, poll)
    return pid
end

return Subprocess
