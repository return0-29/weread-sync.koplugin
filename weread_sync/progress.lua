-- 跨设备同步的主定位：全书百分比（0.0 - 1.0）。
-- 微信读书 API 的 progress 通常为 0 - 100；内部统一使用 0.0 - 1.0。
local Progress = {}

function Progress.fromWeReadPercent(percent)
    if type(percent) ~= "number" then
        return nil, "progress must be a number"
    end
    if percent < 0 or percent > 100 then
        return nil, "progress out of range"
    end
    return percent / 100
end

function Progress.toWeReadPercent(fraction)
    if type(fraction) ~= "number" then
        return nil, "fraction must be a number"
    end
    if fraction < 0 or fraction > 1 then
        return nil, "fraction out of range"
    end
    return fraction * 100
end

function Progress.clamp(fraction)
    if type(fraction) ~= "number" then
        return nil
    end
    return math.max(0, math.min(1, fraction))
end

return Progress
