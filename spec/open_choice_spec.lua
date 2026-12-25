local OpenChoice = require("weread_sync/open_choice")

-- Explicit-pull intent persisted across plugin reload (FileManager ->
-- ReaderUI dofile()s main.lua again, wiping module locals; the intent
-- therefore lives in settings and is validated here).
local intent = { file_path = "/mnt/us/books/孽子.epub", expires_at = 2000 }
assert(OpenChoice.intentValid(intent, "/mnt/us/books/孽子.epub", 1500))
local ok, why = OpenChoice.intentValid(intent, "/mnt/us/books/other.epub", 1500)
assert(not ok and why == "path_mismatch")
ok, why = OpenChoice.intentValid(intent, "/mnt/us/books/孽子.epub", 2001)
assert(not ok and why == "expired")
ok, why = OpenChoice.intentValid(nil, "/mnt/us/books/孽子.epub", 1500)
assert(not ok and why == "no_intent")

-- User video case: local first pages (~0.2%) vs cloud 19% must prompt
-- on normal open; near-identical progress stays quiet.
assert(OpenChoice.decide(0.2, 19.2) == "prompt")
assert(OpenChoice.decide(19.2, 0.2) == "prompt")
assert(OpenChoice.decide(15.52, 15.9) == "quiet")
assert(OpenChoice.decide(15.52, 17.52) == "quiet")
assert(OpenChoice.decide(15.52, 17.53) == "prompt")
assert(OpenChoice.decide(15.52, nil) == "quiet")
assert(OpenChoice.decide(nil, 19.2) == "quiet")

-- Landing verification: swallowed jump (still page 1) is detected,
-- anchor landing within tolerance passes.
assert(not OpenChoice.landed(0.2, 19.2))
assert(OpenChoice.landed(19.2, 19.2))
assert(OpenChoice.landed(17.5, 19.2))
assert(not OpenChoice.landed(16.0, 19.2))
assert(not OpenChoice.landed(nil, 19.2))

print("open_choice_spec: OK")
