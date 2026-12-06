// nbd serves pages over NB/3: every connection is a Noise session, and every
// page is sent as a hashed (optionally signed) bundle.
package main

import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../../proto"
import "../../server"

USAGE :: `usage: nbd [options] [DIR]

Serves the page executables in DIR (default: current directory) over nb://.
"/" serves index.elf, and "/name" serves name.elf. Pages may also read
any other file in DIR as data, except the key files below.

options:
  --port N        port to listen on (default 4040; ports below 1024 need
                  privileges, e.g. sudo setcap cap_net_bind_service=+ep nbd)
  --bind ADDR     address to listen on (default 0.0.0.0)
  --key FILE      server identity key, created if missing (default nbd.id)
  --sign FILE     sign bundles with this publisher key, created if missing
  --max-connections N
                  open connections at most (default 256)
  --max-per-address N
                  open connections from one address at most; IPv6
                  addresses count by /64 (default 32)
  --quiet         do not log requests
  -h, --help      show this help
`

main :: proc() {
	root := "."
	port := proto.DEFAULT_PORT
	bind := "0.0.0.0"
	key_path := "nbd.id"
	sign_path := ""
	quiet := false
	max_connections, max_per_address := 0, 0

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		value :: proc(args: []string, i: ^int) -> string {
			if i^ + 1 >= len(args) {
				fmt.eprintfln("nbd: %s needs a value", args[i^])
				os.exit(2)
			}
			i^ += 1
			return args[i^]
		}
		switch arg {
		case "-h", "--help":
			fmt.print(USAGE)
			return
		case "--port":
			v, ok := strconv.parse_int(value(args, &i), 10)
			if !ok || v < 1 || v > 65535 {
				fmt.eprintln("nbd: --port needs a number from 1 to 65535")
				os.exit(2)
			}
			port = v
		case "--bind":
			bind = value(args, &i)
		case "--key":
			key_path = value(args, &i)
		case "--sign":
			sign_path = value(args, &i)
		case "--quiet":
			quiet = true
		case "--max-connections", "--max-per-address":
			v, ok := strconv.parse_int(value(args, &i), 10)
			if !ok || v < 1 || v > 100_000 {
				fmt.eprintfln("nbd: %s needs a number from 1 to 100000", arg)
				os.exit(2)
			}
			if arg == "--max-connections" {
				max_connections = v
			} else {
				max_per_address = v
			}
		case:
			if strings.has_prefix(arg, "-") {
				fmt.eprintf("nbd: unknown option %q\n\n%s", arg, USAGE)
				os.exit(2)
			}
			root = arg
		}
	}
	if !os.is_dir(root) {
		fmt.eprintfln("nbd: %s is not a directory", root)
		os.exit(2)
	}

	srv: server.Server
	srv.cfg.root = root
	srv.cfg.log = !quiet
	srv.cfg.max_connections = max_connections
	srv.cfg.max_per_address = max_per_address
	created, kerr := proto.server_identity_load_or_create(key_path, &srv.cfg.identity)
	if kerr != nil {
		fmt.eprintfln("nbd: cannot use the key file %s: %s", key_path, proto.key_file_error_text(kerr))
		os.exit(1)
	}
	if created {
		fmt.printfln("nbd: created a new server key in %s (keep it private)", key_path)
		if os.exists(server.LEGACY_KEY_FILE) {
			fmt.printfln("nbd: %s is a server key from before NB/3; it is no longer used (nor served), and may be deleted", server.LEGACY_KEY_FILE)
		}
	}
	if sign_path != "" {
		screated, sok := proto.signing_key_load_or_create(sign_path, &srv.cfg.signer)
		if !sok {
			fmt.eprintfln("nbd: cannot read or create the signing key %s", sign_path)
			os.exit(1)
		}
		if screated {
			fmt.printfln("nbd: created a new publisher signing key in %s (keep it private)", sign_path)
		}
		srv.cfg.sign = true
	}
	// The key files may well sit in the served directory (both default to
	// it): never hand them out, nor a key file from before NB/3, which was
	// kept in the working directory, often the served one. The old file is
	// excluded whether or not it exists now.
	legacy_in_root, _ := filepath.join({root, server.LEGACY_KEY_FILE}, context.temp_allocator)
	exclude := make([dynamic]string)
	for path in ([]string{key_path, sign_path, server.LEGACY_KEY_FILE, legacy_in_root}) {
		if path == "" {
			continue
		}
		abs, ok := server.exclude_path(path)
		if !ok {
			fmt.eprintfln("nbd: cannot resolve %s", path)
			os.exit(1)
		}
		append(&exclude, abs)
	}
	srv.cfg.exclude = exclude[:]

	addr := net.parse_address(bind)
	if addr == nil {
		fmt.eprintfln("nbd: %q is not an IP address", bind)
		os.exit(2)
	}
	if err := server.listen(&srv, {address = addr, port = port}); err != nil {
		fmt.eprintfln("nbd: cannot listen on %s port %d: %v", bind, port, err)
		if port < 1024 {
			fmt.eprintln("nbd: ports below 1024 need privileges: sudo setcap cap_net_bind_service=+ep nbd")
		}
		os.exit(1)
	}

	id := srv.cfg.identity.id
	id_text := proto.key_string(id, context.temp_allocator)
	fmt.printfln("nbd: serving %s on %s", root, net.endpoint_to_string(srv.endpoint, context.temp_allocator))
	fmt.printfln("nbd: server id %s", id_text)
	host := "localhost" if port == proto.DEFAULT_PORT else fmt.tprintf("localhost:%d", port)
	fmt.printfln("nbd: open nb://%s/ (or nb://%s@%s/ to skip trust-on-first-use)", host, id_text, host)
	fmt.printfln("nbd: to publish the id in DNS: %s TXT \"%s\"", proto.dns_record_name("<host>", u16(port), context.temp_allocator), proto.dns_txt_value(id, context.temp_allocator))
	if srv.cfg.sign {
		publisher: [proto.PUBLISHER_SIZE]u8
		proto.publisher_public_bytes(&srv.cfg.signer, publisher[:])
		fmt.printfln("nbd: signing pages as %s", proto.key_string(proto.publisher_id(publisher[:]), context.temp_allocator))
	}
	server.serve(&srv)
}
