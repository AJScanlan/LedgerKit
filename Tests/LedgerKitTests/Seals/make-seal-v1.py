#!/usr/bin/env python3
"""Writes seal-v1.json: the bytes SPEC §9.1's seal, version 1, must produce.

The expected bytes come from OpenSSL, through Python's `cryptography` package,
and never from CryptoKit. A test that took them from LedgerKit's own code would
only show that the format hasn't changed, not that it is the one in the SPEC.

    python3 -m pip install cryptography
    python3 make-seal-v1.py > seal-v1.json

The keys and nonces are fixed and public. Never use them for anything else.
"""

import json

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

CONVERSATION = "01980E5A-0000-7000-8000-000000000001"
KEY_ID = "01980E5A-0000-7000-8000-0000000000A1"
KEY = bytes(range(32))

# No two numbers within a row match, so swapping two fields changes the bytes.
# The plaintexts are arbitrary: a seal never looks inside one.
ROWS = [
    {
        "value": "event",
        "fields": {"schema_version": 1, "sequence": 4102},
        "nonce": bytes(range(0x10, 0x1C)),
        "plaintext": '{"payload":{"kind":"titleChanged","title":"Valley folds 101"}}',
    },
    {
        "value": "snapshot",
        "fields": {"schema_version": 1, "reducer_version": 3, "up_to_sequence": 4100},
        "nonce": bytes(range(0x20, 0x2C)),
        "plaintext": '{"title":"Valley folds 101"}',
    },
    {
        "value": "title",
        "fields": {},
        "nonce": bytes(range(0x30, 0x3C)),
        "plaintext": "Valley folds 101 \u2013 \u6298\u308a\u7d19",
    },
]


def sealed(row):
    lines = ["ledgerkit.seal.1", row["value"], CONVERSATION, KEY_ID]
    lines += [str(number) for number in row["fields"].values()]
    authenticated = "".join(line + "\n" for line in lines)
    # `encrypt` returns ciphertext || tag, so this is nonce || ciphertext || tag.
    combined = row["nonce"] + AESGCM(KEY).encrypt(
        row["nonce"], row["plaintext"].encode(), authenticated.encode()
    )
    return {
        "value": row["value"],
        **row["fields"],
        "conversation": CONVERSATION,
        "key_id": KEY_ID,
        "key": KEY.hex(),
        "nonce": row["nonce"].hex(),
        "plaintext": row["plaintext"],
        "authenticated_data": authenticated,
        "sealed": combined.hex(),
    }


print(json.dumps([sealed(row) for row in ROWS], indent=2, ensure_ascii=False))
