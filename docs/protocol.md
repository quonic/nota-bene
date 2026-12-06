# Network protocol (NB/2)

NB/2 is how the browser (`nb`) fetches pages from servers (`nbd`). The
implementation is in [`src/proto`](../src/proto) and
[`src/server`](../src/server). It is built entirely on Odin's standard
library (`core:crypto/noise`, `core:crypto/mlkem`, `core:crypto/mldsa`,
`core:crypto/ed25519`, `core:crypto/blake2b`, `core:net`,
`core:encoding/cbor`), with no TLS or OpenSSL.

## Goals

- **Every connection is encrypted and authenticated.** There is no plaintext
  mode.
- **Recorded traffic stays private.** Every handshake is a hybrid of X25519
  and ML-KEM-768, so someone who records a session today and later has a
  quantum computer still cannot decrypt it.
- **No certificate authorities.** A server's identity is a static Curve25519
  key, pinned on first use or given in advance in the address.
- **No ambient tracking.** There are no cookies, and the client presents no
  identity.

## Addresses

```text
nb://host[:port]/path
nb://<server-key>@host[:port]/path
```

- **Default port:** 4040. Port 404, the project's original choice, works with
  `nbd --port 404`, but it is a privileged port: on Linux run
  `sudo setcap cap_net_bind_service=+ep ./nbd` first.
- **Server key:** 52 characters of lowercase base32 (RFC 4648 alphabet, no
  padding). `nbd` prints its key, a ready-made address and the DNS record
  that publishes the key (see [Keys in DNS](#keys-in-dns)) at startup.
- **IPv6** literals go in brackets: `nb://[::1]:4040/`.
- **Relative links** on an nb:// page resolve against its URL. `.` and `..`
  are folded and can never climb above `/`.

## Transport

TCP. Each message is framed as a 2-byte big-endian length followed by that
many bytes, from 1 to 65535. Both sides time out stalled reads and writes
after 15 s.

The server also limits how long and how many connections a client can hold
(`src/server`; the defaults are below):

- **Deadlines for whole phases, not single reads.** The client must complete
  the handshake within 5 s of connecting, and send each request in full within
  15 s of the previous answer (idle time included). A client that trickles
  bytes, each well within the per-read timeout, is still cut off.
- **Connections per address.** At most 32 open connections from one address,
  counting IPv6 addresses by their /64 prefix, and at most 256 in all.
  `nbd --max-per-address` and `--max-connections` change these. A browser
  keeps 4 idle connections per server, but a page with many fetches in
  flight (up to 16) opens more for a moment, hence the room.
- **Not covered.** A client that reads its answer very slowly can still hold
  a connection: writes only have the 15 s per-write timeout. So can many
  addresses together, up to the overall limit.

## Handshake

The client picks one of two Noise patterns:

| Situation | Pattern | |
| --- | --- | --- |
| No key known for the server | `Noise_NXpsk2_25519_ChaChaPoly_BLAKE2b` | The client is anonymous. The server sends its static key encrypted, and the browser pins it in `known_hosts` (trust on first use, like ssh). |
| Key known (from the address, `known_hosts` or DNS) | `Noise_NKpsk2_25519_ChaChaPoly_BLAKE2b` | The server is authenticated from the first message. If it does not hold the key, it cannot complete the handshake. |

The `psk2` pre-shared key is not shared in advance. It is the secret of an
ML-KEM-768 exchange made during the handshake:

```text
-> mode (1), e (32), sealed ML-KEM encapsulation key (1184 + 16)        = 1233 bytes
<- ML-KEM ciphertext (1088), e (32), [sealed s (32 + 16)], tag (16)     = 1184 bytes (NX), 1136 (NK)
```

1. **Mode byte.** The first handshake frame starts with a mode byte, `X` for
   NX or `K` for NK, followed by the Noise message.
2. **Prologue.** The prologue is `NB/2` followed by the mode byte. Changing
   either in transit makes the handshake fail.
3. **Message one.** The client makes a new ML-KEM-768 key pair for every
   connection and sends the encapsulation key as the payload of Noise message
   one. In the `psk` patterns that payload is sealed with a tag, which puts
   the key in the handshake transcript. The key is public: in NX anyone can
   derive the sealing key, and in NK it also depends on `es`.
4. **Message two.** The server accepts both patterns, using its static key.
   It encapsulates to the client's key and uses the shared secret as the PSK.
   The frame holds the ML-KEM ciphertext, then Noise message two. The
   ciphertext comes first because the client needs the secret before it can
   read the Noise part. The payload of message two is empty, so the client
   accepts only a frame of exactly the size above.
5. **Hybrid secrecy.** The `psk` token at the end of message two mixes the
   ML-KEM secret into the same chaining key as the X25519 results, so the
   transport keys are safe unless both X25519 and ML-KEM are broken. A
   changed ciphertext gives the client a different ML-KEM secret, and a
   substituted encapsulation key (even one an attacker re-sealed correctly)
   leaves the client with a different transcript. Either way message two
   fails to decrypt and the handshake fails.
6. **Split.** After the second message both sides split into transport keys.
   Each later frame carries exactly one Noise ciphertext: up to 65519 bytes of
   plaintext plus a 16-byte tag.
7. **Rekeying.** Each direction rekeys after every 2^20 messages.

ML-KEM adds about 2.3 KB and 0.1 to 0.15 ms of computation (both sides
together) to each handshake. Pooled connections pay it once.

**What stays classical.** Server keys are still X25519, so the hybrid
exchange protects recorded traffic, not identity. A future attacker with a
quantum computer could impersonate a server live, and could learn which
server key an NX handshake revealed: NX seals `s` before the ML-KEM secret
is mixed in. Post-quantum server keys are listed under
[Not yet implemented](#not-yet-implemented). Publisher signatures are already
hybrid (see [Page bundles](#page-bundles)).

**No fallback.** There is no classical mode. A server rejects a handshake
without an ML-KEM key (such as one from an NB/1 client), and an NB/1 server
cannot complete an NB/2 handshake, so a downgrade cannot be forced.

If a pinned key no longer matches, the browser refuses the page and explains
how to un-pin the key if the change was expected. It cannot tell a
legitimately rotated key from an interception attempt.

### Keys in DNS

A server can publish its key in a DNS TXT record, so that even the first
visit is authenticated:

```text
_nb.example.org.        TXT "v=nb1; key=<server-key>"   ; port 4040
_9000._nb.example.org.  TXT "v=nb1; key=<server-key>"   ; any other port
```

- **Format:** `;`-separated `name=value` fields. The first must be `v=nb1`.
  Exactly one `key` field names the key. Names are case-insensitive,
  whitespace around fields is ignored, and so are unknown fields. Records
  that do not follow this are skipped. Keep the value in one TXT string (it
  fits easily): Windows returns each string separately.
- **Ports:** each port has its own name, because two servers on one host have
  two keys. A record for the wrong server would make every visit fail.
- **Several records:** all their keys are accepted (the first 4). With one
  key the browser uses NK. With several it uses NX and checks the key the
  server proves before it sends anything.
- **Not looked up:** IP literals, `localhost`, names under `.localhost` and
  `.local` (mDNS), and single-label names such as `intranet`.

Which key the browser expects, in order:

1. a key in the address;
2. a key pinned in `known_hosts`;
3. keys published in DNS;
4. none: NX and trust on first use.

DNS is only asked when there is no key from 1 or 2, so a DNS record can never
override a pin. A key found in DNS is pinned after the first successful
visit, like a key learned on first use, and the status bar says that it
matched the DNS record. An existing pin is never replaced, not even by a
load that started before it was made.

- **Wrong key:** if the server cannot prove a key from DNS, the browser
  refuses the page. It does not fall back to NX, because that would let
  anyone who can block the real server downgrade the connection.
- **No record:** if DNS answers that there is no record (no TXT records, no
  valid `v=nb1` record, or no such name), the browser uses NX and trust on
  first use, and pins the key.
- **Failed lookup:** each name server gets the query in turn, twice over,
  with a 1 s wait for each reply (resolv.conf's `options timeout:` and
  `attempts:` change this, up to 5 s and 3 attempts). A timeout, SERVFAIL,
  REFUSED, a truncated reply or a malformed one moves on to the next. If no
  server answers usably, the browser loads the page with NX but does not pin
  the key, so the next visit asks DNS again. The status bar says so.
- **Caching:** a pool of connections keeps up to 256 answers for the
  session. Keys are kept for 10 minutes, "no record" for 60 s and a failure
  for 10 s. A record fixed after a refusal takes effect when its answer
  expires.

**Rotating a key:** a pin outranks DNS, so a new key in DNS only helps
visitors who have not pinned the old one. Publishing the new key beside the
old lets first-time visitors in while both are possible, but a returning
visitor whose browser pinned the old key gets the "key changed" error as
soon as the server switches. To recover, they remove the server's line from
`known_hosts`, and the next visit checks the new key against DNS. Operators
should announce the change, publish the new key before switching, and remove
the old record afterwards.

**Security:** the lookup is not authenticated, and the browser does not
validate DNSSEC, so a DNS key is only as trustworthy as the DNS answers you
get. It helps against an attacker who can intercept the connection to the
server but cannot forge or block your DNS traffic. An attacker who can do
both on your first visit still wins: forging "no such name" (or a record with
their key) gets their key pinned, as with plain trust on first use. Blocking
DNS alone does not get a key pinned, because a failed lookup pins nothing. A
key in the address is still the strong option.

## Messages

Requests and response heads are CBOR maps:

```text
request       = { "id": uint, "op": "get" / "read", "path": tstr, "have": bstr }
response_head = { "id": uint, "status": uint, "size": uint, "message": tstr }
```

- **`op`**: `get` asks for a page and the body is its bundle. `read`
  asks for a file as it is, which is how pages fetch data (see
  [syscalls.md](syscalls.md#fetch-0x300)).
- **`have`** is the hash of a bundle the client already has cached, or empty.
  `read` ignores it.
- **The body** follows a `200` head as raw messages, `size` bytes in total
  (at most 64 MiB).
- **Several requests** may be sent one after another on one connection, each
  with a new `id`. The browser keeps idle connections for 10 seconds (the
  server gives up on a silent connection after 15), at most 4 per server,
  and shares them between page loads and fetches. A connection is reused
  only for the same address and, when a key is pinned or published in DNS,
  only if it was authenticated with that key. If a reused connection turns out to be
  closed, the request is sent once more on a new one: both ops only read.
  A connection whose body was left unread (`.Too_Large`) is closed.

| Status | Meaning |
| --- | --- |
| 200 | the body is the page bundle |
| 304 | `have` matches the current bundle: use the cached copy |
| 400 | unknown `op` |
| 404 | no page at this path, or the path is invalid |
| 500 | the server could not read the page |

How `nbd` maps paths to files:

- `/` serves `index.elf`, and so does a path naming a directory.
- `/name` serves `name` or `name.elf`.
- `read` takes the path literally: `/feed.txt` serves `feed.txt`, and
  directories are not found.
- Path segments may only contain `A–Z a–z 0–9 . _ - ~`. Requests with `.` or
  `..` segments, or empty segments, are rejected, so a request can never
  leave the served directory.
- `nbd`'s own key files (`--key`, `--sign`) are never served, by either op,
  even when they sit in the served directory (both default to the current
  directory, which is also the default root).

## Page bundles

```text
bundle = {
  "code":      bstr,               ; the page ELF; its manifest is the .nb_manifest section
  "assets":    { * tstr => bstr },  ; files shipped with the page, by relative path
  "hash":      bstr,               ; BLAKE2b-256 of the deterministic CBOR of { "code", "assets" }
  "publisher": bstr,               ; ed25519 public key (32) || ML-DSA-65 public key (1952), or empty
  "sig":       bstr,               ; ed25519 signature (64) || ML-DSA-65 signature (3309) of M, or empty
}

M = "NB/2 bundle\0" || hash || publisher
```

The browser rejects any bundle whose hash does not match its content, and any
signed bundle whose signature does not verify. The **transport key** proves
which server you are talking to. The **publisher key**, used with
`nbd --sign`, proves who produced the page, so mirrors and caches can serve
it. The status bar shows the publisher's fingerprint ("signed by …").

**Hybrid signatures.** A publisher has an ed25519 key and an ML-DSA-65 key
(FIPS 204, empty context), and a signed bundle carries both keys and both
signatures:

- **Both halves must verify.** Forging a signature under a given composite
  key takes breaking both algorithms. A bundle with only one half, including
  the ed25519-only form of NB/1, is rejected rather than shown as signed.
- **Each half signs the whole composite key** (it is part of `M`), so halves
  of two different publishers' signatures cannot be paired up.
- **The fingerprint covers both keys:** it is the first 16 base32 characters
  of BLAKE2b-256(`publisher`), grouped like a server key's. Someone who can
  forge a publisher's ed25519 signatures but brings their own ML-DSA key
  signs under a different name.
- **Cost:** a signed bundle is about 5.4 KB larger than an unsigned one
  (5.3 KB more than an NB/1 ed25519 signature). `nbd` signs a page once and
  caches the result until the page changes. The ML-DSA signature is
  randomized, so it differs between `nbd` runs; `hash` does not, so cached
  copies stay valid.

`nbd` prints the fingerprint it signs with at startup ("signing pages as
…").

**What the fingerprint can and cannot prove.** The browser pins no
publisher keys: a signature is only checked against the key the bundle
itself carries, and the user sees the 80-bit fingerprint. So:

- A forger does not have to break the signature, only to find a key whose
  fingerprint matches. That takes about 2^80 key generations classically.
  A quantum attacker could search ed25519 public keys with Grover's
  algorithm (about 2^40 steps) next to an ML-DSA key of their own, then
  break the ed25519 key it finds. That is much weaker than ML-DSA-65.
- Anyone on the path, such as a mirror, can drop `publisher` and `sig`; the
  page then shows as unsigned, with no warning.

This was no different with NB/1, which showed 80 bits of the ed25519 key.
Server keys are shown the same way but pinned in full in `known_hosts`.
Pinning publisher keys is listed under
[Not yet implemented](#not-yet-implemented).

**Encoding.** The decoder accepts the map's keys in any order and ignores
unknown keys, so two encodings can carry the same bundle. Only `hash` names
a bundle's content; the signatures are checked on the decoded fields.

**Assets:** `nbd` puts every file under `name.assets/` into the bundle of
`name.elf` (`index.assets/` for `index.elf`), keyed by its path relative to
that directory, such as `img/logo.png`. Hidden files, names a request could
not use (see the path rules above) and excluded files are left out. One asset
may be at most 16 MiB, the whole bundle at most 64 MiB, and a page may have at
most 1024 assets. The hash covers them, so editing an asset changes the
bundle, and a client's `have` stops matching. Pages read them with a relative
fetch (see [syscalls.md](syscalls.md#fetch-0x300)).

**Caching:** the browser keeps each fetched bundle for the session. Reload
and back send its hash as `have`, so an unchanged page costs only a 304.

## Files

| File | Holds |
| --- | --- |
| `nbd.key` (`nbd --key`) | the server's X25519 private key, hex. Created on first run, mode 0600. |
| `--sign FILE` | the publisher's 32-byte seed, hex. Created on first use, mode 0600. The seed is the ed25519 private key, and the ML-DSA-65 seed is HKDF-SHA512(salt = empty, ikm = seed, info = `NB publisher ML-DSA-65 seed`, 32 bytes), so key files from before hybrid signatures keep their ed25519 key (their fingerprint does change). Someone who breaks ed25519 learns its secret scalar, not the seed, so the ML-DSA key stays secret. |

`nbd` creates a key file only when it does not exist, and never replaces
one: if a key file exists but cannot be read or holds anything but a key of
the right size, `nbd` stops with an error.
| `~/.config/nota-bene/known_hosts` | pinned server keys, one `host:port key` per line. `nb --profile DIR` moves the whole profile, and `$XDG_CONFIG_HOME` and `%APPDATA%` are honoured. |
| `~/.config/nota-bene/storage/` | per-site storage (see [syscalls.md](syscalls.md#storage-0x400)) |
| `~/.config/nota-bene/history` | pages the user loaded, one `time<TAB>address<TAB>title` line each (Unix seconds), oldest first. At most 1000. |
| `~/.config/nota-bene/bookmarks` | bookmarks, in the same form as `history` |
| `~/.config/nota-bene/lock` | empty; the browser that holds an `flock` on it is the one that saves `history` and `bookmarks` |

## Not yet implemented

- **Per-site client keys (`Noise_XK`):** passwordless logins that cannot be
  linked across sites.
- **Pinned publisher keys:** pin the full BLAKE2b-256 of a site's publisher
  key on first use, warn when it changes or a signature disappears, and show
  more than 80 bits.
- **Post-quantum server keys:** an identity that hashes the X25519 key
  together with an ML-DSA key, with the server signing the handshake hash.
  Addresses, DNS records and `known_hosts` would keep 32-byte keys, but NK
  needs the raw X25519 key, so this needs a design review first.
- **Compression:** the standard library only decompresses;
  `vendor:compress/lz4` could fill the gap.
