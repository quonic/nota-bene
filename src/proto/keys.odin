// Package proto implements NB/3, the browser's network protocol: Noise
// sessions over TCP, request/response messages, page bundles, nb:// URLs and
// pinning of server ids and publishers. See docs/protocol.md.
package proto

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:path/filepath"
import "core:strings"

KEY_SIZE :: 32

// A 32-byte identifier: a server's id (see server_id), or a publisher's
// (see publisher_id).
Key :: [KEY_SIZE]u8

@(private)
B32 := "abcdefghijklmnopqrstuvwxyz234567"

// Lowercase RFC 4648 base32 without padding: 52 characters for a Key.
b32_encode :: proc(data: []u8, allocator := context.allocator) -> string {
	out := make([]u8, (len(data) * 8 + 4) / 5, allocator)
	acc, bits, n := u32(0), uint(0), 0
	for b in data {
		acc = acc << 8 | u32(b)
		bits += 8
		for bits >= 5 {
			bits -= 5
			out[n] = B32[(acc >> bits) & 31]
			n += 1
		}
	}
	if bits > 0 {
		out[n] = B32[(acc << (5 - bits)) & 31]
		n += 1
	}
	return string(out[:n])
}

// Decodes into `dst`, which must be exactly the decoded length. Case-insensitive.
b32_decode :: proc(s: string, dst: []u8) -> bool {
	if (len(s) * 5) / 8 != len(dst) || len(s) != (len(dst) * 8 + 4) / 5 {
		return false
	}
	acc, bits, n := u32(0), uint(0), 0
	for c in transmute([]u8)s {
		v: u32
		switch c {
		case 'a' ..= 'z':
			v = u32(c - 'a')
		case 'A' ..= 'Z':
			v = u32(c - 'A')
		case '2' ..= '7':
			v = u32(c - '2') + 26
		case:
			return false
		}
		acc = acc << 5 | v
		bits += 5
		if bits >= 8 {
			bits -= 8
			dst[n] = u8(acc >> bits)
			n += 1
		}
	}
	return n == len(dst) && acc & ((1 << bits) - 1) == 0 // no stray trailing bits
}

key_string :: proc(k: Key, allocator := context.allocator) -> string {
	k := k
	return b32_encode(k[:], allocator)
}

key_parse :: proc(s: string) -> (k: Key, ok: bool) {
	ok = b32_decode(s, k[:])
	return
}

// A short form for people to compare, `chars` characters of the base32 form
// in groups of four, e.g. "x7k2-q9fa-m3bd-p2zz" for the default 16 (80
// bits). The status bar shows 16 characters, first-pin messages
// FINGERPRINT_LONG (130 bits), and errors the whole key_string.
key_fingerprint :: proc(k: Key, allocator := context.allocator, chars := 16) -> string {
	full := key_string(k, context.temp_allocator)
	n := clamp(chars, 1, len(full))
	sb := strings.builder_make(allocator)
	for i := 0; i < n; i += 4 {
		if i > 0 {
			strings.write_byte(&sb, '-')
		}
		strings.write_string(&sb, full[i:min(i + 4, n)])
	}
	return strings.to_string(sb)
}

FINGERPRINT_LONG :: 26

// Reads a secret of exactly len(dst) bytes, stored as hex text. `exists` is
// false only when the file does not exist, which is when ok is true and the
// caller may create it. Any other read error fails (exists and !ok), so a
// key file that cannot be read right now is never replaced. The text is
// wiped from memory afterwards.
read_secret_file :: proc(path: string, dst: []u8) -> (exists: bool, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return err != os.General_Error.Not_Exist, err == os.General_Error.Not_Exist
	}
	defer crypto.zero_explicit(raw_data(data), len(data))
	decoded, derr := hex.decode(transmute([]u8)strings.trim_space(string(data)), context.temp_allocator)
	defer crypto.zero_explicit(raw_data(decoded), len(decoded))
	if derr != nil || len(decoded) != len(dst) {
		return true, false
	}
	copy(dst, decoded)
	return true, true
}

// Writes `src` as lowercase hex into `dst`, which holds 2 * len(src) bytes.
@(private)
hex_digits :: proc(src, dst: []u8) {
	digits := "0123456789abcdef"
	for b, i in src {
		dst[2 * i], dst[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
}

// Writes `secret` as hex text to a new file only the owner can read. Fails
// if the file already exists, so it never replaces a key.
create_secret_file :: proc(path: string, secret: []u8) -> bool {
	text := make([]u8, 2 * len(secret) + 1, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(text), len(text))
	hex_digits(secret, text)
	text[len(text) - 1] = '\n'
	return create_private_file(path, text)
}

// Writes a new file only the owner can read. Fails if the file already
// exists.
@(private)
create_private_file :: proc(path: string, contents: []u8) -> bool {
	f, err := os.open(path, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	if err != nil {
		return false
	}
	defer os.close(f)
	_, werr := os.write(f, contents)
	return werr == nil
}

// Writes a file only the owner can read, replacing what was there. Not for
// keys: see create_secret_file.
write_private_file :: proc(path, contents: string) -> bool {
	f, err := os.open(path, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if err != nil {
		return false
	}
	defer os.close(f)
	_, werr := os.write_string(f, contents)
	return werr == nil
}

// Where per-user browser state lives: $XDG_CONFIG_HOME/nota-bene,
// ~/.config/nota-bene, or %APPDATA%\nota-bene.
config_dir :: proc(allocator := context.allocator) -> string {
	base := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	when ODIN_OS == .Windows {
		if base == "" {
			base = os.get_env("APPDATA", context.temp_allocator)
		}
	}
	if base == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" {
			home = "."
		}
		base, _ = filepath.join({home, ".config"}, context.temp_allocator)
	}
	dir, _ := filepath.join({base, "nota-bene"}, allocator)
	return dir
}
