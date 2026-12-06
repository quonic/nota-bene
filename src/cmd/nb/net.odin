package main

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import "../../abi"
import "../../host"
import "../../proto"

// A fetch running on its own thread so the window stays responsive.
Fetch_Job :: struct {
	location:     string, // owned; `url` points into it
	url:          proto.URL,
	pinned:       Maybe(proto.Key),
	pinned_from:  proto.Key_Source,
	have:         []u8, // owned
	pool:         ^proto.Pool, // a reference held for the thread
	push_history: bool,
	result:       proto.Fetch_Result,
	done:         bool, // atomic
	thread:       ^thread.Thread,
}

// The last bundle fetched for a location, revalidated with its hash.
Cached_Page :: struct {
	hash:      []u8,
	code:      []u8,
	assets:    map[string][]u8,
	publisher: proto.Key, // its publisher_id, when signed
	signed:    bool,
}

@(private)
cached_page_destroy :: proc(c: ^Cached_Page) {
	delete(c.hash)
	delete(c.code)
	for name, data in c.assets {
		delete(name)
		delete(data)
	}
	delete(c.assets)
	c^ = {}
}

@(private)
cache_key :: proc(u: proto.URL) -> string {
	return fmt.tprintf("%s%s", proto.host_port(u, context.temp_allocator), u.path)
}

fetch_job_destroy :: proc(job: ^Fetch_Job) {
	proto.fetch_result_destroy(&job.result)
	delete(job.location)
	delete(job.have)
	free(job)
}

// The note for the first NB/3 visit to a server pinned before NB/3.
@(private)
upgrade_note :: proc(server: string) -> string {
	return fmt.tprintf("%s's identity changed with the NB/3 upgrade (nothing links its old key to the new id), and its site storage starts fresh", server)
}

start_fetch :: proc(b: ^Browser, location: string, push_history: bool) {
	if b.job != nil {
		set_message(b, "still loading %s", b.job.location)
		return
	}
	job := new(Fetch_Job)
	job.location = strings.clone(location)
	u, ok := proto.parse_url(job.location)
	if !ok {
		begin_page(b, location, push_history)
		set_error(b, "%s is not a valid nb:// address", location)
		delete(job.location)
		free(job)
		return
	}
	job.url = u
	job.push_history = push_history
	host := proto.host_port(u, context.temp_allocator)
	// Without a pinned id the fetch thread asks DNS (through the pool).
	job.pinned, job.pinned_from = proto.pinned_key(u, &b.servers)
	if c, found := b.cache[cache_key(u)]; found {
		// A copy: another tab's load may replace the cached page meanwhile.
		job.have = slice.clone(c.hash)
	}
	job.pool = b.pool
	proto.pool_retain(job.pool)
	b.job = job
	set_message(b, "connecting to %s…", host)
	job.thread = thread.create_and_start_with_poly_data(job, proc(job: ^Fetch_Job) {
		job.result = proto.fetch(job.url, job.pinned, job.have, job.pool)
		proto.pool_release(job.pool)
		sync.atomic_store(&job.done, true)
	})
}

// Why a server's id was not accepted, for a page load (`page`) or, briefly,
// for a page's own request.
@(private)
id_error_text :: proc(b: ^Browser, server: string, u: proto.URL, err: proto.Error, dns: proto.DNS_Answer, pinned: Maybe(proto.Key), from: proto.Key_Source, offered: proto.Key, page: bool) -> (text: string, ok: bool) {
	mismatch := err == .Key_Mismatch
	switch {
	case dns == .Keys && mismatch:
		if !page {
			return fmt.tprintf("%s's id is not one published for it in DNS; the page's request failed", server), true
		}
		return fmt.tprintf("%s offered the id %s, which is not one published for it in DNS (%s), so the page was not loaded. The record may be out of date, or someone may be intercepting the connection. The browser keeps the record for 10 minutes, so a record that was just fixed takes effect after that or after a restart.", server, proto.key_string(offered, context.temp_allocator), proto.dns_record_name(u.host, u.port, context.temp_allocator)), true
	case mismatch && from == .Pinned:
		if !page {
			return fmt.tprintf("%s's id is not the one pinned for it; the page's request failed", server), true
		}
		return fmt.tprintf("%s offered the id %s, but the id %s is pinned for it from your first visit, so the page was not loaded. The server's key may have changed, or someone may be intercepting the connection. If the change is expected, remove the %s line from %s.", server, proto.key_string(offered, context.temp_allocator), proto.key_string(pinned.? or_else {}, context.temp_allocator), server, b.servers.path), true
	case mismatch && from == .URL:
		if !page {
			return fmt.tprintf("%s's id is not the one the page expects; the page's request failed", server), true
		}
		return fmt.tprintf("%s offered the id %s, not the id %s given in the address, so the page was not loaded. Someone may be intercepting the connection, or the address is out of date: addresses made before NB/3 name an older kind of key.", server, proto.key_string(offered, context.temp_allocator), proto.key_string(pinned.? or_else {}, context.temp_allocator)), true
	}
	return "", false
}

// Finishes a completed fetch: checks the server's id and the page's
// publisher against their pins, pins them on first use, updates the cache,
// and starts the page.
poll_fetch :: proc(b: ^Browser) {
	job := b.job
	if job == nil || !sync.atomic_load(&job.done) {
		return
	}
	thread.join(job.thread)
	thread.destroy(job.thread)
	b.job = nil
	defer fetch_job_destroy(job)
	delete(b.message)
	b.message = ""

	r := &job.result
	u := job.url
	server := proto.host_port(u, context.temp_allocator)
	if r.err != nil {
		begin_page(b, job.location, job.push_history)
		if text, ok := id_error_text(b, server, u, r.err, r.dns, job.pinned, job.pinned_from, r.server_key, true); ok {
			set_error(b, "%s", text)
		} else if r.detail != "" {
			set_error(b, "Cannot load %s: %s (%s)", job.location, proto.error_text(r.err), r.detail)
		} else {
			set_error(b, "Cannot load %s: %s", job.location, proto.error_text(r.err))
		}
		return
	}

	// The publisher of the page as it will be shown: the new bundle's, or
	// the cached copy's for a 304.
	key := cache_key(u)
	signed := false
	publisher: proto.Key
	if !r.not_modified {
		if len(r.bundle.publisher) > 0 { // bundle_decode checked its size and signature
			signed, publisher = true, proto.publisher_id(r.bundle.publisher)
		}
	} else if c, found := b.cache[key]; found {
		signed, publisher = c.signed, c.publisher
	} else {
		begin_page(b, job.location, job.push_history)
		set_error(b, "the server said the cached copy of %s is current, but there is none", job.location)
		return
	}

	// Trust on first use for the server's id and the page's publisher (see
	// proto.page_pins). A refused page changes neither the pins nor the cache.
	pins := proto.page_pins(&b.servers, &b.publishers, &b.legacy_hosts, server, job.pinned_from, r.server_key, r.dns, signed, publisher)
	switch pins.refuse {
	case .None:
	case .Server_Changed:
		begin_page(b, job.location, job.push_history)
		set_error(b, "%s proved the id %s, but the id %s was pinned for it while this page loaded. The server's key may have changed, or someone may be intercepting the connection. If the change is expected, remove the %s line from %s.", server, proto.key_string(r.server_key, context.temp_allocator), proto.key_string(pins.pinned_server, context.temp_allocator), server, b.servers.path)
		return
	case .Other_Publisher:
		begin_page(b, job.location, job.push_history)
		set_error(b, "%s served a page signed by the publisher %s, but the publisher %s is pinned for it, so the page was not loaded. The publisher's key may have changed, or someone may have replaced the page. If the change is expected, remove the %s line from %s.", server, proto.key_string(publisher, context.temp_allocator), proto.key_string(pins.pinned_publisher, context.temp_allocator), server, b.publishers.path)
		return
	case .Unsigned:
		begin_page(b, job.location, job.push_history)
		set_error(b, "%s served an unsigned page, but the publisher %s is pinned for it, so the page was not loaded. Someone may have replaced the page or removed its signature, or the server no longer signs its pages. If the change is expected, remove the %s line from %s.", server, proto.key_string(pins.pinned_publisher, context.temp_allocator), server, b.publishers.path)
		return
	}

	notes := make([dynamic]string, context.temp_allocator)
	if pins.pin_server {
		pin_key(b, server, r.server_key)
		fingerprint := proto.key_fingerprint(r.server_key, context.temp_allocator, proto.FINGERPRINT_LONG)
		switch {
		case job.pinned_from == .None && r.dns == .Keys:
			append(&notes, fmt.tprintf("first visit to %s: its id %s matches its DNS record; pinned it", server, fingerprint))
		case job.pinned_from == .None:
			append(&notes, fmt.tprintf("first visit to %s: pinned its id %s", server, fingerprint))
		}
		if pins.upgraded {
			append(&notes, upgrade_note(server))
		}
		if pins.same_publisher {
			append(&notes, fmt.tprintf("%s's pages are still signed by the publisher pinned for it", server))
		}
	} else if job.pinned_from == .None && r.dns == .Failed {
		append(&notes, fmt.tprintf("could not look up %s's id in DNS: loaded it without pinning its id %s", server, proto.key_fingerprint(r.server_key, context.temp_allocator, proto.FINGERPRINT_LONG)))
	}
	if pins.pin_publisher {
		pin_publisher_key(b, server, publisher)
		fingerprint := proto.key_fingerprint(publisher, context.temp_allocator, proto.FINGERPRINT_LONG)
		if other, found := proto.pins_find(&b.publishers, publisher, server); found {
			append(&notes, fmt.tprintf("signed by the publisher of %s (%s); pinned it for %s", other, fingerprint, server))
		} else {
			append(&notes, fmt.tprintf("first signed page from %s: pinned its publisher %s", server, fingerprint))
		}
	}
	if len(notes) > 0 {
		set_message(b, "%s", strings.join(notes[:], "; ", context.temp_allocator))
	}

	if !r.not_modified {
		if old, found := &b.cache[key]; found {
			cached_page_destroy(old)
		} else {
			key = strings.clone(key)
		}
		// Take ownership of the bundle's buffers.
		b.cache[key] = {hash = r.bundle.hash, code = r.bundle.code, assets = r.bundle.assets, publisher = publisher, signed = signed}
		r.bundle.hash, r.bundle.code, r.bundle.assets = nil, nil, nil
	}
	c := b.cache[key]
	// The origin includes the server's id: if the id changes, the new key
	// holder cannot read what pages stored under the old one.
	origin := strings.concatenate({"nb:", server, "#", proto.key_string(r.server_key, context.temp_allocator)}, context.temp_allocator)
	if load_page(b, job.location, c.code, job.push_history, origin) {
		// The page's own address, naming the id this server proved:
		// relative fetches go back to exactly this server.
		self := u
		self.key, self.has_key = r.server_key, true
		host.page_set_location(&b.page, proto.url_string(self, context.temp_allocator))
		host.page_set_assets(&b.page, c.assets)
	}
	delete(b.publisher)
	b.publisher = proto.key_fingerprint(publisher) if signed else ""
}

// A request a page made with Fetch_Open, running on its own thread. The
// thread only touches the job, so it can outlive the page and the tab.
Data_Fetch :: struct {
	location:    string, // owned; `url` points into it
	url:         proto.URL,
	pinned:      Maybe(proto.Key),
	pinned_from: proto.Key_Source,
	tab:         ^Tab,
	serial:      u64,  // the page that asked; see Tab.serial
	id:          u64,  // the host's request id
	pool:        ^proto.Pool, // a reference held for the thread
	result:      proto.Read_Result,
	done:        bool, // atomic
	thread:      ^thread.Thread,
}

// host.Fetch_Proc for every page. It runs inside page_run, while b.cur is
// the tab that owns the page.
page_fetch :: proc(p: ^host.Page, id: u64, url: string) {
	b := (^Browser)(p.user_data)
	t := b.cur
	assert(t != nil && &t.page == p)
	job := new(Data_Fetch)
	job.location = strings.clone(url)
	job.url, _ = proto.parse_url(job.location) // the host only hands out valid URLs
	job.tab, job.serial, job.id = t, t.serial, id
	job.pinned, job.pinned_from = proto.pinned_key(job.url, &b.servers)
	job.pool = b.pool
	proto.pool_retain(job.pool)
	append(&b.fetches, job)
	job.thread = thread.create_and_start_with_poly_data(job, proc(job: ^Data_Fetch) {
		job.result = proto.read(job.url, job.pinned, abi.MAX_FETCH_BODY, job.pool)
		proto.pool_release(job.pool)
		sync.atomic_store(&job.done, true)
	})
}

// Hands finished requests to the pages that made them. Answers for a page
// that has since been replaced or closed are dropped.
poll_data_fetches :: proc(b: ^Browser) {
	for i := 0; i < len(b.fetches); {
		job := b.fetches[i]
		if !sync.atomic_load(&job.done) {
			i += 1
			continue
		}
		ordered_remove(&b.fetches, i)
		thread.join(job.thread)
		thread.destroy(job.thread)
		finish_data_fetch(b, job)
		proto.read_result_destroy(&job.result)
		delete(job.location)
		free(job)
	}
}

@(private)
pin_key :: proc(b: ^Browser, server: string, id: proto.Key) {
	proto.pins_set(&b.servers, server, id)
	if !proto.pins_save(&b.servers) {
		fmt.eprintfln("nb: cannot save %s", b.servers.path)
	}
}

@(private)
pin_publisher_key :: proc(b: ^Browser, server: string, publisher: proto.Key) {
	proto.pins_set(&b.publishers, server, publisher)
	if !proto.pins_save(&b.publishers) {
		fmt.eprintfln("nb: cannot save %s", b.publishers.path)
	}
}

@(private)
finish_data_fetch :: proc(b: ^Browser, job: ^Data_Fetch) {
	r := &job.result
	server := proto.host_port(job.url, context.temp_allocator)
	// Trust on first use, as for pages (see proto.data_pins). `conflict`:
	// a different id was pinned while the request ran.
	conflict, pin, upgraded: bool
	if r.err == nil {
		conflict, pin, upgraded = proto.data_pins(&b.servers, &b.legacy_hosts, server, job.pinned != nil, r.server_key, r.dns)
	}
	if pin {
		pin_key(b, server, r.server_key)
	}
	for t in b.tabs {
		if t != job.tab || !t.loaded || t.serial != job.serial {
			continue
		}
		prev := b.cur
		b.cur = t
		defer b.cur = prev
		switch {
		case r.err == nil && !conflict:
			host.page_fetch_complete(&t.page, job.id, i64(r.status), r.body)
			if upgraded {
				set_message(b, "%s", upgrade_note(server))
			}
		case r.err == .Too_Large:
			host.page_fetch_complete(&t.page, job.id, -i64(abi.Errno.RANGE), nil)
		case:
			host.page_fetch_complete(&t.page, job.id, -i64(abi.Errno.NET), nil)
			if conflict {
				set_message(b, "%s proved an id other than the one pinned for it; the page's request failed", server)
			} else if text, ok := id_error_text(b, server, job.url, r.err, r.dns, job.pinned, job.pinned_from, r.server_key, false); ok {
				set_message(b, "%s", text)
			}
		}
		return
	}
}

// Runs after every tab is closed (close_tab finishes each tab's fetch).
net_shutdown :: proc(b: ^Browser) {
	// Requests still running are left to finish on their own: joining could
	// stall the exit for as long as a connect takes to time out.
	poll_data_fetches(b)
	delete(b.fetches)
	for key, &c in b.cache {
		delete(key)
		cached_page_destroy(&c)
	}
	delete(b.cache)
	proto.pool_close(b.pool)
	proto.pins_destroy(&b.servers)
	proto.pins_destroy(&b.publishers)
	proto.pins_destroy(&b.legacy_hosts)
}
