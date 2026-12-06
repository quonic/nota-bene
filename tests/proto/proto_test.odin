package proto_test

import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/ed25519"
import "core:crypto/mldsa"
import "core:crypto/mlkem"
import "core:crypto/noise"
import "core:encoding/cbor"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "../../src/proto"
import "../../src/server"

BUILD_DIR :: #config(BUILD_DIR, "build")

@(test)
test_base32 :: proc(t: ^testing.T) {
	data := [5]u8{0xDE, 0xAD, 0xBE, 0xEF, 0x01}
	s := proto.b32_encode(data[:], context.temp_allocator)
	testing.expect_value(t, s, "32w353yb")
	out: [5]u8
	testing.expect(t, proto.b32_decode(s, out[:]))
	testing.expect_value(t, out, data)
	testing.expect(t, proto.b32_decode("32W353YB", out[:]), "decoding is case-insensitive")
	testing.expect(t, !proto.b32_decode("32w353y1", out[:]), "'1' is not in the alphabet")
	testing.expect(t, !proto.b32_decode("32w353y", out[:]), "wrong length")
	four: [4]u8
	testing.expect(t, proto.b32_decode("32w353y", four[:]))
	testing.expect(t, !proto.b32_decode("32w353z", four[:]), "stray trailing bits")

	k: proto.Key
	for i in 0 ..< len(k) {
		k[i] = u8(i * 7)
	}
	ks := proto.key_string(k, context.temp_allocator)
	testing.expect_value(t, len(ks), 52)
	back, ok := proto.key_parse(ks)
	testing.expect(t, ok && back == k)
}

@(test)
test_parse_url :: proc(t: ^testing.T) {
	u, ok := proto.parse_url("nb://example.org/hello")
	testing.expect(t, ok)
	testing.expect_value(t, u.host, "example.org")
	testing.expect_value(t, u.port, proto.DEFAULT_PORT)
	testing.expect_value(t, u.path, "/hello")
	testing.expect(t, !u.has_key)

	u, ok = proto.parse_url("nb://localhost:9000")
	testing.expect(t, ok && u.port == 9000 && u.path == "/")
	u, ok = proto.parse_url("nb://[::1]:4041/x")
	testing.expect(t, ok && u.host == "::1" && u.port == 4041)
	testing.expect_value(t, proto.host_port(u, context.temp_allocator), "[::1]:4041")

	k: proto.Key
	k[0] = 1
	with_key := fmt.tprintf("nb://%s@host/p", proto.key_string(k, context.temp_allocator))
	u, ok = proto.parse_url(with_key)
	testing.expect(t, ok && u.has_key && u.key == k && u.host == "host")
	testing.expect_value(t, proto.url_string(u, context.temp_allocator), with_key)

	for bad in ([]string{"http://x/", "nb://", "nb://:4040/", "nb://host:0/", "nb://host:70000/", "nb://ho st/", "nb://bad@host/", "nb://[::1/"}) {
		_, bok := proto.parse_url(bad)
		testing.expectf(t, !bok, "%q should not parse", bad)
	}
}

@(test)
test_resolve_ref :: proc(t: ^testing.T) {
	base, _ := proto.parse_url("nb://site:5000/docs/guide/intro")
	Case :: struct {
		ref, want: string,
	}
	cases := []Case{
		{"next", "nb://site:5000/docs/guide/next"},
		{"../index", "nb://site:5000/docs/index"},
		{"/top", "nb://site:5000/top"},
		{"../../../../etc", "nb://site:5000/etc"},
		{"./a/./b//c", "nb://site:5000/docs/guide/a/b/c"},
		{"nb://other/x", "nb://other/x"},
	}
	for c in cases {
		got, ok := proto.resolve_ref(base, c.ref, context.temp_allocator)
		testing.expectf(t, ok && got == c.want, "resolve %q: got %q, want %q", c.ref, got, c.want)
	}
	_, ok := proto.resolve_ref(base, "https://example.org/", context.temp_allocator)
	testing.expect(t, !ok, "only nb:// links resolve")
}

@(test)
test_bundle_verification :: proc(t: ^testing.T) {
	code := []u8{1, 2, 3, 4}
	data, hash, ok := proto.bundle_encode(code, nil, nil, context.temp_allocator)
	testing.expect(t, ok)
	b, err := proto.bundle_decode(data)
	testing.expect_value(t, err, proto.Error.None)
	testing.expect_value(t, string(b.code), string(code))
	testing.expect_value(t, string(b.hash), string(hash[:]))
	proto.bundle_destroy(&b)

	// Flip one byte of the code inside the encoding: the hash no longer matches.
	tampered := make([]u8, len(data), context.temp_allocator)
	copy(tampered, data)
	for i in 0 ..< len(tampered) - 3 {
		if tampered[i] == 1 && tampered[i + 1] == 2 && tampered[i + 2] == 3 {
			tampered[i + 1] = 9
			break
		}
	}
	_, err = proto.bundle_decode(tampered)
	testing.expect_value(t, err, proto.Error.Bad_Bundle)

	// Signed bundles verify, and a changed signature byte does not. (The
	// hybrid details are in test_publisher_signatures.)
	signer := new_publisher(t, 1)
	defer free_publisher(signer)
	sdata, _, sok := proto.bundle_encode(code, nil, signer, context.temp_allocator)
	testing.expect(t, sok)
	sb, serr := proto.bundle_decode(sdata)
	testing.expect_value(t, serr, proto.Error.None)
	testing.expect_value(t, len(sb.publisher), proto.PUBLISHER_SIZE)
	proto.bundle_destroy(&sb)

	forged := make([]u8, len(sdata), context.temp_allocator)
	copy(forged, sdata)
	forged[len(forged) - 1] ~= 0xFF // last byte belongs to the signature
	_, ferr := proto.bundle_decode(forged)
	testing.expect_value(t, ferr, proto.Error.Bad_Bundle)

	_, gerr := proto.bundle_decode([]u8{0xFF, 0x00, 0x13})
	testing.expect_value(t, gerr, proto.Error.Bad_Bundle)

	// The hash covers the assets too.
	assets := make(map[string][]u8, context.temp_allocator)
	assets["a.txt"] = transmute([]u8)string("hello asset")
	adata, _, aok := proto.bundle_encode(code, assets, nil, context.temp_allocator)
	testing.expect(t, aok)
	ab, aerr := proto.bundle_decode(adata)
	testing.expect_value(t, aerr, proto.Error.None)
	testing.expect_value(t, string(ab.assets["a.txt"]), "hello asset")
	proto.bundle_destroy(&ab)
	atampered := make([]u8, len(adata), context.temp_allocator)
	copy(atampered, adata)
	for i in 0 ..< len(atampered) - 5 {
		if string(atampered[i:][:5]) == "hello" {
			atampered[i] = 'j'
			break
		}
	}
	_, aterr := proto.bundle_decode(atampered)
	testing.expect_value(t, aterr, proto.Error.Bad_Bundle)
}

// A publisher key from a fixed seed: every byte is `fill`. On the heap: the
// stdlib sizes an ML-DSA private key for its largest parameter set, about
// 32 KiB.
new_publisher :: proc(t: ^testing.T, fill: u8) -> ^proto.Publisher_Key {
	seed: [proto.PUBLISHER_SEED_SIZE]u8
	for &b in seed {
		b = fill
	}
	k := new(proto.Publisher_Key)
	testing.expect(t, proto.publisher_key_from_seed(k, seed[:]))
	return k
}

free_publisher :: proc(k: ^proto.Publisher_Key) {
	proto.publisher_key_clear(k)
	free(k)
}

// Re-encodes a decoded bundle after a test has changed its fields.
reencode :: proc(t: ^testing.T, b: proto.Bundle) -> []u8 {
	data, err := cbor.marshal(b, cbor.ENCODE_SMALL, context.temp_allocator, context.temp_allocator)
	testing.expect_value(t, err, nil)
	return data
}

// Decodes a bundle that must verify, with its buffers in the temp allocator.
decode_ok :: proc(t: ^testing.T, data: []u8) -> proto.Bundle {
	b, err := proto.bundle_decode(data, context.temp_allocator)
	testing.expect_value(t, err, proto.Error.None)
	return b
}

@(test)
test_rejected_bundle_is_empty :: proc(t: ^testing.T) {
	// A rejected bundle comes back empty, so a caller that destroys every
	// result (as nb does with fetch results) frees nothing twice. The
	// test runner's tracking allocator reports any bad free.
	signer := new_publisher(t, 1)
	defer free_publisher(signer)
	data, _, ok := proto.bundle_encode([]u8{1, 2, 3, 4}, nil, signer, context.temp_allocator)
	testing.expect(t, ok)
	bad_sig := make([]u8, len(data), context.temp_allocator)
	copy(bad_sig, data)
	bad_sig[len(bad_sig) - 1] ~= 1 // the ML-DSA signature's last byte
	bad_hash := make([]u8, len(data), context.temp_allocator)
	copy(bad_hash, data)
	for i in 0 ..< len(bad_hash) - 3 {
		if bad_hash[i] == 1 && bad_hash[i + 1] == 2 && bad_hash[i + 2] == 3 {
			bad_hash[i + 1] = 9 // the code, so the hash no longer matches
			break
		}
	}
	for bad, i in ([][]u8{bad_sig, bad_hash}) {
		b, err := proto.bundle_decode(bad)
		testing.expectf(t, err == .Bad_Bundle, "case %d: %v", i, err)
		testing.expectf(t, b.code == nil && b.hash == nil && b.publisher == nil && b.sig == nil && b.assets == nil, "case %d: a rejected bundle must be empty", i)
		proto.bundle_destroy(&b)
	}
}

@(test)
test_publisher_sizes :: proc(t: ^testing.T) {
	testing.expect_value(t, proto.DSA_PUBLIC_KEY_SIZE, mldsa.PUBLIC_KEY_SIZES[proto.PUBLISHER_DSA])
	testing.expect_value(t, proto.DSA_SIGNATURE_SIZE, mldsa.SIGNATURE_SIZES[proto.PUBLISHER_DSA])
}

@(test)
test_publisher_signatures :: proc(t: ^testing.T) {
	code := []u8{1, 2, 3, 4}
	a := new_publisher(t, 0xA)
	defer free_publisher(a)
	b := new_publisher(t, 0xB)
	defer free_publisher(b)

	adata, hash, aok := proto.bundle_encode(code, nil, a, context.temp_allocator)
	testing.expect(t, aok)
	bdata, _, bok := proto.bundle_encode(code, nil, b, context.temp_allocator)
	testing.expect(t, bok)
	ab := decode_ok(t, adata)
	bb := decode_ok(t, bdata)
	testing.expect_value(t, len(ab.publisher), proto.PUBLISHER_SIZE)
	testing.expect_value(t, len(ab.sig), proto.PUBLISHER_SIGNATURE_SIZE)
	ED_PK :: ed25519.PUBLIC_KEY_SIZE
	ED_SIG :: ed25519.SIGNATURE_SIZE

	// A changed byte in either half of the signature, or of the key, fails.
	for field in ([]string{"sig", "publisher"}) {
		split := ED_SIG if field == "sig" else ED_PK
		for i in ([]int{0, split - 1, split, split + 100}) {
			c := ab
			bytes := make([]u8, len(ab.sig if field == "sig" else ab.publisher), context.temp_allocator)
			copy(bytes, ab.sig if field == "sig" else ab.publisher)
			bytes[i] ~= 1
			if field == "sig" {
				c.sig = bytes
			} else {
				c.publisher = bytes
			}
			_, err := proto.bundle_decode(reencode(t, c), context.temp_allocator)
			testing.expectf(t, err == .Bad_Bundle, "flipped %s byte %d: %v", field, i, err)
		}
	}

	// Each half alone is refused: a key without a signature, an ed25519-only
	// key and signature, and the NB/1 form (ed25519 over "NB/1 bundle\0" ||
	// hash), which an attacker who can forge ed25519 could otherwise use to
	// drop the ML-DSA half.
	nb1_msg := transmute([]u8)fmt.tprintf("NB/1 bundle\x00%s", string(hash[:]))
	nb1_sig: [ED_SIG]u8
	ed25519.sign(&a.ed, nb1_msg, nb1_sig[:])
	halves := [][2][]u8{
		{ab.publisher, nil},
		{nil, ab.sig},
		{ab.publisher[:ED_PK], ab.sig[:ED_SIG]},
		{ab.publisher[ED_PK:], ab.sig[ED_SIG:]},
		{ab.publisher[:ED_PK], nb1_sig[:]},
	}
	for h, i in halves {
		c := ab
		c.publisher, c.sig = h[0], h[1]
		_, err := proto.bundle_decode(reencode(t, c), context.temp_allocator)
		testing.expectf(t, err == .Bad_Bundle, "case %d (%d-byte key, %d-byte signature): %v", i, len(h[0]), len(h[1]), err)
	}

	// Halves of two valid signatures cannot be paired up: each half signs
	// the whole composite key.
	mixed_pub := make([]u8, proto.PUBLISHER_SIZE, context.temp_allocator)
	mixed_sig := make([]u8, proto.PUBLISHER_SIGNATURE_SIZE, context.temp_allocator)
	copy(mixed_pub, ab.publisher[:ED_PK])
	copy(mixed_pub[ED_PK:], bb.publisher[ED_PK:])
	copy(mixed_sig, ab.sig[:ED_SIG])
	copy(mixed_sig[ED_SIG:], bb.sig[ED_SIG:])
	mixed := ab
	mixed.publisher, mixed.sig = mixed_pub, mixed_sig
	_, merr := proto.bundle_decode(reencode(t, mixed), context.temp_allocator)
	testing.expect_value(t, merr, proto.Error.Bad_Bundle)

	// Someone who can forge a's ed25519 signatures and has an ML-DSA key of
	// their own can sign validly, but the fingerprint covers both keys, so
	// the page does not show a's name.
	forger := new(proto.Publisher_Key)
	defer free_publisher(forger)
	forger.ed, forger.dsa = a.ed, b.dsa
	fdata, _, fok := proto.bundle_encode(code, nil, forger, context.temp_allocator)
	testing.expect(t, fok)
	fb := decode_ok(t, fdata)
	a_name := proto.publisher_fingerprint(ab.publisher, context.temp_allocator)
	testing.expect(t, proto.publisher_fingerprint(fb.publisher, context.temp_allocator) != a_name, "a borrowed ed25519 key must not keep the publisher's name")
	testing.expect(t, proto.publisher_fingerprint(bb.publisher, context.temp_allocator) != a_name)
}

@(test)
test_publisher_key_file :: proc(t: ^testing.T) {
	path := fmt.tprintf("%s/test_publisher.key", BUILD_DIR)
	os.remove(path)
	defer os.remove(path)

	// A key file is the 32-byte seed in hex, as before signatures were
	// hybrid; such a file keeps its ed25519 key.
	seed: [proto.PUBLISHER_SEED_SIZE]u8
	for &b, i in seed {
		b = u8(i)
	}
	testing.expect(t, proto.write_private_file(path, "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n"))
	k := new(proto.Publisher_Key)
	defer free_publisher(k)
	created, ok := proto.signing_key_load_or_create(path, k)
	testing.expect(t, ok && !created)
	old: ed25519.Private_Key
	testing.expect(t, ed25519.private_key_set_bytes(&old, seed[:]))
	old_pub, pub: [ed25519.PUBLIC_KEY_SIZE]u8
	ed25519.private_key_public_bytes(&old, old_pub[:])
	ed25519.private_key_public_bytes(&k.ed, pub[:])
	testing.expect(t, old_pub == pub, "an existing key file must keep its ed25519 key")

	// The ML-DSA half is derived the same way every time, so a publisher's
	// name never changes between versions. This pins the derivation.
	publisher: [proto.PUBLISHER_SIZE]u8
	proto.publisher_public_bytes(k, publisher[:])
	testing.expect_value(t, proto.publisher_fingerprint(publisher[:], context.temp_allocator), PINNED_PUBLISHER_FINGERPRINT)

	// A missing file is created, and loads back as the same key.
	os.remove(path)
	k2 := new(proto.Publisher_Key)
	defer free_publisher(k2)
	created, ok = proto.signing_key_load_or_create(path, k2)
	testing.expect(t, ok && created)
	text, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil && len(text) == 2 * proto.PUBLISHER_SEED_SIZE + 1)
	k3 := new(proto.Publisher_Key)
	defer free_publisher(k3)
	created, ok = proto.signing_key_load_or_create(path, k3)
	testing.expect(t, ok && !created)
	p2, p3: [proto.PUBLISHER_SIZE]u8
	proto.publisher_public_bytes(k2, p2[:])
	proto.publisher_public_bytes(k3, p3[:])
	testing.expect(t, p2 == p3, "a created key must load back unchanged")

	// Anything but a 32-byte seed is refused, and the file is left alone.
	k4 := new(proto.Publisher_Key)
	defer free_publisher(k4)
	for bad in ([]string{"0001\n", "", "not hex at all\n", strings.repeat("ab", 33, context.temp_allocator)}) {
		os.remove(path)
		testing.expect(t, proto.write_private_file(path, bad))
		created, ok = proto.signing_key_load_or_create(path, k4)
		testing.expectf(t, !ok && !created, "%q must be refused", bad)
		after, _ := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, string(after) == bad, "a refused key file must not be replaced (was %q)", bad)
	}
}

@(test)
test_unreadable_key_file_kept :: proc(t: ^testing.T) {
	// A key file that exists but cannot be read right now (here: write-only)
	// must fail to load, not be replaced by a new key. Both kinds of key.
	path := fmt.tprintf("%s/test_unreadable.key", BUILD_DIR)
	original := "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n"
	defer os.remove(path)
	for which in 0 ..< 2 {
		os.remove(path)
		testing.expect(t, proto.write_private_file(path, original))
		testing.expect_value(t, os.chmod(path, {.Write_User}), nil)
		if probe, perr := os.read_entire_file(path, context.temp_allocator); perr == nil {
			_ = probe
			log.warn("running as a user that can read a write-only file (root?): skipping")
			return
		}
		created, ok: bool
		if which == 0 {
			k := new(proto.Publisher_Key)
			created, ok = proto.signing_key_load_or_create(path, k)
			free_publisher(k)
		} else {
			k: ecdh.Private_Key
			created, ok = proto.static_key_load_or_create(path, &k)
		}
		testing.expectf(t, !ok && !created, "key %d: an unreadable key file must fail to load: created=%v ok=%v", which, created, ok)
		testing.expect_value(t, os.chmod(path, {.Read_User, .Write_User}), nil)
		after, _ := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, string(after) == original, "key %d: an unreadable key file must not be replaced", which)
	}
}

// A bundle signed by Python's cryptography (OpenSSL), not by this code:
// see testdata/make_signed_bundle.py.
SIGNED_BUNDLE :: #load("testdata/signed_bundle.cbor")

@(test)
test_signed_bundle_vector :: proc(t: ^testing.T) {
	b := decode_ok(t, SIGNED_BUNDLE)
	testing.expect_value(t, string(b.code), "\x01\x02\x03\x04")
	testing.expect_value(t, len(b.assets), 0)
	testing.expect_value(t, proto.publisher_fingerprint(b.publisher, context.temp_allocator), PINNED_PUBLISHER_FINGERPRINT)
	// The seed behind it is the one test_publisher_key_file pins.
	k := new_publisher_seed(t, 0)
	defer free_publisher(k)
	publisher: [proto.PUBLISHER_SIZE]u8
	proto.publisher_public_bytes(k, publisher[:])
	testing.expect(t, string(publisher[:]) == string(b.publisher), "the vector's key must be the one derived from seed 00..1f")
}

// A publisher key from the seed start, start+1, ... (mod 256).
new_publisher_seed :: proc(t: ^testing.T, start: u8) -> ^proto.Publisher_Key {
	seed: [proto.PUBLISHER_SEED_SIZE]u8
	for &b, i in seed {
		b = start + u8(i)
	}
	k := new(proto.Publisher_Key)
	testing.expect(t, proto.publisher_key_from_seed(k, seed[:]))
	return k
}

PINNED_PUBLISHER_FINGERPRINT :: "vqpo-h2bj-txrc-b246" // seed 00 01 .. 1f; checked against Python cryptography (OpenSSL)

// An in-memory byte pipe, so sessions can be tested (and tampered with)
// without sockets.
Pipe :: struct {
	mu:     sync.Mutex,
	cond:   sync.Cond,
	buf:    [dynamic]u8,
	closed: bool,
	flip:   int, // if set, the byte at offset flip-1 of everything written gets a bit flipped
	written: int,
}

pipe_conn :: proc(r, w: ^Pipe) -> proto.Conn {
	Ends :: struct {
		r, w: ^Pipe,
	}
	ends := new(Ends, context.temp_allocator)
	ends^ = {r, w}
	return proto.Conn {
		data = ends,
		read = proc(data: rawptr, buf: []u8) -> int {
			p := (^Ends)(data).r
			sync.mutex_lock(&p.mu)
			defer sync.mutex_unlock(&p.mu)
			for len(p.buf) == 0 && !p.closed {
				sync.cond_wait(&p.cond, &p.mu)
			}
			n := copy(buf, p.buf[:])
			remove_range(&p.buf, 0, n)
			return n
		},
		write = proc(data: rawptr, buf: []u8) -> bool {
			p := (^Ends)(data).w
			sync.mutex_lock(&p.mu)
			start := len(p.buf)
			append(&p.buf, ..buf)
			if p.flip > p.written && p.flip <= p.written + len(buf) {
				p.buf[start + p.flip - 1 - p.written] ~= 1
			}
			p.written += len(buf)
			sync.cond_broadcast(&p.cond)
			sync.mutex_unlock(&p.mu)
			return true
		},
	}
}

Server_Side :: struct {
	session: ^proto.Session,
	conn:    proto.Conn,
	key:     ^ecdh.Private_Key,
	err:     proto.Error,
	out:     ^Pipe,
}

pipe_close :: proc(p: ^Pipe) {
	sync.mutex_lock(&p.mu)
	p.closed = true
	sync.cond_broadcast(&p.cond)
	sync.mutex_unlock(&p.mu)
}

handshake_pair :: proc(t: ^testing.T, c2s, s2c: ^Pipe, key: ^ecdh.Private_Key, pinned: Maybe(proto.Key)) -> (client, srv: ^proto.Session, server_key: proto.Key, cerr, serr: proto.Error) {
	client = new(proto.Session)
	srv = new(proto.Session)
	side := Server_Side{session = srv, conn = pipe_conn(c2s, s2c), key = key, out = s2c}
	th := thread.create_and_start_with_poly_data(&side, proc(s: ^Server_Side) {
		s.err = proto.server_handshake(s.session, s.conn, s.key)
		if s.err != nil {
			pipe_close(s.out) // like a server closing the socket
		}
	})
	server_key, cerr = proto.client_handshake(client, pipe_conn(s2c, c2s), pinned)
	if cerr != nil {
		pipe_close(c2s) // unblock a server still waiting for a frame
	}
	thread.join(th)
	thread.destroy(th)
	return client, srv, server_key, cerr, side.err
}

@(test)
test_session :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))
	pub := proto.public_key_of(&key)

	c2s, s2c: Pipe
	defer delete(c2s.buf)
	defer delete(s2c.buf)
	client, srv, learned, cerr, serr := handshake_pair(t, &c2s, &s2c, &key, nil)
	defer free(client)
	defer free(srv)
	testing.expect_value(t, cerr, proto.Error.None)
	testing.expect_value(t, serr, proto.Error.None)
	testing.expect(t, learned == pub, "NX must reveal the server's key")

	// Messages flow both ways.
	testing.expect_value(t, proto.session_send(client, transmute([]u8)string("ping")), proto.Error.None)
	msg, err := proto.session_recv(srv)
	testing.expect(t, err == nil && string(msg) == "ping")
	testing.expect_value(t, proto.session_send(srv, transmute([]u8)string("pong")), proto.Error.None)
	msg, err = proto.session_recv(client)
	testing.expect(t, err == nil && string(msg) == "pong")

	// Rekeying at the interval keeps both directions in sync.
	client.sent = proto.REKEY_INTERVAL - 1
	srv.received = proto.REKEY_INTERVAL - 1
	for word in ([]string{"before", "after"}) {
		testing.expect_value(t, proto.session_send(client, transmute([]u8)word), proto.Error.None)
		msg, err = proto.session_recv(srv)
		testing.expectf(t, err == nil && string(msg) == word, "across rekey: %v %q", err, msg)
	}

	// A flipped bit in transit is detected.
	proto.session_send(client, transmute([]u8)string("secret"))
	c2s.buf[len(c2s.buf) - 1] ~= 1
	_, err = proto.session_recv(srv)
	testing.expect_value(t, err, proto.Error.Decrypt)
}

@(test)
test_pinned_key_mismatch :: proc(t: ^testing.T) {
	key, other: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))
	testing.expect(t, ecdh.private_key_generate(&other, .X25519))

	c2s, s2c: Pipe
	defer delete(c2s.buf)
	defer delete(s2c.buf)
	client, srv, _, cerr, _ := handshake_pair(t, &c2s, &s2c, &key, proto.public_key_of(&other))
	free(client)
	free(srv)
	testing.expect_value(t, cerr, proto.Error.Handshake)

	// The right pinned key uses NK and succeeds.
	c2s2, s2c2: Pipe
	defer delete(c2s2.buf)
	defer delete(s2c2.buf)
	client2, srv2, learned, cerr2, serr2 := handshake_pair(t, &c2s2, &s2c2, &key, proto.public_key_of(&key))
	free(client2)
	free(srv2)
	testing.expect_value(t, cerr2, proto.Error.None)
	testing.expect_value(t, serr2, proto.Error.None)
	testing.expect(t, learned == proto.public_key_of(&key))
}

@(test)
test_kem_sizes :: proc(t: ^testing.T) {
	testing.expect_value(t, proto.KEM_EK_SIZE, mlkem.ENCAPSULATION_KEY_SIZES[proto.KEM])
	testing.expect_value(t, proto.KEM_CT_SIZE, mlkem.CIPHERTEXT_SIZES[proto.KEM])
}

// Where message one's sealed ML-KEM key starts in its frame, after the
// 2-byte length, the mode byte and e.
MSG1_EK_OFFSET :: 2 + 1 + 32

@(test)
test_hybrid_tampering :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))

	for pinned in ([]Maybe(proto.Key){nil, proto.public_key_of(&key)}) {
		nk := pinned != nil
		// The ML-KEM key in message one is sealed, so a changed byte fails
		// the server's tag check and it hangs up. (A key re-sealed by an
		// attacker is test_hybrid_key_substitution.)
		for off in ([]int{0, proto.KEM_EK_SIZE / 2, proto.KEM_EK_SIZE - 1}) {
			c2s, s2c: Pipe
			c2s.flip = MSG1_EK_OFFSET + off + 1
			client, srv, _, cerr, serr := handshake_pair(t, &c2s, &s2c, &key, pinned)
			free(client)
			free(srv)
			delete(c2s.buf)
			delete(s2c.buf)
			testing.expectf(t, cerr == .Handshake && serr == .Handshake, "nk=%v, flipped ML-KEM key byte %d: %v %v", nk, off, cerr, serr)
		}

		// Message two is the length, the ML-KEM ciphertext, then the Noise
		// part: e, the sealed s (NX only) and the payload's tag. A changed
		// ciphertext gives the client a different secret, and a changed e,
		// s or tag breaks the Noise part, so all fail to decrypt.
		ct_start := 2 + 1
		e_start := 2 + proto.KEM_CT_SIZE + 1
		last := 2 + (proto.MSG2_SIZE_NK if nk else proto.MSG2_SIZE_NX)
		// The first byte of the sealed s in NX; NK has no s, so its e again.
		s_start := e_start if nk else e_start + 32
		for flip in ([]int{ct_start, ct_start + proto.KEM_CT_SIZE - 1, e_start, s_start, last}) {
			c2s, s2c: Pipe
			s2c.flip = flip
			client, srv, _, cerr, _ := handshake_pair(t, &c2s, &s2c, &key, pinned)
			free(client)
			free(srv)
			delete(c2s.buf)
			delete(s2c.buf)
			testing.expectf(t, cerr == .Handshake, "nk=%v, flipped message two byte %d: %v", nk, flip - 1, cerr)
		}
	}
}

// Seals a hand-made NB/2 message one with `payload` (normally an ML-KEM
// key), as anyone can: in NX the sealing key comes from e alone, and in NK
// also from the server's public key. `e` may be nil for a fresh one.
hand_message_one :: proc(t: ^testing.T, hs: ^noise.Handshake_State, pinned: Maybe(proto.Key), payload: []u8, e: ^ecdh.Private_Key = nil) -> []u8 {
	no_psk: [noise.PSK_SIZE]u8
	mode, protocol := proto.MODE_NX, proto.PROTOCOL_NX
	rs: ecdh.Public_Key
	rs_ptr: ^ecdh.Public_Key
	if k, ok := pinned.?; ok {
		mode, protocol = proto.MODE_NK, proto.PROTOCOL_NK
		testing.expect(t, ecdh.public_key_set_bytes(&rs, .X25519, k[:]))
		rs_ptr = &rs
	}
	prologue := [5]u8{'N', 'B', '/', '2', mode}
	testing.expect_value(t, noise.handshake_init(hs, true, prologue[:], nil, rs_ptr, protocol, no_psk[:], e), noise.Status.Ok)
	msg1, st := noise.handshake_write_message(hs, payload, allocator = context.temp_allocator)
	testing.expect_value(t, st, noise.Status.Handshake_Pending)
	first := make([]u8, len(msg1) + 1, context.temp_allocator)
	first[0] = mode
	copy(first[1:], msg1)
	return first
}

// Runs the real server on one first frame. Returns its result and the frame
// it answered with, if any.
serve_first_frame :: proc(t: ^testing.T, key: ^ecdh.Private_Key, first: []u8, reply: []u8) -> (proto.Error, []u8) {
	c2s, s2c: Pipe
	defer delete(c2s.buf)
	defer delete(s2c.buf)
	testing.expect_value(t, proto.write_frame(pipe_conn(&s2c, &c2s), first), proto.Error.None)
	pipe_close(&c2s) // a server that wants more than one frame sees the peer leave
	srv := new(proto.Session)
	defer free(srv)
	err := proto.server_handshake(srv, pipe_conn(&c2s, &s2c), key)
	if len(s2c.buf) == 0 {
		return err, nil
	}
	pipe_close(&s2c)
	msg2, ferr := proto.read_frame(pipe_conn(&s2c, &c2s), reply)
	testing.expect_value(t, ferr, proto.Error.None)
	return err, msg2
}

@(test)
test_hybrid_key_substitution :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))

	for pinned in ([]Maybe(proto.Key){nil, proto.public_key_of(&key)}) {
		nk := pinned != nil
		// The client and an attacker share e (the attacker saw it on the
		// wire) but have different ML-KEM keys. The attacker re-seals
		// message one around its own key, which the server accepts.
		e: ecdh.Private_Key
		testing.expect(t, ecdh.private_key_generate(&e, .X25519))
		client_dk, evil_dk: mlkem.Decapsulation_Key
		testing.expect(t, mlkem.decapsulation_key_generate(&client_dk, proto.KEM))
		testing.expect(t, mlkem.decapsulation_key_generate(&evil_dk, proto.KEM))
		client_ek, evil_ek: [proto.KEM_EK_SIZE]u8
		mlkem.decapsulation_key_encaps_bytes(&client_dk, client_ek[:])
		mlkem.decapsulation_key_encaps_bytes(&evil_dk, evil_ek[:])

		client, evil: noise.Handshake_State
		hand_message_one(t, &client, pinned, client_ek[:], &e)
		first := hand_message_one(t, &evil, pinned, evil_ek[:], &e)
		reply: [proto.MAX_FRAME]u8
		serr, msg2 := serve_first_frame(t, &key, first, reply[:])
		testing.expectf(t, serr == nil && msg2 != nil, "nk=%v: the server must accept a well-formed substitute: %v", nk, serr)
		if msg2 == nil {
			continue
		}

		// The attacker learns the server's ML-KEM secret...
		testing.expect(t, mlkem.decaps(&evil_dk, msg2[:proto.KEM_CT_SIZE], evil.psk[:]))
		_, est := noise.handshake_read_message(&evil, msg2[proto.KEM_CT_SIZE:], allocator = context.temp_allocator)
		testing.expectf(t, est == .Handshake_Complete, "nk=%v: the attacker's own state completes: %v", nk, est)

		// ...but even handed that exact secret, the client refuses message
		// two: its transcript holds its own ML-KEM key, not the attacker's.
		client.psk = evil.psk
		_, cst := noise.handshake_read_message(&client, msg2[proto.KEM_CT_SIZE:], allocator = context.temp_allocator)
		testing.expectf(t, cst != .Handshake_Complete && cst != .Ok, "nk=%v: a substituted key must not complete: %v", nk, cst)

		noise.handshake_reset(&client)
		noise.handshake_reset(&evil)
		mlkem.decapsulation_key_clear(&client_dk)
		mlkem.decapsulation_key_clear(&evil_dk)
	}
}

@(test)
test_server_rejects_bad_kem_key :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))

	// Correctly sealed message ones whose payload is not an ML-KEM-768 key.
	ff: [proto.KEM_EK_SIZE]u8
	for &b in ff {
		b = 0xFF // coefficients above the modulus: the wrong size is right, the key is not
	}
	long: [proto.KEM_EK_SIZE + 1]u8
	payloads := [][]u8{nil, long[:proto.KEM_EK_SIZE - 1], long[:], ff[:]}
	for pinned in ([]Maybe(proto.Key){nil, proto.public_key_of(&key)}) {
		for payload in payloads {
			hs: noise.Handshake_State
			first := hand_message_one(t, &hs, pinned, payload)
			noise.handshake_reset(&hs)
			reply: [proto.MAX_FRAME]u8
			serr, msg2 := serve_first_frame(t, &key, first, reply[:])
			testing.expectf(t, serr == .Handshake && msg2 == nil, "nk=%v, %d-byte payload: %v, answered %d bytes", pinned != nil, len(payload), serr, len(msg2))
		}
	}
}

Client_Side :: struct {
	session: ^proto.Session,
	conn:    proto.Conn,
	pinned:  Maybe(proto.Key),
	err:     proto.Error,
}

// How the hand-made server in fake_server_handshake behaves.
Fake :: enum {
	Honest,       // exactly as the protocol says
	Wrong_Secret, // a random pre-shared key instead of the ML-KEM secret
	Payload,      // an authenticated, but non-empty, payload in message two
	Short,        // only the ML-KEM ciphertext, no Noise part
}

// Plays the server by hand against the real client. Returns the client's
// result, and on success checks that the client's transport keys match the
// ones the hand-made side split.
fake_server_handshake :: proc(t: ^testing.T, key: ^ecdh.Private_Key, pinned: Maybe(proto.Key), how: Fake) -> proto.Error {
	c2s, s2c: Pipe
	defer delete(c2s.buf)
	defer delete(s2c.buf)
	client := new(proto.Session)
	defer free(client)
	side := Client_Side{session = client, conn = pipe_conn(&s2c, &c2s), pinned = pinned}
	th := thread.create_and_start_with_poly_data(&side, proc(c: ^Client_Side) {
		_, c.err = proto.client_handshake(c.session, c.conn, c.pinned)
	})
	defer thread.destroy(th) // joins
	conn := pipe_conn(&c2s, &s2c)

	buf: [proto.MAX_FRAME]u8
	first, ferr := proto.read_frame(conn, buf[:])
	if !testing.expect_value(t, ferr, proto.Error.None) {
		pipe_close(&s2c)
		thread.join(th)
		return .Closed
	}
	testing.expect_value(t, len(first), proto.MSG1_SIZE)
	nk := pinned != nil
	mode, protocol := proto.MODE_NX, proto.PROTOCOL_NX
	if nk {
		mode, protocol = proto.MODE_NK, proto.PROTOCOL_NK
	}
	testing.expect_value(t, first[0], mode)

	hs: noise.Handshake_State
	defer noise.handshake_reset(&hs)
	no_psk: [noise.PSK_SIZE]u8
	prologue := [5]u8{'N', 'B', '/', '2', first[0]}
	testing.expect_value(t, noise.handshake_init(&hs, false, prologue[:], key, nil, protocol, no_psk[:]), noise.Status.Ok)
	ek, _ := noise.handshake_read_message(&hs, first[1:], allocator = context.temp_allocator)
	testing.expect_value(t, len(ek), proto.KEM_EK_SIZE)

	ct: [proto.KEM_CT_SIZE]u8
	testing.expect(t, mlkem.encaps_ek_raw_bytes(proto.KEM, ek, hs.psk[:], ct[:]))
	if how == .Wrong_Secret {
		crypto.rand_bytes(hs.psk[:])
	}
	payload := transmute([]u8)string("x") if how == .Payload else nil
	msg2, _ := noise.handshake_write_message(&hs, payload, allocator = context.temp_allocator)
	if how == .Short {
		msg2 = nil
	}
	frame := make([]u8, proto.KEM_CT_SIZE + len(msg2), context.temp_allocator)
	copy(frame, ct[:])
	copy(frame[proto.KEM_CT_SIZE:], msg2)
	proto.write_frame(conn, frame)

	thread.join(th)
	if side.err != nil {
		return side.err
	}
	// The client's first transport message opens with the keys the
	// hand-made side split.
	cs: noise.Cipher_States
	defer noise.cipherstates_reset(&cs)
	testing.expect_value(t, noise.handshake_split(&hs, &cs), noise.Status.Ok)
	testing.expect_value(t, proto.session_send(client, transmute([]u8)string("hello")), proto.Error.None)
	sealed, _ := proto.read_frame(conn, buf[:])
	opened, ost := noise.open_message(&cs, nil, sealed, allocator = context.temp_allocator)
	testing.expect(t, ost == .Ok && string(opened) == "hello", "both sides must split the same transport keys")
	return nil
}

@(test)
test_hybrid_secret_is_mixed :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))
	for pinned in ([]Maybe(proto.Key){nil, proto.public_key_of(&key)}) {
		nk := pinned != nil
		// The hand-made server follows the construction exactly...
		testing.expectf(t, fake_server_handshake(t, &key, pinned, .Honest) == nil, "nk=%v: honest server", nk)
		// ...so a server that uses anything but the ML-KEM secret is
		// refused: X25519 alone cannot complete a handshake. This also
		// catches core:crypto/noise ever reading the psk before message two.
		testing.expectf(t, fake_server_handshake(t, &key, pinned, .Wrong_Secret) == .Handshake, "nk=%v: wrong secret", nk)
		// Message two must be exactly the protocol's size.
		testing.expectf(t, fake_server_handshake(t, &key, pinned, .Payload) == .Handshake, "nk=%v: non-empty payload", nk)
		testing.expectf(t, fake_server_handshake(t, &key, pinned, .Short) == .Handshake, "nk=%v: truncated message two", nk)
	}
}

@(test)
test_classic_client_refused :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))

	// An NB/1 client: plain NX with the same mode byte and no ML-KEM key.
	// The server expects a sealed payload, so the missing tag fails it.
	hs: noise.Handshake_State
	defer noise.handshake_reset(&hs)
	prologue := [5]u8{'N', 'B', '/', '1', proto.MODE_NX}
	testing.expect_value(t, noise.handshake_init(&hs, true, prologue[:], nil, nil, "Noise_NX_25519_ChaChaPoly_BLAKE2b"), noise.Status.Ok)
	msg1, _ := noise.handshake_write_message(&hs, nil, allocator = context.temp_allocator)
	first := make([]u8, len(msg1) + 1, context.temp_allocator)
	first[0] = proto.MODE_NX
	copy(first[1:], msg1)

	reply: [proto.MAX_FRAME]u8
	serr, msg2 := serve_first_frame(t, &key, first, reply[:])
	testing.expect_value(t, serr, proto.Error.Handshake)
	testing.expect(t, msg2 == nil, "the server must not answer a classic handshake")
}

@(test)
test_server_paths :: proc(t: ^testing.T) {
	testing.expect(t, server.valid_path("/"))
	testing.expect(t, server.valid_path("/hello"))
	testing.expect(t, server.valid_path("/docs/a-b_c.elf"))
	for bad in ([]string{"", "hello", "/../etc/passwd", "/a/../b", "/./a", "//a", "/a b", "/a\\b", "/a%2e"}) {
		testing.expectf(t, !server.valid_path(bad), "%q should be rejected", bad)
	}
}

// End to end over loopback TCP: nbd's server code and the browser's fetch.
@(test)
test_fetch :: proc(t: ^testing.T) {
	hello, rerr := os.read_entire_file(fmt.tprintf("%s/hello.elf", BUILD_DIR), context.temp_allocator)
	if !testing.expectf(t, rerr == nil, "build/hello.elf missing (run ./build.sh test): %v", rerr) {
		return
	}

	srv: server.Server
	srv.cfg.root = BUILD_DIR
	testing.expect(t, ecdh.private_key_generate(&srv.cfg.static_key, .X25519))
	seed: [proto.PUBLISHER_SEED_SIZE]u8
	crypto.rand_bytes(seed[:])
	testing.expect(t, proto.publisher_key_from_seed(&srv.cfg.signer, seed[:]))
	srv.cfg.sign = true
	if err := server.listen(&srv, {address = net.IP4_Loopback, port = 0}); !testing.expectf(t, err == nil, "listen: %v", err) {
		return
	}
	th := thread.create_and_start_with_poly_data(&srv, server.serve)
	defer {
		server.stop(&srv)
		thread.join(th)
		thread.destroy(th)
		server.destroy(&srv)
	}
	server_pub := proto.public_key_of(&srv.cfg.static_key)
	url := fmt.tprintf("nb://127.0.0.1:%d/hello", srv.endpoint.port)
	u, ok := proto.parse_url(url)
	testing.expect(t, ok)

	// First contact: NX, key learned.
	r := proto.fetch(u, nil, nil)
	testing.expectf(t, r.err == nil, "fetch: %s %s", proto.error_text(r.err), r.detail)
	testing.expect(t, r.server_key == server_pub)
	testing.expect_value(t, len(r.bundle.code), len(hello))
	testing.expect(t, string(r.bundle.code) == string(hello), "bundle code differs from the file")
	testing.expect_value(t, len(r.bundle.publisher), proto.PUBLISHER_SIZE)
	hash := make([]u8, len(r.bundle.hash), context.temp_allocator)
	copy(hash, r.bundle.hash)
	proto.fetch_result_destroy(&r)

	// Pinned key: NK. With the cached hash: 304.
	r = proto.fetch(u, server_pub, hash)
	testing.expectf(t, r.err == nil && r.not_modified, "revalidate: %v %v", r.err, r.not_modified)
	proto.fetch_result_destroy(&r)

	// Wrong pinned key.
	wrong := server_pub
	wrong[0] ~= 0x40
	r = proto.fetch(u, wrong, nil)
	testing.expect_value(t, r.err, proto.Error.Handshake)
	proto.fetch_result_destroy(&r)

	// Missing pages and paths escaping the root.
	for path in ([]string{"/missing", "/../hello"}) {
		mu := u
		mu.path = path
		r = proto.fetch(mu, server_pub, nil)
		testing.expectf(t, r.err == .Not_Found, "%s: %v", path, r.err)
		proto.fetch_result_destroy(&r)
	}

	// Nobody listening.
	closed := u
	closed.port = 1
	r = proto.fetch(closed, nil, nil)
	testing.expect_value(t, r.err, proto.Error.Connect)
	proto.fetch_result_destroy(&r)

	// Data: files as they are, named exactly.
	rd := proto.read(u, server_pub, 1 << 20) // "/hello" is a page path, not a file name
	testing.expect_value(t, rd.err, proto.Error.None)
	testing.expect_value(t, rd.status, proto.STATUS_NOT_FOUND)
	proto.read_result_destroy(&rd)
	du := u
	du.path = "/hello.elf"
	rd = proto.read(du, server_pub, 1 << 20)
	testing.expectf(t, rd.err == nil && rd.status == proto.STATUS_OK, "read: %v %d", rd.err, rd.status)
	testing.expect(t, string(rd.body) == string(hello), "read body differs from the file")
	proto.read_result_destroy(&rd)
	rd = proto.read(du, server_pub, len(hello) - 1)
	testing.expect_value(t, rd.err, proto.Error.Too_Large)
	proto.read_result_destroy(&rd)

	testing.expect(t, sync.atomic_load(&srv.requests) >= 4)
}

@(test)
test_address_key :: proc(t: ^testing.T) {
	v4 := server.address_key(net.IP4_Address{192, 0, 2, 7})
	mapped := server.address_key(net.IP6_Address{0, 0, 0, 0, 0, 0xFFFF, 0xC000, 0x0207})
	testing.expect(t, v4 == mapped, "an IPv4-mapped address counts as the IPv4 address")
	testing.expect(t, v4 != server.address_key(net.IP4_Address{192, 0, 2, 8}), "IPv4 addresses count one by one")
	a := server.address_key(net.IP6_Address{0x2001, 0xdb8, 1, 2, 0xaaaa, 0, 0, 1})
	b := server.address_key(net.IP6_Address{0x2001, 0xdb8, 1, 2, 0xbbbb, 1, 2, 3})
	c := server.address_key(net.IP6_Address{0x2001, 0xdb8, 1, 3, 0, 0, 0, 1})
	testing.expect(t, a == b, "IPv6 addresses in one /64 count together")
	testing.expect(t, a != c, "different /64s count apart")
	loop6 := server.address_key(net.IP6_Address{0, 0, 0, 0, 0, 0, 0, 1})
	testing.expect(t, loop6 != v4 && loop6 != server.address_key(net.IP4_Address{0, 0, 0, 1}), "IPv6 prefixes never share a key with IPv4")
}

// Starts `srv` on a loopback port; stop it with stop_test_server.
start_test_server :: proc(t: ^testing.T, srv: ^server.Server) -> ^thread.Thread {
	srv.cfg.root = BUILD_DIR
	testing.expect(t, ecdh.private_key_generate(&srv.cfg.static_key, .X25519))
	if err := server.listen(srv, {address = net.IP4_Loopback, port = 0}); !testing.expectf(t, err == nil, "listen: %v", err) {
		return nil
	}
	return thread.create_and_start_with_poly_data(srv, server.serve)
}

stop_test_server :: proc(srv: ^server.Server, th: ^thread.Thread) {
	if th == nil {
		return
	}
	server.stop(srv)
	thread.join(th)
	thread.destroy(th)
	server.destroy(srv)
}

// Whether the peer closes `sock` within `wait`.
closed_within :: proc(sock: net.TCP_Socket, wait: time.Duration) -> bool {
	net.set_option(sock, .Receive_Timeout, wait)
	buf: [64]u8
	n, err := net.recv_tcp(sock, buf[:])
	#partial switch err {
	case .None:
		return n == 0
	case .Timeout, .Would_Block:
		return false
	}
	return true
}

// Sends `data` one byte every `interval` (then nothing) until the server
// closes the connection or `limit` passes. Returns whether it closed, and
// how long that took.
drip_until_closed :: proc(sock: net.TCP_Socket, data: []u8, interval, limit: time.Duration) -> (closed: bool, took: time.Duration) {
	start := time.tick_now()
	for i := 0; time.tick_since(start) < limit; i += 1 {
		if i < len(data) {
			if _, err := net.send_tcp(sock, data[i:i + 1]); err != nil {
				return true, time.tick_since(start)
			}
		}
		if closed_within(sock, interval) {
			return true, time.tick_since(start)
		}
	}
	return false, time.tick_since(start)
}

@(test)
test_server_per_address_cap :: proc(t: ^testing.T) {
	srv: server.Server
	srv.cfg.max_per_address = 2
	th := start_test_server(t, &srv)
	defer stop_test_server(&srv, th)
	ep := net.Endpoint{net.IP4_Loopback, srv.endpoint.port}

	// Two connections from one address stay open (waiting for a
	// handshake); the third is closed at once.
	socks: [3]net.TCP_Socket
	for &s in socks {
		err: net.Network_Error
		s, err = net.dial_tcp(ep)
		testing.expect_value(t, err, nil)
	}
	testing.expect(t, !closed_within(socks[0], 300 * time.Millisecond), "the first connection must stay open")
	testing.expect(t, !closed_within(socks[1], 10 * time.Millisecond), "the second connection must stay open")
	testing.expect(t, closed_within(socks[2], 300 * time.Millisecond), "the third connection from one address must be refused")
	net.close(socks[2])

	// Closing one gives its slot back once the server notices.
	net.close(socks[0])
	reopened := false
	for _ in 0 ..< 20 {
		s, err := net.dial_tcp(ep)
		if err == nil && !closed_within(s, 100 * time.Millisecond) {
			reopened = true
		}
		net.close(s)
		if reopened {
			break
		}
	}
	testing.expect(t, reopened, "a closed connection's slot must come back")
	net.close(socks[1])
}

@(test)
test_server_handshake_deadline :: proc(t: ^testing.T) {
	srv: server.Server
	srv.cfg.handshake_timeout = 300 * time.Millisecond
	th := start_test_server(t, &srv)
	defer stop_test_server(&srv, th)

	// A client that trickles its first frame a byte at a time, well within
	// the per-read timeout, is still cut off at the handshake deadline.
	sock, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, srv.endpoint.port})
	testing.expect_value(t, err, nil)
	defer net.close(sock)
	frame: [2 + proto.MSG1_SIZE]u8
	frame[0], frame[1] = u8(proto.MSG1_SIZE >> 8), u8(proto.MSG1_SIZE & 0xFF)
	closed, took := drip_until_closed(sock, frame[:], 50 * time.Millisecond, 3 * time.Second)
	testing.expectf(t, closed && took < 2 * time.Second, "the server must close a trickled handshake at its deadline (closed=%v after %v)", closed, took)
}

@(test)
test_server_request_deadline :: proc(t: ^testing.T) {
	srv: server.Server
	srv.cfg.request_timeout = 300 * time.Millisecond
	th := start_test_server(t, &srv)
	defer stop_test_server(&srv, th)

	sock, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, srv.endpoint.port})
	testing.expect_value(t, err, nil)
	defer net.close(sock)
	s := new(proto.Session)
	defer free(s)
	_, herr := proto.client_handshake(s, proto.tcp_conn(sock), nil)
	testing.expect_value(t, herr, proto.Error.None)

	// Prompt requests are answered, each with a fresh deadline.
	for id in 1 ..= 3 {
		testing.expect_value(t, proto.send_cbor(s, proto.Request{id = u64(id), op = proto.OP_READ, path = "/no-such-file"}), proto.Error.None)
		head: proto.Response_Head
		testing.expect_value(t, proto.recv_cbor(s, &head, context.temp_allocator), proto.Error.None)
		testing.expect_value(t, head.status, proto.STATUS_NOT_FOUND)
		time.sleep(150 * time.Millisecond) // half the deadline, between requests
	}

	// A request trickled a byte at a time is cut off at the deadline.
	frame := [?]u8{0x01, 0x00, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	closed, took := drip_until_closed(sock, frame[:], 50 * time.Millisecond, 3 * time.Second)
	testing.expectf(t, closed && took < 2 * time.Second, "the server must close a trickled request at its deadline (closed=%v after %v)", closed, took)
}

// Files on the exclusion list (nbd's own keys) are never served, by either op.
@(test)
test_server_exclude :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/test_exclude", BUILD_DIR)
	os.make_directory_all(dir)
	secret := fmt.tprintf("%s/server.key", dir)
	testing.expect(t, os.write_entire_file(secret, transmute([]u8)string("private")) == nil)
	public := fmt.tprintf("%s/data.txt", dir)
	testing.expect(t, os.write_entire_file(public, transmute([]u8)string("public")) == nil)
	defer os.remove_all(dir)

	abs, aerr := os.get_absolute_path(secret, context.temp_allocator)
	testing.expect(t, aerr == nil)
	srv: server.Server
	srv.cfg.root = dir
	srv.cfg.exclude = []string{abs}
	testing.expect(t, ecdh.private_key_generate(&srv.cfg.static_key, .X25519))
	if err := server.listen(&srv, {address = net.IP4_Loopback, port = 0}); !testing.expectf(t, err == nil, "listen: %v", err) {
		return
	}
	th := thread.create_and_start_with_poly_data(&srv, server.serve)
	defer {
		server.stop(&srv)
		thread.join(th)
		thread.destroy(th)
		server.destroy(&srv)
	}
	pub := proto.public_key_of(&srv.cfg.static_key)
	u, _ := proto.parse_url(fmt.tprintf("nb://127.0.0.1:%d/server.key", srv.endpoint.port))

	r := proto.fetch(u, pub, nil)
	testing.expect_value(t, r.err, proto.Error.Not_Found)
	proto.fetch_result_destroy(&r)
	rd := proto.read(u, pub, 1 << 20)
	testing.expect_value(t, rd.status, proto.STATUS_NOT_FOUND)
	testing.expect(t, string(rd.body) != "private")
	proto.read_result_destroy(&rd)

	u.path = "/data.txt"
	rd = proto.read(u, pub, 1 << 20)
	testing.expect_value(t, rd.status, proto.STATUS_OK)
	testing.expect_value(t, string(rd.body), "public")
	proto.read_result_destroy(&rd)
}

@(test)
test_fetch_allows :: proc(t: ^testing.T) {
	k1, k2: proto.Key
	k1[0], k2[0] = 1, 2
	keyed := fmt.tprintf("nb://%s@site", proto.key_string(k1, context.temp_allocator))
	other := fmt.tprintf("nb://%s@site/x", proto.key_string(k2, context.temp_allocator))
	Case :: struct {
		entry, target: string,
		ok:            bool,
		pinned:        bool,
	}
	cases := []Case{
		{"nb://site", "nb://site/anything", true, false},
		{"nb://site", "nb://SITE:4040/", true, false},
		{"nb://site", "nb://site:4041/", false, false},
		{"nb://site", "nb://elsewhere/", false, false},
		{"nb://site/api", "nb://site/api", true, false},
		{"nb://site/api/", "nb://site/api/v1/x", true, false},
		{"nb://site/api", "nb://site/apix", false, false},
		{"nb://site/api", "nb://site/", false, false},
		{keyed, "nb://site/x", true, true},
		{keyed, other, false, false},
		{"nb://site", other, true, true},
	}
	for c in cases {
		e, eok := proto.parse_url(c.entry)
		g, gok := proto.parse_url(c.target)
		testing.expect(t, eok && gok)
		pinned, ok := proto.fetch_allows(e, g)
		testing.expectf(t, ok == c.ok, "%s admits %s: got %v", c.entry, c.target, ok)
		testing.expectf(t, (pinned != nil) == c.pinned, "%s, %s: pinned %v", c.entry, c.target, pinned)
	}
}

@(test)
test_known_hosts :: proc(t: ^testing.T) {
	path := fmt.tprintf("%s/test_known_hosts", BUILD_DIR)
	os.remove(path)
	defer os.remove(path)

	kh: proto.Known_Hosts
	proto.known_hosts_load(&kh, path)
	k: proto.Key
	k[3] = 7
	proto.known_hosts_set(&kh, "example.org:4040", k)
	testing.expect(t, proto.known_hosts_save(&kh))
	proto.known_hosts_destroy(&kh)

	again: proto.Known_Hosts
	proto.known_hosts_load(&again, path)
	defer proto.known_hosts_destroy(&again)
	got, ok := proto.known_hosts_get(&again, "example.org:4040")
	testing.expect(t, ok && got == k)
	_, missing := proto.known_hosts_get(&again, "other:4040")
	testing.expect(t, !missing)
}

// Starts a server on a loopback port, for the tests below.
@(private)
start_server :: proc(t: ^testing.T, srv: ^server.Server, root: string) -> (th: ^thread.Thread, ok: bool) {
	srv.cfg.root = root
	testing.expect(t, ecdh.private_key_generate(&srv.cfg.static_key, .X25519))
	if err := server.listen(srv, {address = net.IP4_Loopback, port = 0}); !testing.expectf(t, err == nil, "listen: %v", err) {
		return nil, false
	}
	return thread.create_and_start_with_poly_data(srv, server.serve), true
}

@(private)
stop_server :: proc(srv: ^server.Server, th: ^thread.Thread) {
	server.stop(srv)
	thread.join(th)
	thread.destroy(th)
	server.destroy(srv)
}

// Requests through a pool share connections.
@(test)
test_pool :: proc(t: ^testing.T) {
	srv: server.Server
	th, started := start_server(t, &srv, BUILD_DIR)
	if !started {
		return
	}
	defer stop_server(&srv, th)
	pub := proto.public_key_of(&srv.cfg.static_key)
	u, _ := proto.parse_url(fmt.tprintf("nb://127.0.0.1:%d/hello.elf", srv.endpoint.port))

	pool := proto.pool_create()
	defer proto.pool_close(pool)
	for _ in 0 ..< 3 {
		rd := proto.read(u, pub, 1 << 20, pool)
		testing.expectf(t, rd.err == nil && rd.status == proto.STATUS_OK, "read: %v %d", rd.err, rd.status)
		proto.read_result_destroy(&rd)
	}
	r := proto.fetch(u, nil, nil, pool) // unpinned: any connection to the address will do
	testing.expectf(t, r.err == nil, "fetch: %s %s", proto.error_text(r.err), r.detail)
	testing.expect(t, r.server_key == pub)
	proto.fetch_result_destroy(&r)
	missing := u
	missing.path = "/missing.txt"
	rd := proto.read(missing, pub, 1 << 20, pool) // a 404 leaves the connection usable
	testing.expect_value(t, rd.status, proto.STATUS_NOT_FOUND)
	proto.read_result_destroy(&rd)
	testing.expect_value(t, proto.pool_dials(pool), 1)
	testing.expect_value(t, proto.pool_idle(pool), 1)
	testing.expect_value(t, sync.atomic_load(&srv.requests), 5)

	// A different pinned key never gets the connection authenticated with this one.
	wrong := pub
	wrong[0] ~= 0x40
	rd = proto.read(u, wrong, 1 << 20, pool)
	testing.expect_value(t, rd.err, proto.Error.Handshake)
	proto.read_result_destroy(&rd)
	testing.expect_value(t, proto.pool_dials(pool), 2)
	testing.expect_value(t, proto.pool_idle(pool), 1)

	// A body left unread takes its connection with it.
	rd = proto.read(u, pub, 10, pool)
	testing.expect_value(t, rd.err, proto.Error.Too_Large)
	proto.read_result_destroy(&rd)
	testing.expect_value(t, proto.pool_idle(pool), 0)
}

// A pooled connection the server has closed is replaced, once, without the
// caller noticing.
@(test)
test_pool_stale :: proc(t: ^testing.T) {
	srv: server.Server
	srv.cfg.max_requests = 1
	th, started := start_server(t, &srv, BUILD_DIR)
	if !started {
		return
	}
	defer stop_server(&srv, th)
	pub := proto.public_key_of(&srv.cfg.static_key)
	u, _ := proto.parse_url(fmt.tprintf("nb://127.0.0.1:%d/hello.elf", srv.endpoint.port))

	pool := proto.pool_create()
	defer proto.pool_close(pool)
	for i in 0 ..< 3 {
		rd := proto.read(u, pub, 1 << 20, pool)
		testing.expectf(t, rd.err == nil && rd.status == proto.STATUS_OK, "read %d: %v %d", i, rd.err, rd.status)
		proto.read_result_destroy(&rd)
	}
	testing.expect_value(t, proto.pool_dials(pool), 3)
}

// Files in name.assets/ travel in the bundle of name.elf.
@(test)
test_bundle_assets :: proc(t: ^testing.T) {
	hello, rerr := os.read_entire_file(fmt.tprintf("%s/hello.elf", BUILD_DIR), context.temp_allocator)
	if !testing.expectf(t, rerr == nil, "build/hello.elf missing (run ./build.sh test): %v", rerr) {
		return
	}
	dir := fmt.tprintf("%s/test_assets", BUILD_DIR)
	os.make_directory_all(fmt.tprintf("%s/page.assets/sub", dir))
	defer os.remove_all(dir)
	write :: proc(t: ^testing.T, path, text: string) {
		testing.expectf(t, os.write_entire_file(path, transmute([]u8)text) == nil, "write %s", path)
	}
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/page.elf", dir), hello) == nil)
	write(t, fmt.tprintf("%s/page.assets/a.txt", dir), "first")
	write(t, fmt.tprintf("%s/page.assets/sub/b.txt", dir), "second")
	write(t, fmt.tprintf("%s/page.assets/bad name.txt", dir), "no request could name this")
	write(t, fmt.tprintf("%s/page.assets/.hidden", dir), "editor droppings")

	srv: server.Server
	th, started := start_server(t, &srv, dir)
	if !started {
		return
	}
	defer stop_server(&srv, th)
	pub := proto.public_key_of(&srv.cfg.static_key)
	u, _ := proto.parse_url(fmt.tprintf("nb://127.0.0.1:%d/page", srv.endpoint.port))

	r := proto.fetch(u, pub, nil)
	testing.expectf(t, r.err == nil, "fetch: %s %s", proto.error_text(r.err), r.detail)
	testing.expect_value(t, len(r.bundle.assets), 2)
	testing.expect_value(t, string(r.bundle.assets["a.txt"]), "first")
	testing.expect_value(t, string(r.bundle.assets["sub/b.txt"]), "second")
	hash := make([]u8, len(r.bundle.hash), context.temp_allocator)
	copy(hash, r.bundle.hash)
	proto.fetch_result_destroy(&r)

	r = proto.fetch(u, pub, hash)
	testing.expect(t, r.err == nil && r.not_modified, "unchanged: 304")
	proto.fetch_result_destroy(&r)

	// Changing an asset changes the bundle.
	write(t, fmt.tprintf("%s/page.assets/a.txt", dir), "changed!")
	r = proto.fetch(u, pub, hash)
	testing.expectf(t, r.err == nil && !r.not_modified, "after an edit: %v %v", r.err, r.not_modified)
	testing.expect_value(t, string(r.bundle.assets["a.txt"]), "changed!")
	proto.fetch_result_destroy(&r)
}
