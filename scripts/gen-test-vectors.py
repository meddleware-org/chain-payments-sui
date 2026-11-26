#!/usr/bin/env python3
"""Generates the quote-signature test vectors shared by the Move tests and the Chain Payments service.

The quote message is QUOTE_DOMAIN followed by the BCS encoding of each field (see `quote_message` in
sources/chain_payments.move). The key is a fixed TEST key (seed 0x01 * 32); it signs nothing real.

    python3 -I scripts/gen-test-vectors.py   # writes tests/vectors.json and tests/vectors.move

Inputs: none (every value is fixed here). Needs the `cryptography` package for ed25519.
Outputs: tests/vectors.json (read by the service's tests, which must agree with it byte for byte) and tests/vectors.move
(read by the Move tests). Both are deterministic: ed25519 signatures are, so a re-run writes identical files unless this
script changed. Exit code: 0 on success; any error is an exception (non-zero).
Side effects: overwrites those two files in this repository; nothing else is touched.
The doc comments in tests/vectors.move are written by this script (the file says "Do not edit"), so a change to them
is made here and the file regenerated.
"""
import json
import sys
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

# The repository root (the parent of scripts/), so the script works from any directory.
ROOT = Path(__file__).resolve().parent.parent
# Domain separation for quote signatures: the same tag as `QUOTE_DOMAIN` in sources/chain_payments.move.
DOMAIN = b"chain-payments:quote:v1"
# The merchant the Move tests create first (sender 0xA): deterministic in test_scenario.
MERCHANT_ID = "034401905bebdf8c04f3cd5f04f442a39372c8dc321c29edfb4f9cb30b23ab96"
# The coin type string as the contract signs it (`type_name::with_defining_ids<SUI>().into_string()`: the address in 64 hex digits, no 0x).
SUI = "0000000000000000000000000000000000000000000000000000000000000002::sui::SUI"
# One average month in milliseconds (365.25 / 12 days), as in the contract.
MONTH_MS = 2_629_800_000


def uleb(n: int) -> bytes:
    """The ULEB128 encoding of `n` (how BCS writes a vector's length)."""
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def vec(b: bytes) -> bytes:
    """The BCS encoding of a byte vector: its length as ULEB128, then the bytes."""
    return uleb(len(b)) + b


def u64(n: int) -> bytes:
    """The BCS encoding of a u64: 8 bytes, little-endian."""
    return n.to_bytes(8, "little")


def message(q: dict) -> bytes:
    """The bytes a quote signature covers: the domain tag, then each field in BCS, in the order `quote_message` appends them."""
    return (
        DOMAIN
        + bytes.fromhex(q["merchant"])
        + vec(q["session"].encode())
        + vec(q["coinType"].encode())
        + u64(q["amount"])
        + u64(q["units"])
        + u64(q["periodMs"])
        + vec(q["subscriptionRef"].encode())
        + u64(q["expiresMs"])
        + vec(q["nonce"].encode())
    )


def main() -> None:
    """Build the quotes, sign them with the fixed test key, add the negative vectors, and write both output files."""
    # A fixed seed makes the key (and so every signature) the same on every run; it protects nothing.
    key = Ed25519PrivateKey.from_private_bytes(bytes([1]) * 32)
    public = key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    # The basic quote every other one is derived from (two units of a one-month plan, expiring at 61 s).
    base = dict(merchant=MERCHANT_ID, session="s1", coinType=SUI, amount=5000, units=2, periodMs=MONTH_MS,
                subscriptionRef="acct1", expiresMs=61_000, nonce="n1")
    # The positive quotes the Move tests pay, one per behaviour: the basic payment, a second one, one that runs too far ahead, and a one-off payment with no ledger.
    quotes = {
        "basic": base,
        "second": {**base, "session": "s2", "nonce": "n2", "amount": 2500, "units": 1},
        "too_far": {**base, "session": "s3", "nonce": "n3", "amount": 30_000, "units": 12},
        "one_off": {**base, "session": "s4", "nonce": "n4", "units": 1, "periodMs": 0, "subscriptionRef": ""},
    }
    # The JSON the service's tests read: the public key, each positive quote with its message and signature, and the negative vectors.
    out = {"publicKey": public.hex(), "quotes": {}, "negative": {}}
    # Each positive quote: the exact message bytes and the test key's signature over them (ed25519 is deterministic, so a re-run writes the same bytes).
    for name, q in quotes.items():
        m = message(q)
        out["quotes"][name] = {**q, "message": m.hex(), "signature": key.sign(m).hex()}
    # Negative vectors: the basic quote's valid signature presented with one field changed (every field the message
    # covers), and a truncated signature. Every implementation must refuse each one.
    basic_sig = out["quotes"]["basic"]["signature"]
    # One negative vector per field of the message: the same signature, one field changed.
    changed = {
        "other_merchant": {**base, "merchant": "00" * 31 + "01"},
        "other_session": {**base, "session": "s9"},
        "other_coin_type": {**base, "coinType": SUI.replace("::sui::SUI", "::usdc::USDC")},
        "other_amount": {**base, "amount": base["amount"] - 1},
        "other_units": {**base, "units": base["units"] + 1},
        "other_period": {**base, "periodMs": base["periodMs"] * 2},
        "other_reference": {**base, "subscriptionRef": "acct2"},
        "other_expiry": {**base, "expiresMs": base["expiresMs"] + 1},
        "other_nonce": {**base, "nonce": "n9"},
    }
    # Each negative vector keeps the basic quote's signature, so it must fail because the message changed, not because the signature is malformed.
    for name, q in changed.items():
        out["negative"][name] = {**q, "message": message(q).hex(), "signature": basic_sig}
    # And a truncated signature on the unchanged message: a malformed signature must fail too.
    out["negative"]["truncated_signature"] = {**base, "message": message(base).hex(), "signature": basic_sig[:-2]}
    # The service reads this file (it keeps a copy that CI compares with this one).
    (ROOT / "tests" / "vectors.json").write_text(json.dumps(out, indent=1) + "\n")
    # tests/vectors.move: one function per value, each with a doc comment (the file is generated, so its comments are written here).
    lines = [
        "// Generated by scripts/gen-test-vectors.py (a fixed TEST key). Do not edit.",
        "#[test_only]",
        "/// The quote-signature test vectors shared with the Chain Payments service, from a fixed TEST key (generated by scripts/gen-test-vectors.py: do not edit).",
        "module chain_payments::vectors;",
        "",
        "/// The ed25519 public key of the fixed TEST key (seed 0x01 repeated 32 times): the merchant in the tests is created with it.",
        f"public fun public_key(): vector<u8> {{ x\"{out['publicKey']}\" }}",
    ]
    for name, q in out["quotes"].items():
        lines.append(f"/// The test key's signature over the `{name}` quote's message.")
        lines.append(f"public fun {name}_signature(): vector<u8> {{ x\"{q['signature']}\" }}")
        lines.append(f"/// The exact bytes of the `{name}` quote's signed message, as `quote_message` must produce them.")
        lines.append(f"public fun {name}_message(): vector<u8> {{ x\"{q['message']}\" }}")
    # The negative vectors as two parallel vectors (messages, then signatures) the test loops over.
    neg = list(out["negative"].values())
    lines.append("/// The negative vectors (messages and signatures in the same order): each must fail verification.")
    lines.append("public fun negative_messages(): vector<vector<u8>> { vector[" + ", ".join(f'x\"{q["message"]}\"' for q in neg) + "] }")
    lines.append("/// The signatures for `negative_messages`, in the same order: the basic quote's valid signature, and for the last vector a truncated copy.")
    lines.append("public fun negative_signatures(): vector<vector<u8>> { vector[" + ", ".join(f'x\"{q["signature"]}\"' for q in neg) + "] }")
    # The Move side of the same data, read by tests/chain_payments_tests.move.
    (ROOT / "tests" / "vectors.move").write_text("\n".join(lines) + "\n")
    # Progress goes to stderr, so stdout stays empty.
    print(f"wrote {len(quotes)} vectors and {len(out['negative'])} negative ones", file=sys.stderr)


# Run only as a script, not when imported.
if __name__ == "__main__":
    main()
