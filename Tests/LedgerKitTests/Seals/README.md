# Seal bytes

`seal-v1.json` holds one sealed value per row of the table in SPEC §9.1, with a
fixed key and nonce. `SealedStoreTests/sealBytesMatchTheSpec` checks LedgerKit's
seal against it byte for byte.

`make-seal-v1.py` wrote it, using OpenSSL's AES-GCM instead of CryptoKit.

**The seal is wire format.** If the test fails, fix the seal. Regenerate the file
only when the script and SPEC §9.1 disagree, and never after `0.2.0` ships: a
different seal is a new seal version, with a file of its own.
