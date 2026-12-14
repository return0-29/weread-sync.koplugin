-- Web Reader Cookie jar. Only WeRead session cookies are retained.
local Cookie = {}

function Cookie.toHeader(cookies)
    local parts = {}
    for key, value in pairs(cookies or {}) do
        if type(key) == "string" and type(value) == "string" and value ~= "" then
            parts[#parts + 1] = key .. "=" .. value
        end
    end
    table.sort(parts)
    return table.concat(parts, "; ")
end

function Cookie.merge(cookies, updates)
    local result = {}
    for key, value in pairs(cookies or {}) do result[key] = value end
    for key, value in pairs(updates or {}) do result[key] = value end
    return result
end

function Cookie.mergeSetCookie(cookies, set_cookie)
    local result = Cookie.merge(cookies, {})
    if type(set_cookie) == "table" then
        for _, value in ipairs(set_cookie) do
            result = Cookie.mergeSetCookie(result, value)
        end
        return result
    end
    if type(set_cookie) ~= "string" then return result end
    local allowed = { ptcz = true, RK = true, pgv_pvid = true }
    -- Cookie values may legitimately contain the letters 'r' and 'n'.
    -- Do not escape those letters inside a Lua pattern character class.
    for name, value in set_cookie:gmatch("([%w_]+)=([^;,]*)") do
        if name:match("^wr_") or allowed[name] then
            if value == "" then result[name] = nil else result[name] = value end
        end
    end
    return result
end

function Cookie.hasLogin(cookies)
    return type(cookies) == "table"
        and ((type(cookies.wr_skey) == "string" and #cookies.wr_skey >= 8)
        or (type(cookies.wr_gid) == "string" and #cookies.wr_gid >= 5))
end

return Cookie
