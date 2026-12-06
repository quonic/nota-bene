package proto

import "core:crypto"
import "core:crypto/blake2b"
import "core:crypto/ed25519"
import "core:crypto/hkdf"
import "core:crypto/mldsa"
import "core:encoding/cbor"
import "core:encoding/hex"
import "core:os"
import "core:strings"

HASH_SIZE :: 32

// What a server sends for a page: the page executable (its manifest is the
// ELF's .nb_manifest section) plus named assets, a content hash, and an
// optional publisher signature over that hash.
//
// The hash makes bundles content-addressed (a cached copy can be revalidated
// with Request.have); the signature, by a key separate from the server's
// transport key, lets mirrors serve a page while the browser still checks
// who published it.
//
// Signatures are hybrid: a publisher has an ed25519 key and an ML-DSA-65
// key, and a signed bundle carries both public keys and both signatures, so
// it cannot be forged unless both algorithms are broken. There is no
// ed25519-only form.
Bundle :: struct {
	code:      []u8,
	assets:    map[string][]u8,
	hash:      []u8, // BLAKE2b-256 of the canonical encoding of code + assets
	publisher: []u8, // ed25519 public key || ML-DSA-65 public key, or empty
	sig:       []u8, // ed25519 signature || ML-DSA-65 signature of signed_message, or empty
}

// Domain separation, so a bundle signature can never be confused with
// anything else the publisher key signs.
SIGN_CONTEXT :: "NB/2 bundle\x00"

PUBLISHER_DSA :: mldsa.Parameters.ML_DSA_65
DSA_PUBLIC_KEY_SIZE :: 1952 // mldsa.PUBLIC_KEY_SIZES[PUBLISHER_DSA]
DSA_SIGNATURE_SIZE  :: 3309 // mldsa.SIGNATURE_SIZES[PUBLISHER_DSA]

PUBLISHER_SIZE           :: ed25519.PUBLIC_KEY_SIZE + DSA_PUBLIC_KEY_SIZE // 1984
PUBLISHER_SIGNATURE_SIZE :: ed25519.SIGNATURE_SIZE + DSA_SIGNATURE_SIZE   // 3373

// A publisher key file holds one 32-byte seed. It is the ed25519 private key
// as it always was, and the ML-DSA-65 seed is derived from it, so key files
// made before signatures were hybrid keep their ed25519 key. Someone who
// breaks ed25519 recovers its secret scalar, not this seed (that would take
// a SHA-512 preimage), so the derived key stays secret.
PUBLISHER_SEED_SIZE :: ed25519.PRIVATE_KEY_SIZE
@(private)
DSA_SEED_INFO :: "NB publisher ML-DSA-65 seed"

// A publisher's signing key: both halves of the hybrid.
Publisher_Key :: struct {
	ed:  ed25519.Private_Key,
	dsa: mldsa.Private_Key,
}

// Sets up both halves of `key` from a publisher seed.
publisher_key_from_seed :: proc(key: ^Publisher_Key, seed: []u8) -> bool {
	if len(seed) != PUBLISHER_SEED_SIZE || !ed25519.private_key_set_bytes(&key.ed, seed) {
		return false
	}
	dsa_seed: [mldsa.PRIVATE_KEY_SEED_SIZE]u8
	defer crypto.zero_explicit(&dsa_seed, size_of(dsa_seed))
	hkdf.extract_and_expand(.SHA512, nil, seed, transmute([]u8)string(DSA_SEED_INFO), dsa_seed[:])
	return mldsa.private_key_set_bytes(&key.dsa, PUBLISHER_DSA, dsa_seed[:])
}

publisher_key_clear :: proc(key: ^Publisher_Key) {
	ed25519.private_key_clear(&key.ed)
	mldsa.private_key_clear(&key.dsa)
}

// Writes the composite public key, as it goes in Bundle.publisher.
publisher_public_bytes :: proc(key: ^Publisher_Key, dst: []u8) {
	ensure(len(dst) == PUBLISHER_SIZE, "proto: invalid publisher key buffer")
	ed25519.private_key_public_bytes(&key.ed, dst[:ed25519.PUBLIC_KEY_SIZE])
	mldsa.private_key_public_bytes(&key.dsa, dst[ed25519.PUBLIC_KEY_SIZE:])
}

// A short form of a composite publisher key for people to compare, in the
// same style as key_fingerprint. It covers both keys, so a bundle that keeps
// someone's ed25519 key but brings its own ML-DSA key shows another name.
publisher_fingerprint :: proc(publisher: []u8, allocator := context.allocator) -> string {
	k: Key
	ctx: blake2b.Context
	blake2b.init(&ctx, KEY_SIZE)
	blake2b.update(&ctx, publisher)
	blake2b.final(&ctx, k[:])
	return key_fingerprint(k, allocator)
}

@(private)
Bundle_Content :: struct {
	code:   []u8,
	assets: map[string][]u8,
}

bundle_hash :: proc(code: []u8, assets: map[string][]u8) -> (h: [HASH_SIZE]u8, ok: bool) {
	content := Bundle_Content{code = code, assets = assets}
	data, err := cbor.marshal(content, cbor.ENCODE_FULLY_DETERMINISTIC, context.temp_allocator, context.temp_allocator)
	if err != nil {
		return
	}
	ctx: blake2b.Context
	blake2b.init(&ctx, HASH_SIZE)
	blake2b.update(&ctx, data)
	blake2b.final(&ctx, h[:])
	return h, true
}

// What both halves of a publisher signature sign. It includes the whole
// composite key, so the two halves cannot be split up and paired with
// another publisher's.
@(private)
signed_message :: proc(hash, publisher: []u8) -> []u8 {
	return transmute([]u8)strings.concatenate({SIGN_CONTEXT, string(hash), string(publisher)}, context.temp_allocator)
}

// Builds and encodes a bundle. `signer` may be nil.
bundle_encode :: proc(code: []u8, assets: map[string][]u8, signer: ^Publisher_Key, allocator := context.allocator) -> (data: []u8, hash: [HASH_SIZE]u8, ok: bool) {
	hash = bundle_hash(code, assets) or_return
	b := Bundle{code = code, assets = assets, hash = hash[:]}
	pub: [PUBLISHER_SIZE]u8
	sig: [PUBLISHER_SIGNATURE_SIZE]u8
	if signer != nil {
		publisher_public_bytes(signer, pub[:])
		msg := signed_message(hash[:], pub[:])
		ed25519.sign(&signer.ed, msg, sig[:ed25519.SIGNATURE_SIZE])
		mldsa.sign(&signer.dsa, nil, msg, sig[ed25519.SIGNATURE_SIZE:]) or_return
		b.publisher = pub[:]
		b.sig = sig[:]
	}
	enc, err := cbor.marshal(b, cbor.ENCODE_SMALL, allocator, context.temp_allocator)
	return enc, hash, err == nil
}

// Decodes and verifies a bundle: the hash must match the content, and a
// signature, if present, must verify against the included publisher key,
// both halves of it.
bundle_decode :: proc(data: []u8, allocator := context.allocator) -> (b: Bundle, err: Error) {
	if cbor.unmarshal(data, &b, {.Disallow_Streaming}, allocator, context.temp_allocator) != nil {
		bundle_destroy(&b, allocator)
		return {}, .Bad_Bundle
	}
	defer if err != nil {
		bundle_destroy(&b, allocator)
	}
	want, ok := bundle_hash(b.code, b.assets)
	if !ok || len(b.hash) != HASH_SIZE || string(b.hash) != string(want[:]) {
		return b, .Bad_Bundle
	}
	switch {
	case len(b.publisher) == 0 && len(b.sig) == 0:
	case len(b.publisher) == PUBLISHER_SIZE && len(b.sig) == PUBLISHER_SIGNATURE_SIZE:
		if !publisher_verify(b.publisher, signed_message(b.hash, b.publisher), b.sig) {
			return b, .Bad_Bundle
		}
	case:
		return b, .Bad_Bundle // includes NB/1's ed25519-only signatures
	}
	return b, nil
}

bundle_destroy :: proc(b: ^Bundle, allocator := context.allocator) {
	delete(b.code, allocator)
	for name, data in b.assets {
		delete(name, allocator)
		delete(data, allocator)
	}
	delete(b.assets)
	delete(b.hash, allocator)
	delete(b.publisher, allocator)
	delete(b.sig, allocator)
	b^ = {}
}

// Checks both halves of a composite signature. Both lengths are already
// checked.
@(private)
publisher_verify :: proc(publisher, msg, sig: []u8) -> bool {
	ed_pub: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&ed_pub, publisher[:ed25519.PUBLIC_KEY_SIZE]) ||
	   !ed25519.verify(&ed_pub, msg, sig[:ed25519.SIGNATURE_SIZE]) {
		return false
	}
	dsa_pub: mldsa.Public_Key
	defer mldsa.public_key_clear(&dsa_pub)
	return(
		mldsa.public_key_set_bytes(&dsa_pub, PUBLISHER_DSA, publisher[ed25519.PUBLIC_KEY_SIZE:]) &&
		mldsa.verify(&dsa_pub, nil, msg, sig[ed25519.SIGNATURE_SIZE:]) \
	)
}

// Loads a publisher signing key (its seed, as hex text), creating it if
// missing.
signing_key_load_or_create :: proc(path: string, key: ^Publisher_Key) -> (created: bool, ok: bool) {
	if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		decoded, derr := hex.decode(transmute([]u8)strings.trim_space(string(data)), context.temp_allocator)
		defer crypto.zero_explicit(raw_data(decoded), len(decoded))
		if derr != nil {
			return false, false
		}
		return false, publisher_key_from_seed(key, decoded)
	}
	if !crypto.HAS_RAND_BYTES {
		return false, false
	}
	seed: [PUBLISHER_SEED_SIZE]u8
	defer crypto.zero_explicit(&seed, size_of(seed))
	crypto.rand_bytes(seed[:])
	if !publisher_key_from_seed(key, seed[:]) {
		return false, false
	}
	return true, write_private_file(path, strings.concatenate({string(hex.encode(seed[:], context.temp_allocator)), "\n"}, context.temp_allocator))
}
