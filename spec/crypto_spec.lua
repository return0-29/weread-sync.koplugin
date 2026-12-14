local Crypto = require("weread_sync/crypto")

assert(Crypto.md5_hex("abc") == "900150983cd24fb0d6963f7d28e17f72")
assert(Crypto.sha256_hex("abc") ==
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

print("crypto_spec: OK")
