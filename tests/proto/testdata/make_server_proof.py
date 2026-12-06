#!/usr/bin/env python3
"""Builds server_proof.bin, a fixed NB/3 server identity and handshake proof
made independently of the Odin code, with Python's `cryptography` (OpenSSL)
for ed25519, ML-DSA-65 and HKDF. test_server_proof_vector checks that proto
derives the same public key and id from the seed, and accepts the proof, so
a change to the key derivation, the id, the signed message or the proof
layout cannot pass unnoticed.

The server seed is 00 01 .. 1f and the handshake hash is 40 41 .. 7f. The
file is id (32 bytes) || public key (1984) || proof (3374). ML-DSA signing
is randomized, so running this again gives a different (equally valid)
file.

    python3 tests/proto/testdata/make_server_proof.py
"""
import hashlib
import hmac
import pathlib

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, mldsa

RAW = (serialization.Encoding.Raw, serialization.PublicFormat.Raw)

seed = bytes(range(32))
transcript = bytes(range(64, 128))

# The ML-DSA-65 seed is HKDF-SHA512(salt = empty, ikm = seed, info, 32 bytes).
prk = hmac.new(b"\0" * 64, seed, hashlib.sha512).digest()
dsa_seed = hmac.new(prk, b"NB server ML-DSA-65 seed\x01", hashlib.sha512).digest()[:32]

ed = ed25519.Ed25519PrivateKey.from_private_bytes(seed)
dsa = mldsa.MLDSA65PrivateKey.from_seed_bytes(dsa_seed)
public = ed.public_key().public_bytes(*RAW) + dsa.public_key().public_bytes(*RAW)
assert len(public) == 1984

server_id = hashlib.blake2b(b"NB server id ed25519+ML-DSA-65\0" + public, digest_size=32).digest()

context = b"NB/3 server handshake"
message = context + b"\0" + server_id + transcript
proof = bytes([1]) + ed.sign(message) + dsa.sign(message, context)
assert len(proof) == 3374

out = pathlib.Path(__file__).with_name("server_proof.bin")
out.write_bytes(server_id + public + proof)
print(f"wrote {out}, id {server_id.hex()}")
