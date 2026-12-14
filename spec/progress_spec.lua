local Progress = require("weread_sync/progress")

assert(Progress.fromWeReadPercent(0) == 0)
assert(Progress.fromWeReadPercent(50) == 0.5)
assert(Progress.fromWeReadPercent(100) == 1)
assert(Progress.toWeReadPercent(0.5) == 50)
assert(Progress.toWeReadPercent(1) == 100)
assert(Progress.fromWeReadPercent(-1) == nil)
assert(Progress.fromWeReadPercent(101) == nil)
assert(Progress.toWeReadPercent(-0.1) == nil)
assert(Progress.toWeReadPercent(1.1) == nil)

print("progress_spec: OK")
