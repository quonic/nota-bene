package proto

import "core:os"
import "core:path/filepath"
import "core:strings"

// A pin file: one `host:port value` line per server, where the value is a
// Key in base32, as in ssh's known_hosts. The browser keeps server ids in
// `servers` and publishers in `publishers`. It only reads the `known_hosts`
// file of browsers from before NB/3, whose X25519 keys can never match an id
// (see the browser's first-visit message).
Pins :: struct {
	path:    string,
	header:  string, // the comment line written at the top
	entries: map[string]Key,
}

SERVERS_HEADER    :: "# Server ids pinned by Nota Bene: host:port id"
PUBLISHERS_HEADER :: "# Page publishers pinned by Nota Bene: host:port publisher"


pins_load :: proc(kh: ^Pins, path: string, header := "") {
	kh.path = strings.clone(path)
	kh.header = header
	kh.entries = make(map[string]Key)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if len(l) == 0 || l[0] == '#' {
			continue
		}
		fields := strings.fields(l, context.temp_allocator)
		if len(fields) != 2 {
			continue
		}
		if k, ok := key_parse(fields[1]); ok {
			kh.entries[strings.clone(fields[0])] = k
		}
	}
}

pins_save :: proc(kh: ^Pins) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	if kh.header != "" {
		strings.write_string(&sb, kh.header)
		strings.write_byte(&sb, '\n')
	}
	for host, k in kh.entries {
		strings.write_string(&sb, host)
		strings.write_byte(&sb, ' ')
		strings.write_string(&sb, key_string(k, context.temp_allocator))
		strings.write_byte(&sb, '\n')
	}
	os.make_directory_all(filepath.dir(kh.path))
	return write_private_file(kh.path, strings.to_string(sb))
}

pins_get :: proc(kh: ^Pins, host_port: string) -> (Key, bool) {
	return kh.entries[host_port]
}

pins_set :: proc(kh: ^Pins, host_port: string, k: Key) {
	if _, ok := kh.entries[host_port]; ok {
		kh.entries[host_port] = k
		return
	}
	kh.entries[strings.clone(host_port)] = k
}

// Some other server pinned to `k`, if any: the first in name order, so the
// answer does not depend on map order.
pins_find :: proc(kh: ^Pins, k: Key, except: string) -> (host_port: string, ok: bool) {
	for host, v in kh.entries {
		if v == k && host != except && (!ok || host < host_port) {
			host_port, ok = host, true
		}
	}
	return
}

// What a page's publisher means for the server it came from, given the
// publisher pinned for that server, if any.
Publisher_Check :: enum u8 {
	Unsigned_Ok, // not signed, and no publisher is pinned
	Matches,     // signed by the pinned publisher
	First,       // signed, and no publisher is pinned yet: pin it
	Other,       // signed by a publisher other than the pinned one: refuse
	Unsigned,    // not signed, but a publisher is pinned: refuse
}

// Checks a page against the publisher pinned for `host_port`. `publisher`
// is its publisher_id, when `signed`. Unsigned pages are refused once a
// publisher is pinned, or anyone on the path could strip the signature.
publisher_check :: proc(kh: ^Pins, host_port: string, signed: bool, publisher: Key) -> (check: Publisher_Check, pinned: Key) {
	has: bool
	pinned, has = pins_get(kh, host_port)
	switch {
	case !has:
		return .First if signed else .Unsigned_Ok, {}
	case !signed:
		return .Unsigned, pinned
	case publisher != pinned:
		return .Other, pinned
	}
	return .Matches, pinned
}

// Where an expected server id came from.
Key_Source :: enum u8 {
	None, // no id yet: DNS, then trust on first use
	URL, // the address names it
	Pinned, // pinned on an earlier visit
}

// The id a server must prove is its own, if one is already trusted. An id
// in the address wins over a pinned one. Ids from DNS rank below both: they
// are only looked up (by fetch and read) when this finds none.
pinned_key :: proc(u: URL, kh: ^Pins) -> (key: Maybe(Key), source: Key_Source) {
	if u.has_key {
		return u.key, .URL
	}
	if k, ok := pins_get(kh, host_port(u, context.temp_allocator)); ok {
		return k, .Pinned
	}
	return nil, .None
}

pins_destroy :: proc(kh: ^Pins) {
	for host in kh.entries {
		delete(host)
	}
	delete(kh.entries)
	delete(kh.path)
	kh^ = {}
}

// What a finished page load does with the pins, decided by page_pins.
Page_Pins :: struct {
	refuse:           Page_Refusal,
	pin_server:       bool, // pin the proven id for the server
	pin_publisher:    bool, // pin the page's publisher for the server
	pinned_server:    Key,  // the server's pin, for .Server_Changed
	pinned_publisher: Key,  // the publisher's pin, for .Other_Publisher and .Unsigned
	upgraded:         bool, // with pin_server: known_hosts pinned the server before NB/3
	same_publisher:   bool, // with pin_server: the page is signed by the publisher pinned for the server
}

Page_Refusal :: enum u8 {
	None,
	Server_Changed,  // another id was pinned for the server while the page loaded
	Other_Publisher, // signed by a publisher other than the pinned one
	Unsigned,        // not signed, but a publisher is pinned
}

// Decides what a page load that proved `id` does with the pins. `from` is
// where the expected id came from when the load started; the pins are read
// now, as another load may have changed them meanwhile. `signed` and
// `publisher` describe the page as it will be shown (for a 304, the cached
// copy).
//
// - An existing pin is never replaced, and nothing is pinned when DNS could
//   not be asked: the next visit should ask again.
// - A refused page pins nothing.
// - A publisher is pinned only from a server whose id is (or is now
//   becoming) the one pinned for its address, so following an address that
//   names some other id cannot leave a publisher pin behind.
page_pins :: proc(servers, publishers, legacy: ^Pins, host_port: string, from: Key_Source, id: Key, dns: DNS_Answer, signed: bool, publisher: Key) -> (p: Page_Pins) {
	old, pinned := pins_get(servers, host_port)
	if from != .Pinned {
		switch {
		case pinned && old != id && from == .None:
			return {refuse = .Server_Changed, pinned_server = old}
		case pinned:
			// The same id, or the address named its own.
		case dns == .Failed:
		case:
			p.pin_server = true
		}
	}
	trusted := p.pin_server || from == .Pinned || (pinned && old == id)
	check: Publisher_Check
	check, p.pinned_publisher = publisher_check(publishers, host_port, signed, publisher)
	switch check {
	case .Other:
		return {refuse = .Other_Publisher, pinned_publisher = p.pinned_publisher}
	case .Unsigned:
		return {refuse = .Unsigned, pinned_publisher = p.pinned_publisher}
	case .First:
		p.pin_publisher = trusted && dns != .Failed
	case .Matches:
		p.same_publisher = p.pin_server
	case .Unsigned_Ok:
	}
	if p.pin_server {
		_, p.upgraded = pins_get(legacy, host_port)
	}
	return
}

// Decides what a page's own request that proved `id` does with the server
// pins. `had_pin` is whether the request expected an id (from the address
// or a pin). Data is never signed, so there is no publisher to check.
data_pins :: proc(servers, legacy: ^Pins, host_port: string, had_pin: bool, id: Key, dns: DNS_Answer) -> (conflict, pin, upgraded: bool) {
	if had_pin {
		return
	}
	if old, pinned := pins_get(servers, host_port); pinned {
		return old != id, false, false
	}
	if dns == .Failed {
		return
	}
	_, upgraded = pins_get(legacy, host_port)
	return false, true, upgraded
}
