#!/usr/bin/env python3
"""Builds signed_bundle.cbor, a fixed NB/2 page bundle signed independently
of the Odin code, with Python's `cryptography` (OpenSSL) for ed25519,
ML-DSA-65 and HKDF. test_signed_bundle_vector checks that proto decodes it
and shows the pinned fingerprint, so a change to the signed message, the
key derivation or the wire layout cannot pass unnoticed.

The bundle holds the code bytes 01 02 03 04 and no assets, and is signed by
the publisher seed 00 01 .. 1f. ML-DSA signing is randomized, so running
this again gives a different (equally valid) file.

    python3 tests/proto/testdata/make_signed_bundle.py
"""
import hashlib
import hmac
import pathlib

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, mldsa

RAW = (serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def cbor_head(major, n):
    if n < 24:
        return bytes([major << 5 | n])
    for ai, size in ((24, 1), (25, 2), (26, 4)):
        if n < 1 << (8 * size):
            return bytes([major << 5 | ai]) + n.to_bytes(size, "big")
    raise ValueError(n)


def bstr(b):
    return cbor_head(2, len(b)) + b


def tstr(s):
    return cbor_head(3, len(s)) + s.encode()


seed = bytes(range(32))
code = bytes([1, 2, 3, 4])

# hash = BLAKE2b-256 of the deterministic CBOR of {"code", "assets"}.
content = cbor_head(5, 2) + tstr("code") + bstr(code) + tstr("assets") + cbor_head(5, 0)
digest = hashlib.blake2b(content, digest_size=32).digest()

# The ML-DSA-65 seed is HKDF-SHA512(salt = empty, ikm = seed, info, 32 bytes).
prk = hmac.new(b"\0" * 64, seed, hashlib.sha512).digest()
dsa_seed = hmac.new(prk, b"NB publisher ML-DSA-65 seed\x01", hashlib.sha512).digest()[:32]

ed = ed25519.Ed25519PrivateKey.from_private_bytes(seed)
dsa = mldsa.MLDSA65PrivateKey.from_seed_bytes(dsa_seed)
publisher = ed.public_key().public_bytes(*RAW) + dsa.public_key().public_bytes(*RAW)
assert len(publisher) == 1984

message = b"NB/2 bundle\0" + digest + publisher
sig = ed.sign(message) + dsa.sign(message)
assert len(sig) == 3373

bundle = (
    cbor_head(5, 5)
    + tstr("code") + bstr(code)
    + tstr("assets") + cbor_head(5, 0)
    + tstr("hash") + bstr(digest)
    + tstr("publisher") + bstr(publisher)
    + tstr("sig") + bstr(sig)
)
out = pathlib.Path(__file__).with_name("signed_bundle.cbor")
out.write_bytes(bundle)
print(f"wrote {out} ({len(bundle)} bytes), hash {digest.hex()}")
