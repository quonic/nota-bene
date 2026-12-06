package main

import "core:fmt"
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
	have:         []u8,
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
	publisher: string,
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
	delete(c.publisher)
	c^ = {}
}

@(private)
cache_key :: proc(u: proto.URL) -> string {
	return fmt.tprintf("%s%s", proto.host_port(u, context.temp_allocator), u.path)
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
	// Without a pinned key the fetch thread asks DNS (through the pool).
	job.pinned, job.pinned_from = proto.pinned_key(u, &b.known_hosts)
	if c, found := b.cache[cache_key(u)]; found {
		job.have = c.hash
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

// Finishes a completed fetch: checks and pins the server key, updates the
// cache, and starts the page.
poll_fetch :: proc(b: ^Browser) {
	job := b.job
	if job == nil || !sync.atomic_load(&job.done) {
		return
	}
	thread.join(job.thread)
	thread.destroy(job.thread)
	b.job = nil
	defer {
		proto.fetch_result_destroy(&job.result)
		delete(job.location)
		free(job)
	}
	delete(b.message)
	b.message = ""

	r := &job.result
	u := job.url
	server := proto.host_port(u, context.temp_allocator)
	if r.err != nil {
		begin_page(b, job.location, job.push_history)
		switch {
		case r.dns == .Keys && (r.err == .Handshake || r.err == .Key_Mismatch):
			set_error(b, "%s did not prove it holds a key published for it in DNS (%s), so the page was not loaded. The record may be out of date, or someone may be intercepting the connection. The browser keeps the record for 10 minutes, so a record that was just fixed takes effect after that or after a restart.", server, proto.dns_record_name(u.host, u.port, context.temp_allocator))
		case r.err == .Handshake && job.pinned_from == .Known_Hosts:
			set_error(b, "%s did not prove it holds the key pinned for it on your first visit. The server's key may have changed, or someone may be intercepting the connection. If the change is expected, remove the %s line from %s.", server, server, b.known_hosts.path)
		case r.err == .Handshake && job.pinned_from == .URL:
			set_error(b, "%s did not prove it holds the key given in the address. Someone may be intercepting the connection, or the address is out of date.", server)
		case r.detail != "":
			set_error(b, "Cannot load %s: %s (%s)", job.location, proto.error_text(r.err), r.detail)
		case:
			set_error(b, "Cannot load %s: %s", job.location, proto.error_text(r.err))
		}
		return
	}

	// Trust on first use: remember the key the server proved it holds. The
	// pin is read again here, as another load may have made one meanwhile.
	if job.pinned_from != .Known_Hosts {
		fingerprint := proto.key_fingerprint(r.server_key, context.temp_allocator)
		old, pinned := proto.known_hosts_get(&b.known_hosts, server)
		switch {
		case pinned && old != r.server_key && job.pinned_from == .None:
			begin_page(b, job.location, job.push_history)
			set_error(b, "%s proved it holds a key other than the one pinned for it while this page loaded. The server's key may have changed, or someone may be intercepting the connection. If the change is expected, remove the %s line from %s.", server, server, b.known_hosts.path)
			return
		case pinned:
			// The same key, or the address named its own: an existing pin
			// is never replaced.
		case r.dns == .Failed:
			set_message(b, "could not look up %s's key in DNS: loaded it without pinning its key %s", server, fingerprint)
		case:
			pin_key(b, server, r.server_key)
			switch {
			case job.pinned_from == .None && r.dns == .Keys:
				set_message(b, "first visit to %s: its key %s matches its DNS record; pinned it", server, fingerprint)
			case job.pinned_from == .None:
				set_message(b, "first visit to %s: pinned its key %s", server, fingerprint)
			}
		}
	}

	key := cache_key(u)
	if !r.not_modified {
		publisher := ""
		if len(r.bundle.publisher) > 0 { // bundle_decode checked its size and signature
			publisher = proto.publisher_fingerprint(r.bundle.publisher)
		}
		if old, found := &b.cache[key]; found {
			cached_page_destroy(old)
		} else {
			key = strings.clone(key)
		}
		// Take ownership of the bundle's buffers.
		b.cache[key] = {hash = r.bundle.hash, code = r.bundle.code, assets = r.bundle.assets, publisher = publisher}
		r.bundle.hash, r.bundle.code, r.bundle.assets = nil, nil, nil
	}
	c, found := b.cache[key]
	if !found {
		begin_page(b, job.location, job.push_history)
		set_error(b, "the server said the cached copy of %s is current, but there is none", job.location)
		return
	}
	// The origin includes the server's key: if the key changes, the new key
	// holder cannot read what pages stored under the old one.
	origin := strings.concatenate({"nb:", server, "#", proto.key_string(r.server_key, context.temp_allocator)}, context.temp_allocator)
	if load_page(b, job.location, c.code, job.push_history, origin) {
		// The page's own address, naming the key this server proved it
		// holds: relative fetches go back to exactly this server.
		self := u
		self.key, self.has_key = r.server_key, true
		host.page_set_location(&b.page, proto.url_string(self, context.temp_allocator))
		host.page_set_assets(&b.page, c.assets)
	}
	delete(b.publisher)
	b.publisher = strings.clone(c.publisher)
}

// A request a page made with Fetch_Open, running on its own thread. The
// thread only touches the job, so it can outlive the page and the tab.
Data_Fetch :: struct {
	location:    string, // owned; `url` points into it
	url:         proto.URL,
	pinned:      Maybe(proto.Key),
	from_known:  bool, // `pinned` came from known_hosts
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
	source: proto.Key_Source
	job.pinned, source = proto.pinned_key(job.url, &b.known_hosts)
	job.from_known = source == .Known_Hosts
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
pin_key :: proc(b: ^Browser, server: string, key: proto.Key) {
	proto.known_hosts_set(&b.known_hosts, server, key)
	if !proto.known_hosts_save(&b.known_hosts) {
		fmt.eprintfln("nb: cannot save %s", b.known_hosts.path)
	}
}

@(private)
finish_data_fetch :: proc(b: ^Browser, job: ^Data_Fetch) {
	r := &job.result
	server := proto.host_port(job.url, context.temp_allocator)
	conflict := false // a different key was pinned while the request ran
	if r.err == nil && job.pinned == nil {
		// Trust on first use, as for pages, unless DNS could not be asked.
		if old, pinned := proto.known_hosts_get(&b.known_hosts, server); pinned {
			conflict = old != r.server_key
		} else if r.dns != .Failed {
			pin_key(b, server, r.server_key)
		}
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
		case r.err == .Too_Large:
			host.page_fetch_complete(&t.page, job.id, -i64(abi.Errno.RANGE), nil)
		case:
			host.page_fetch_complete(&t.page, job.id, -i64(abi.Errno.NET), nil)
			switch {
			case conflict:
				set_message(b, "%s proved a key other than the one pinned for it; the page's request failed", server)
			case r.dns == .Keys && (r.err == .Handshake || r.err == .Key_Mismatch):
				set_message(b, "%s did not prove it holds a key published for it in DNS; the page's request failed", server)
			case r.err == .Handshake && job.pinned != nil:
				set_message(b, "%s did not prove it holds the key %s; the page's request failed", server, "pinned for it" if job.from_known else "the page expects")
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
	proto.known_hosts_destroy(&b.known_hosts)
}
