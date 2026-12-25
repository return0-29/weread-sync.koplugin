-- Run a single spec: KR=/path/to/koreader luajit spec/run_one.lua spec/x_spec.lua
local kr = os.getenv("KR")
package.path = "./?.lua;"
    .. (kr and (kr .. "/?.lua;" .. kr .. "/common/?.lua;"
        .. kr .. "/frontend/?.lua;") or "")
    .. package.path
package.cpath = (kr and (kr .. "/common/?.so;" .. kr .. "/libs/?.so;") or "")
    .. package.cpath
dofile(arg[1])
