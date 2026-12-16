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
-- Protocol (child -> parent, through the pipe):
--   <tmp_path>       task produced a serialised packet in this temp file
--   ERR:<message>    the temp file could not be written (short error string)

local Subprocess = {}

local POLL_INTERVAL = 0.15
local MAX_POLLS = 200 -- ~30 s of polling before a stuck worker is killed.

function Subprocess.run(task, on_done)
    assert(type(task) == "function", "task is required")
    assert(type(on_done) == "function", "on_done is required")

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

    local pid, read_fd = FFIUtil.runInSubProcess(function(child_pid, write_fd)
        local ok, packet = pcall(task)
        if not ok then packet = { ok = false, error = tostring(packet) } end
        if type(packet) ~= "table" then
            packet = { ok = false, error = "invalid_worker_result" }
        end
        -- os.tmpname() is unique per process, but forked siblings inherit the
        -- same C tmpnam counter and could collide; suffix the child PID.
        local tmp = os.tmpname()
        if tmp then tmp = tmp .. "." .. tostring(child_pid) end
        local file = tmp and io.open(tmp, "wb")
        if file then
            local written = file:write(encode(packet))
            file:close()
            if written then
                FFIUtil.writeToFD(write_fd, tmp, true)
            else
                FFIUtil.writeToFD(write_fd, "ERR:temp_file_write_failed", true)
            end
        else
            FFIUtil.writeToFD(write_fd, "ERR:temp_file_unavailable", true)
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
        if polls > MAX_POLLS then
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
        if raw:sub(1, 4) == "ERR:" then
            finish(nil, raw:sub(5))
            return
        end
        local file = io.open(raw, "rb")
        if not file then
            finish(nil, "worker_result_missing")
            return
        end
        local content = file:read("*a")
        file:close()
        os.remove(raw)
        local ok, packet = pcall(decode, content or "")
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
