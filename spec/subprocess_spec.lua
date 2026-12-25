-- subprocess_spec: 验证后台 worker 通过临时文件回传结果，
-- 避免 runInSubProcess 管道缓冲(约64KiB)导致的大响应体死锁；
-- 并验证临时目录不可用时小响应降级为直接走管道。

local worker_output

package.preload["ffi/util"] = function()
    return {
        runInSubProcess = function(fn)
            worker_output = nil
            fn(123, 77) -- child_pid=123, write_fd=77
            return 123, 77
        end,
        writeToFD = function(_, value) worker_output = value end,
        isSubProcessDone = function() return true end,
        readAllFromFD = function() return worker_output end,
    }
end

package.preload["ui/uimanager"] = function()
    return {
        preventStandby = function() end,
        allowStandby = function() end,
        scheduleIn = function(_, _, callback) callback() end,
    }
end

local Subprocess = require("weread_sync/subprocess")

-- 大响应体（超过管道缓冲）必须完整回传，且不经过管道本身。
local big = string.rep("x", 300 * 1024) -- 300 KiB
local big_packet, big_err
Subprocess.run(function()
    return { payload = big }
end, function(packet, err)
    big_packet, big_err = packet, err
end)
assert(big_err == nil, tostring(big_err))
assert(type(big_packet) == "table" and big_packet.payload == big,
    "large payload must round-trip through the temp file")

-- 管道里应携带临时文件路径（F: 前缀），而不是序列化后的内容。
assert(type(worker_output) == "string" and worker_output:sub(1, 2) == "F:",
    "the pipe must carry an F: temp file path, got: " .. tostring(worker_output))

-- 任务抛出异常时，回传 { ok = false, error = ... }。
local fail_packet, fail_err
Subprocess.run(function()
    error("boom")
end, function(packet, err)
    fail_packet, fail_err = packet, err
end)
assert(fail_err == nil, tostring(fail_err))
assert(type(fail_packet) == "table" and fail_packet.ok == false)
assert(tostring(fail_packet.error):find("boom", 1, true) ~= nil)

-- 临时目录不可用时，小响应降级为直接走管道（D: 前缀）。
-- Deterministic on desktop too: /tmp exists there, so simulate the
-- temp file being unwritable instead of relying on a missing dir.
local real_io_open = io.open
io.open = function(path, mode)
    if type(path) == "string" and path:find(".weread_sync_", 1, true) then
        return nil, "simulated unwritable temp dir"
    end
    return real_io_open(path, mode)
end
local inline_packet, inline_err
Subprocess.run(function()
    return { payload = "small" }
end, function(packet, err)
    inline_packet, inline_err = packet, err
end)
assert(inline_err == nil, tostring(inline_err))
assert(type(inline_packet) == "table" and inline_packet.payload == "small",
    "small payload must degrade to the pipe when the temp dir is unavailable")
assert(type(worker_output) == "string" and worker_output:sub(1, 2) == "D:",
    "the pipe must carry a D: inline payload, got: " .. tostring(worker_output))
io.open = real_io_open

print("subprocess_spec: OK")
