-- subprocess_spec: 验证后台 worker 通过临时文件回传结果，
-- 避免 runInSubProcess 管道缓冲(约64KiB)导致的大响应体死锁。

local worker_output

package.preload["ffi/util"] = function()
    return {
        runInSubProcess = function(fn)
            worker_output = nil
            fn(nil, 77)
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

-- 临时文件在读取后应被删除（此处校验协议返回的是文件路径而非内容）。
assert(type(worker_output) == "string" and worker_output:sub(1, 1) ~= "{",
    "the pipe must carry a temp file path, not the serialised payload")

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

print("subprocess_spec: OK")
