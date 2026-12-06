package proto

import "core:crypto"
import "core:crypto/blake2b"
import "core:crypto/ed25519"
import "core:crypto/hkdf"
import "core:crypto/mldsa"
import "core:encoding/hex"
import "core:os"
import "core:strings"

// A composite signing key: ed25519 and ML-DSA-65, both of which must
// verify. Publishers sign page bundles with one (bundle.odin), and servers
// prove their identity with one in every handshake (session.odin).
Signing_Key :: struct {
	ed:  ed25519.Private_Key,
	dsa: mldsa.Private_Key,
}

SIGNING_DSA :: mldsa.Parameters.ML_DSA_65
DSA_PUBLIC_KEY_SIZE :: 1952 // mldsa.PUBLIC_KEY_SIZES[SIGNING_DSA]
DSA_SIGNATURE_SIZE  :: 3309 // mldsa.SIGNATURE_SIZES[SIGNING_DSA]

// The composite public key is ed25519.pub || ML-DSA-65.pub, and a composite
// signature is ed25519 sig || ML-DSA-65 sig.
SIGNING_PUBLIC_SIZE    :: ed25519.PUBLIC_KEY_SIZE + DSA_PUBLIC_KEY_SIZE // 1984
SIGNING_SIGNATURE_SIZE :: ed25519.SIGNATURE_SIZE + DSA_SIGNATURE_SIZE   // 3373

// Both kinds of key are made from a 32-byte seed. The seed is the ed25519
// private key, and the ML-DSA-65 seed is derived from it with HKDF-SHA512
// under a label for the key's purpose, so a publisher key and a server key
// never coincide, even if someone reuses a seed. Someone who breaks ed25519
// recovers its secret scalar, not this seed (that would take a SHA-512
// preimage), so the derived key stays secret.
SEED_SIZE :: ed25519.PRIVATE_KEY_SIZE

// Sets up both halves of `key` from a seed and the purpose label.
signing_key_from_seed :: proc(key: ^Signing_Key, seed: []u8, info: string) -> bool {
	if len(seed) != SEED_SIZE || !ed25519.private_key_set_bytes(&key.ed, seed) {
		return false
	}
	dsa_seed: [mldsa.PRIVATE_KEY_SEED_SIZE]u8
	defer crypto.zero_explicit(&dsa_seed, size_of(dsa_seed))
	hkdf.extract_and_expand(.SHA512, nil, seed, transmute([]u8)info, dsa_seed[:])
	return mldsa.private_key_set_bytes(&key.dsa, SIGNING_DSA, dsa_seed[:])
}

signing_key_clear :: proc(key: ^Signing_Key) {
	ed25519.private_key_clear(&key.ed)
	mldsa.private_key_clear(&key.dsa)
}

// Writes the composite public key.
signing_key_public_bytes :: proc(key: ^Signing_Key, dst: []u8) {
	ensure(len(dst) == SIGNING_PUBLIC_SIZE, "proto: invalid public key buffer")
	ed25519.private_key_public_bytes(&key.ed, dst[:ed25519.PUBLIC_KEY_SIZE])
	mldsa.private_key_public_bytes(&key.dsa, dst[ed25519.PUBLIC_KEY_SIZE:])
}

// Signs `msg` with both halves. `ctx` is the ML-DSA context string; ed25519
// has none, so the message itself must also say what it is for.
composite_sign :: proc(key: ^Signing_Key, ctx, msg, sig: []u8) -> bool {
	ensure(len(sig) == SIGNING_SIGNATURE_SIZE, "proto: invalid signature buffer")
	ed25519.sign(&key.ed, msg, sig[:ed25519.SIGNATURE_SIZE])
	return mldsa.sign(&key.dsa, ctx, msg, sig[ed25519.SIGNATURE_SIZE:])
}

// Checks both halves of a composite signature against a composite public key.
composite_verify :: proc(public, ctx, msg, sig: []u8) -> bool {
	if len(public) != SIGNING_PUBLIC_SIZE || len(sig) != SIGNING_SIGNATURE_SIZE {
		return false
	}
	ed_pub: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&ed_pub, public[:ed25519.PUBLIC_KEY_SIZE]) ||
	   !ed25519.verify(&ed_pub, msg, sig[:ed25519.SIGNATURE_SIZE]) {
		return false
	}
	dsa_pub: mldsa.Public_Key
	defer mldsa.public_key_clear(&dsa_pub)
	return(
		mldsa.public_key_set_bytes(&dsa_pub, SIGNING_DSA, public[ed25519.PUBLIC_KEY_SIZE:]) &&
		mldsa.verify(&dsa_pub, ctx, msg, sig[ed25519.SIGNATURE_SIZE:]) \
	)
}

// BLAKE2b-256 of `parts`, one after another.
@(private)
hash_parts :: proc(parts: ..[]u8) -> (k: Key) {
	ctx: blake2b.Context
	blake2b.init(&ctx, KEY_SIZE)
	for p in parts {
		blake2b.update(&ctx, p)
	}
	blake2b.final(&ctx, k[:])
	return
}

// A server's identifier, as addresses, DNS records and pins name it:
// BLAKE2b-256 over a label and the composite public key. The label names the
// algorithms, not the protocol version, so a later protocol version need not
// change ids.
SERVER_ID_LABEL :: "NB server id ed25519+ML-DSA-65\x00"

server_id :: proc(public: []u8) -> Key {
	return hash_parts(transmute([]u8)string(SERVER_ID_LABEL), public)
}

@(private)
SERVER_DSA_SEED_INFO :: "NB server ML-DSA-65 seed"

// A server's identity: its signing key, with the public key and id worked
// out once.
Server_Identity :: struct {
	key:    Signing_Key,
	public: [SIGNING_PUBLIC_SIZE]u8,
	id:     Key,
}

server_identity_from_seed :: proc(ident: ^Server_Identity, seed: []u8) -> bool {
	signing_key_from_seed(&ident.key, seed, SERVER_DSA_SEED_INFO) or_return
	signing_key_public_bytes(&ident.key, ident.public[:])
	ident.id = server_id(ident.public[:])
	return true
}

server_identity_clear :: proc(ident: ^Server_Identity) {
	signing_key_clear(&ident.key)
	ident^ = {}
}

// A server key file is one line: this tag, a space, and the seed as 64 hex
// digits. The tag keeps any other 32-byte secret from being read as a seed,
// above all the X25519 private key of a server from before NB/3, whose
// public key old pins and DNS records still name.
SERVER_KEY_TAG :: "nb-server-seed-v1"

Key_File_Error :: enum {
	None,
	Unreadable, // the file exists but cannot be read
	Untagged,   // bare hex, such as a key file from before NB/3
	Malformed,  // tagged, but not a valid seed
	Cannot_Create,
}

key_file_error_text :: proc(e: Key_File_Error) -> string {
	switch e {
	case .None:          return "ok"
	case .Unreadable:    return "cannot read it"
	case .Untagged:      return "it is not an NB/3 server key; key files from before NB/3 hold another kind of key, which must not be reused: give a new file name, or delete the old file"
	case .Malformed:     return "it is not a valid server key file"
	case .Cannot_Create: return "cannot create it"
	}
	return "unknown error"
}

// Loads a server's identity, creating the key file only if it does not
// exist. It is created exclusively, readable by the owner only, and never
// overwritten.
server_identity_load_or_create :: proc(path: string, ident: ^Server_Identity) -> (created: bool, err: Key_File_Error) {
	seed: [SEED_SIZE]u8
	defer crypto.zero_explicit(&seed, size_of(seed))
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr == nil {
		defer crypto.zero_explicit(raw_data(data), len(data))
		parse_server_key_file(string(data), seed[:]) or_return
		return false, nil if server_identity_from_seed(ident, seed[:]) else .Malformed
	} else if rerr != os.General_Error.Not_Exist {
		return false, .Unreadable
	}
	if !crypto.HAS_RAND_BYTES {
		return false, .Cannot_Create
	}
	crypto.rand_bytes(seed[:])
	if !server_identity_from_seed(ident, seed[:]) {
		return false, .Cannot_Create
	}
	text := make([]u8, len(SERVER_KEY_TAG) + 1 + 2 * SEED_SIZE + 1, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(text), len(text))
	copy(text, SERVER_KEY_TAG)
	text[len(SERVER_KEY_TAG)] = ' '
	hex_digits(seed[:], text[len(SERVER_KEY_TAG) + 1:])
	text[len(text) - 1] = '\n'
	if !create_private_file(path, text) {
		server_identity_clear(ident)
		return false, .Cannot_Create
	}
	return true, nil
}

@(private)
parse_server_key_file :: proc(text: string, seed: []u8) -> Key_File_Error {
	line := strings.trim_space(text)
	if !strings.has_prefix(line, SERVER_KEY_TAG) {
		bare_hex := len(line) > 0
		for c in transmute([]u8)line {
			switch c {
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
			case:
				bare_hex = false
			}
		}
		return .Untagged if bare_hex else .Malformed
	}
	rest := line[len(SERVER_KEY_TAG):]
	if len(rest) == 0 || (rest[0] != ' ' && rest[0] != '\t') {
		return .Malformed
	}
	digits := strings.trim_space(rest)
	if len(digits) != 2 * len(seed) {
		return .Malformed
	}
	decoded, derr := hex.decode(transmute([]u8)digits, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(decoded), len(decoded))
	if derr != nil || len(decoded) != len(seed) {
		return .Malformed
	}
	copy(seed, decoded)
	return nil
}
