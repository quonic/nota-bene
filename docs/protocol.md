# Network protocol (NB/3)

NB/3 is how the browser (`nb`) fetches pages from servers (`nbd`). The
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
- **Servers prove who they are with hybrid signatures.** A server's identity
  is an ed25519 + ML-DSA-65 key, so impersonating it takes breaking both.
- **No certificate authorities.** A server is named by a 32-byte id, the
  hash of its public key, pinned on first use or given in advance in the
  address.
- **No ambient tracking.** There are no cookies, and the client presents no
  identity.

## Addresses

```text
nb://host[:port]/path
nb://<server-id>@host[:port]/path
```

- **Default port:** 4040. Port 404, the project's original choice, works with
  `nbd --port 404`, but it is a privileged port: on Linux run
  `sudo setcap cap_net_bind_service=+ep ./nbd` first.
- **Server id:** 52 characters of lowercase base32 (RFC 4648 alphabet, no
  padding); see [Server identity](#server-identity). `nbd` prints its id, a
  ready-made address and the DNS record that publishes the id (see
  [Ids in DNS](#ids-in-dns)) at startup. Addresses made before NB/3 name an
  X25519 key instead, which never matches an id: the browser says so.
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

## Server identity

A server's identity key is a composite signing key: an ed25519 key and an
ML-DSA-65 key (FIPS 204), as for publishers. Its id is

```text
id = BLAKE2b-256("NB server id ed25519+ML-DSA-65\0" || ed25519.pub || ML-DSA-65.pub)
```

The label names the algorithms, not the protocol version, so a later
version need not change ids. The server has no static X25519 key.

## Handshake

Every handshake is `Noise_NNpsk2_25519_ChaChaPoly_BLAKE2b`, followed by a
signed proof of the server's identity:

```text
-> mode (1), e (32), sealed ML-KEM encapsulation key (1184 + 16)               = 1233 bytes
<- ML-KEM ciphertext (1088), e (32), sealed public key (1984 + 16)              = 3120 bytes
<- transport message 1: version (1), ed25519 sig (64), ML-DSA-65 sig (3309)     = 3374 + 16 bytes

   both signatures over  M = "NB/3 server handshake\0" || id || handshake hash
   ML-DSA context        "NB/3 server handshake"
```

1. **Mode byte.** The first handshake frame starts with a mode byte, `N`,
   followed by the Noise message. Any other byte is refused, which leaves
   room for a later mode.
2. **Prologue.** The prologue is `NB/3` followed by the mode byte. Changing
   either in transit makes the handshake fail.
3. **Message one.** The client makes a new ML-KEM-768 key pair for every
   connection and sends the encapsulation key as the payload of Noise message
   one. In the `psk` pattern that payload is sealed with a tag, which puts
   the key in the handshake transcript. The key is public: anyone can derive
   the sealing key from `e`.
4. **Message two.** The server encapsulates to the client's key and uses the
   shared secret as the pre-shared key. The frame holds the ML-KEM
   ciphertext, then Noise message two. The ciphertext comes first because
   the client needs the secret before it can read the Noise part. The
   payload of message two is the server's composite public key. It comes
   after the `psk` token, so it is encrypted under keys that include the
   ML-KEM secret, and it is in the handshake hash. The client accepts only a
   frame of exactly the size above.
5. **Hybrid secrecy.** The `psk` token mixes the ML-KEM secret into the same
   chaining key as the X25519 result, so the transport keys are safe unless
   both X25519 and ML-KEM are broken. A changed ciphertext gives the client
   a different ML-KEM secret, and a substituted encapsulation key (even one
   an attacker re-sealed correctly) leaves the client with a different
   transcript. Either way message two fails to decrypt.
6. **The id.** The client computes the id from the public key. If it expects
   one or more ids (from the address, a pin or DNS), it refuses a server
   whose id is not among them before it reads anything more.
7. **The proof.** Both sides split into transport keys, and the server's
   first transport message is the proof: a version byte (1) and both
   signatures over `M`. The server sends message two before it signs, so the
   client's decapsulation overlaps the signing. The client accepts only a
   proof of exactly 3374 bytes with version 1 whose two signatures both
   verify, also on a first visit, and sends nothing until then.
8. **Transport.** Each later frame carries exactly one Noise ciphertext: up
   to 65519 bytes of plaintext plus a 16-byte tag. Each direction rekeys
   after every 2^20 messages; the proof counts as the server's first.

**Why the proof authenticates the server.** `M` holds the handshake hash,
which covers both sides' fresh ephemeral keys, the client's ML-KEM key and
the server's public key. So a signature from one connection is useless on
another, and relaying the real server's proof does not help an attacker who
cannot also derive that session's keys. Forging a proof takes breaking both
ed25519 and ML-DSA-65.

**Identity hiding.** The server's public key travels encrypted under the
hybrid keys, so a passive observer, even a future quantum one, does not
learn which server a recorded handshake was with. An active attacker can
simply connect and ask.

**Cost.** Measured with `-o:speed`, the server's side of a handshake takes
about 0.6 ms (ML-DSA signing: p99 about 1.6 ms), about 1700 handshakes per
second per core, against 0.17 ms for NB/2. The client verifies two
signatures (about 0.2 ms). The server sends about 6.5 KB. Pooled
connections pay this once.

**No fallback.** There is no classical mode. NB/2 and NB/1 peers fail in
both directions: their mode bytes and prologues differ, and an NB/2 server
hangs up on an NB/3 client. A downgrade cannot be forced.

If a server's id does not match the one expected, the browser refuses the
page. The error names the id the server offered and the one it expected
(for ids from DNS, the record's name), and explains how to remove a pin if
the change was expected. It cannot tell a legitimately rotated key from an interception
attempt.

### Ids in DNS

A server can publish its id in a DNS TXT record, so that even the first
visit is authenticated:

```text
_nb.example.org.        TXT "v=nb3; id=<server-id>"   ; port 4040
_9000._nb.example.org.  TXT "v=nb3; id=<server-id>"   ; any other port
```

- **Format:** `;`-separated `name=value` fields. The first must be `v=nb3`.
  Exactly one `id` field names the id. Names are case-insensitive,
  whitespace around fields is ignored, and so are unknown fields. Records
  that do not follow this are skipped. Keep the value in one TXT string (it
  fits easily): Windows returns each string separately. Records from before
  NB/3 (`v=nb1; key=...`) name another kind of key and count as no record.
- **Ports:** each port has its own name, because two servers on one host have
  two ids. A record for the wrong server would make every visit fail.
- **Several records:** all their ids are accepted (the first 4).
- **Not looked up:** IP literals, `localhost`, names under `.localhost` and
  `.local` (mDNS), and single-label names such as `intranet`.

Which ids the browser expects, in order:

1. an id in the address;
2. an id pinned in `servers`;
3. ids published in DNS;
4. none: trust on first use.

DNS is only asked when there is no id from 1 or 2, so a DNS record can never
override a pin. An id found in DNS is pinned after the first successful
visit, like an id learned on first use, and the status bar says that it
matched the DNS record. An existing pin is never replaced, not even by a
load that started before it was made.

- **Wrong id:** if the server's id is not one from DNS, the browser refuses
  the page. It does not fall back to trust on first use, because that would
  let anyone who can block the real server downgrade the connection.
- **No record:** if DNS answers that there is no record (no TXT records, no
  valid `v=nb3` record, or no such name), the browser uses trust on first
  use, and pins the id.
- **Failed lookup:** each name server gets the query in turn, twice over,
  with a 1 s wait for each reply (resolv.conf's `options timeout:` and
  `attempts:` change this, up to 5 s and 3 attempts). A timeout, SERVFAIL,
  REFUSED, a truncated reply or a malformed one moves on to the next. If no
  server answers usably, the browser loads the page but pins neither the id
  nor the publisher, so the next visit asks DNS again. The status bar says
  so.
- **Caching:** a pool of connections keeps up to 256 answers for the
  session. Ids are kept for 10 minutes, "no record" for 60 s and a failure
  for 10 s. A record fixed after a refusal takes effect when its answer
  expires.

**Rotating a key:** rotation is manual. A pin outranks DNS, so a new id in
DNS only helps visitors who have not pinned the old one. Publishing the new
id beside the old lets first-time visitors in while both are possible, but a
returning visitor whose browser pinned the old id gets the "id changed"
error as soon as the server switches. To recover, they remove the server's
line from `servers`, and the next visit checks the new id against DNS.
Operators should announce the change, publish the new id before switching,
and remove the old record afterwards. (The proof's version byte leaves room
for a later record in which the old key vouches for the new id.)

**Security:** the lookup is not authenticated, and the browser does not
validate DNSSEC, so a DNS id is only as trustworthy as the DNS answers you
get. It helps against an attacker who can intercept the connection to the
server but cannot forge or block your DNS traffic. An attacker who can do
both on your first visit still wins: forging "no such name" (or a record with
their id) gets their id pinned, as with plain trust on first use. Blocking
DNS alone does not get an id pinned, because a failed lookup pins nothing.
An id in the address is still the strong option.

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
  only for the same address and, when an id is pinned or published in DNS,
  only if its server proved that id. If a reused connection turns out to be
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
  directory, which is also the default root). Nor is a leftover `nbd.key`
  from before NB/3.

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

Bundles are unchanged since NB/2, label included.

The browser rejects any bundle whose hash does not match its content, and any
signed bundle whose signature does not verify. The **server's id** proves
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
- **The publisher id covers both keys:** it is BLAKE2b-256(`publisher`),
  shown like a server id. Someone who can forge a publisher's ed25519
  signatures but brings their own ML-DSA key signs under a different name.
- **Cost:** a signed bundle is about 5.4 KB larger than an unsigned one
  (5.3 KB more than an NB/1 ed25519 signature). `nbd` signs a page once and
  caches the result until the page changes. The ML-DSA signature is
  randomized, so it differs between `nbd` runs; `hash` does not, so cached
  copies stay valid.

`nbd` prints the fingerprint it signs with at startup ("signing pages as
…").

### Pinned publishers

The browser pins publishers per server, in the profile file `publishers`
(`host:port <publisher id>` lines):

- **The first signed page** from a server pins its publisher.
- **Later pages** from that server must be signed by the pinned publisher.
  A page signed by another publisher, or not signed at all, is refused, and
  the error names both ids in full and the line to remove. Refusing unsigned
  pages is what stops anyone on the path from stripping a signature, and it
  keeps a replacement page away from the site's storage.
- **A 304 answer** keeps the publisher of the cached copy.
- **Removing a server pin leaves the publisher pin.** After a server key
  change the browser says that the pages are still signed by the pinned
  publisher.
- **On a new host**, a page signed by a publisher already pinned for another
  host is shown as "signed by the publisher of" that host.

Limits:

- **One publisher per server.** This suits `nbd --sign`, which signs every
  page, but it rules out a mirror carrying several publishers' pages.
- **Only page bundles are signed.** Data read with `read`, including a
  page's fetches, is never signed, so a mirror can alter it.
- **Turning on `--sign` is a one-way door.** Once visitors have pinned a
  publisher, turning signing off, or changing the publisher key, gets every
  returning visitor's page refused until they remove the line.

**Fingerprints.** Server ids and publishers are shown the same way: 16
characters (80 bits) in the status bar, for recognition; 26 characters (130
bits) in first-pin messages, when a person compares; all 52 in mismatch
errors and in `nbd`'s startup output. The pin files hold full values.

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
| `nbd.id` (`nbd --key`) | the server's identity: one line, `nb-server-seed-v1 <64 hex digits>`, holding a 32-byte seed. Created on first run, mode 0600. The seed is the ed25519 private key, and the ML-DSA-65 seed is HKDF-SHA512(salt = empty, ikm = seed, info = `NB server ML-DSA-65 seed`, 32 bytes). A file without the tag, such as `nbd.key` from before NB/3 (an X25519 key whose public key old pins and DNS records name), is refused rather than read as a seed. |
| `--sign FILE` | the publisher's 32-byte seed, hex. Created on first use, mode 0600. The seed is the ed25519 private key, and the ML-DSA-65 seed is HKDF-SHA512(salt = empty, ikm = seed, info = `NB publisher ML-DSA-65 seed`, 32 bytes), so key files from before hybrid signatures keep their ed25519 key (their fingerprint does change). Someone who breaks ed25519 learns its secret scalar, not the seed, so the ML-DSA key stays secret. The two labels differ, so a seed used for both purposes still gives two ML-DSA keys. |
| `~/.config/nota-bene/servers` | pinned server ids, one `host:port id` per line. `nb --profile DIR` moves the whole profile, and `$XDG_CONFIG_HOME` and `%APPDATA%` are honoured. |
| `~/.config/nota-bene/publishers` | pinned publishers, one `host:port publisher-id` per line |
| `~/.config/nota-bene/known_hosts` | server keys pinned before NB/3. Only read: on the first NB/3 visit to a server listed there, the browser says that its identity changed with the upgrade. Nothing links an old key to a new id, so that visit is trust on first use. |
| `~/.config/nota-bene/storage/` | per-site storage (see [syscalls.md](syscalls.md#storage-0x400)), keyed by `nb:host:port#<server id>`, so sites start with fresh storage under NB/3 |
| `~/.config/nota-bene/history` | pages the user loaded, one `time<TAB>address<TAB>title` line each (Unix seconds), oldest first. At most 1000. |
| `~/.config/nota-bene/bookmarks` | bookmarks, in the same form as `history` |
| `~/.config/nota-bene/lock` | empty; the browser that holds an `flock` on it is the one that saves `history` and `bookmarks` |

`nbd` creates a key file only when it does not exist, exclusively, and never
replaces one: if a key file exists but cannot be read or does not hold a
valid key, `nbd` stops with an error.

## Upgrading from NB/2

| Who | What changes |
| --- | --- |
| Server operators | `nbd` creates `nbd.id` on its first NB/3 start and prints the new id and DNS record. Update DNS (`v=nb3; id=`), addresses and manifests. Delete the old `nbd.key` when convenient; it is never served. |
| Browser users | One trust-on-first-use visit per server, and fresh site storage. `known_hosts` is no longer written; `servers` and `publishers` are new. |
| Pages | Rebuild manifests whose `fetch` lines name keys, with the server's id. |

## Not yet implemented

- **Per-site client keys (`Noise_XK`):** passwordless logins that cannot be
  linked across sites.
- **Publishers named in addresses,** so a first visit can check the
  publisher too. It would use the userinfo part, not a query.
- **Automatic key rotation:** a record in which an old server key vouches
  for a new id.
- **Compression:** the standard library only decompresses;
  `vendor:compress/lz4` could fill the gap.
