# Phase 3 design: post-quantum server identity and pinned publishers

Status: **design agreed, not implemented.** This revision follows two
independent design reviews of an earlier draft. They were by Claude Opus 5.5
and Claude Fable 5.2. The draft proposed an X25519 + ML-DSA identity on NX,
called option A. The reviews proposed a simpler variant, option E, and it
was chosen. [Review outcomes](#review-outcomes) records what each review
changed.

## Where things stand

- **Phase 1 (done, NB/2).** Every handshake is `Noise_NXpsk2` or
  `Noise_NKpsk2`, with an ML-KEM-768 exchange as the PSK. Recorded traffic
  stays secret unless both X25519 and ML-KEM-768 are broken.
- **Phase 2 (done).** Publisher signatures are ed25519 + ML-DSA-65, and both
  must verify. The fingerprint is 80 bits of BLAKE2b-256 over both public
  keys.
- **Connection limits (PR #10).**
  - The handshake must complete within 5 s and each request within 15 s of
    the previous answer, as deadlines for the whole phase.
  - At most 32 connections per address and 256 in all.

What is still classical or unprotected:

1. **Server identity is X25519.** An address `nb://<key>@host`, a
   `v=nb1; key=` DNS record, a `known_hosts` pin and a manifest
   `fetch nb://<key>@host` line all name the server's static X25519 public
   key. A quantum attacker derives the private key from it and impersonates
   the server live.
2. **NX reveals the server's static key** to a future quantum attacker,
   because `s` is sealed before the ML-KEM secret is mixed in.
3. **Publisher keys are not pinned.** A forger only has to find a key whose
   80-bit fingerprint matches. That takes about 2^80 tries classically, or
   about 2^40 Grover steps against ed25519 for a quantum attacker. Anyone on
   the path can also strip the signature, and the page then shows as
   unsigned.

## Goals

- **G1. Hybrid server authentication.** Impersonating a server whose
  identity the client already has (from an address, a pin, DNS or a
  manifest) takes breaking both ed25519 and ML-DSA-65.
- **G2. Identifiers stay short:** 32 bytes, shown as 52 characters of
  base32, everywhere they are today.
- **G3. No extra round trip.**
- **G4. Pinned publishers.** A later page signed by another key, or not
  signed at all, is refused, as a changed server key is.
- **G5. Hybrid only.** No classical fallback and no downgrade.
- **G6. Standard library only.** Use `core:crypto` and the public API of
  `core:crypto/noise`.

Non-goals: client authentication (`Noise_XK`), automatic key rotation or
revocation, and server identity hiding against an active attacker. Anyone
can connect and ask, so an active attacker learns the identity anyway.

## Design (option E)

### Server identity

A server's identity key is a Phase 2 composite signing key: an ed25519 key
and an ML-DSA-65 key. The server has no static X25519 key any more. Its
identifier is

```text
id = BLAKE2b-256("NB server id ed25519+ML-DSA-65\0" || ed25519.pub || ML-DSA-65.pub)
```

The label names the algorithms, not the protocol version, so a later NB/4
need not change ids.

### Handshake (NB/3)

The pattern is `Noise_NNpsk2_25519_ChaChaPoly_BLAKE2b`: `-> e` then
`<- e, ee, psk`. It keeps the Phase 1 ML-KEM-768 exchange as the PSK, which
still means writing the public `Handshake_State.psk` field after init. Fable
prototyped the whole flow on the public API: both sides reach the same
`handshake_hash`.

```text
-> 'N', e, sealed ML-KEM ek                                        1233 bytes
<- ML-KEM ct, e, ee, psk, sealed payload = ed25519.pub || ML-DSA-65.pub
                                                                    3120 bytes
<- transport frame 1 (nonce 0): version (1) || ed25519 sig (64) || ML-DSA-65 sig (3309)
                                                         3374 + 16 tag bytes
   both signatures over
     M = "NB/3 server handshake\0" || id || handshake_hash
   with ML-DSA ctx = "NB/3 server handshake"
```

- **Mode byte `N`.** It is the only mode for now. Any other byte is
  refused, and the byte stays available for a future mode, for example a
  KEM-authenticated one.
- **Prologue:** `NB/3` followed by the mode byte. NB/2 peers fail cleanly in
  both directions.
- **The server's public keys go in message two's payload,** after the `psk`
  token. So they are encrypted under keys that include the ML-KEM secret,
  and they are in `handshake_hash`. The signature covers the keys, the `id`
  and the transcript, in the textbook "certificate, then CertificateVerify"
  shape.
- **The server writes message two before it signs,** so the client's
  decapsulation overlaps the server's ML-DSA signing.
- **The client:**
  1. Reads message two. It must be exactly 3120 bytes.
  2. Computes `id`. When it already expects one or more ids (from an
     address, a pin, DNS or a manifest), it refuses the server unless `id`
     is one of them. It does this before reading frame 1.
  3. Copies `handshake_hash` before `handshake_reset`, which wipes it.
  4. Reads frame 1 through `session_recv`, so the rekey counters agree. The
     frame must be exactly 3374 bytes, with version 1.
  5. Verifies both signatures, also on trust on first use.
  6. Sends nothing, returns nothing to the caller and pools nothing until
     step 5 succeeds.

**Why G1 holds.** To impersonate a server, an attacker must produce
signatures under both keys over a transcript that holds the client's fresh
`e` and ML-KEM key. Replaying a signature fails, because the transcript is
unique to each session. Relaying the real server's signature fails, because
using that session needs its keys (from `ee` plus ML-KEM). So the ML-KEM
exchange also adds to channel binding. Unknown key share would take a
BLAKE2b collision. Reflection does not apply, because roles are fixed and
only the server signs.

**Identity hiding.** The server's public keys travel encrypted under the
hybrid keys, so a passive attacker, quantum or not, does not learn them from
the handshake. NX could not offer that. An active attacker can still just
connect and ask.

**Cost per handshake.** Both reviews measured this independently with
`-o:speed`:

| | NB/2 today | NB/3 |
| --- | --- | --- |
| Server CPU | ≈ 160–170 µs | ≈ 600 µs (ML-DSA signing: mean ≈ 420 µs, p99 ≈ 1.4 ms) |
| Client CPU | | + ed25519 and ML-DSA verifies (≈ 0.2 ms; ML-DSA alone ≈ 137 µs) |
| Bytes from the server | ≈ 1.2 KB | ≈ 6.5 KB |

That is about 1600 handshakes per second per core. Pooled connections pay it
once. Flooding defences are in PR #10. TCP's own handshake rules out
spoofed-source amplification.

### Server key file

- **New file and format.** The default name is `nbd.id`. It is one tagged
  line, `nb-server-seed-v1 <64 hex characters>`, holding a 32-byte seed.
  - The ed25519 key is the seed.
  - The ML-DSA-65 seed is `HKDF-SHA512(salt = empty, ikm = seed, info = "NB
    server ML-DSA-65 seed", 32 bytes)`. Its label differs from the
    publisher key's, so the two keys never coincide even if someone reuses a
    seed.
  - Recovering the ed25519 scalar does not reveal the seed, as in Phase 2.
- **Created only when missing, exclusively, and never overwritten,** as the
  Phase 2 key files already are.
- **A bare-hex file is refused** with an explanation. That covers a legacy
  `nbd.key` and anything passed to `--key` that is not tagged. A legacy
  X25519 private key must never be read as a seed: the matching public key
  is out there in old pins and DNS records, and a quantum attacker would
  derive the whole identity from it.
- **The legacy `nbd.key` stays excluded from serving.** `nbd` adds the
  legacy default path to its exclusion list as well as the new one, so a
  leftover `nbd.key` in the served directory is never handed out. The old
  file is left untouched; the operator deletes it.
- **Startup output:** `nbd` prints the full 52-character `id`, a ready-made
  `nb://<id>@host/` address and the `v=nb3` DNS record.

### Identifiers and pins

- **Addresses:** `nb://<id>@host/path`. The form is the same; the meaning is
  new. An address made before NB/3 names an X25519 key, which can never
  match. The error says so: "addresses made before NB/3 name an older kind
  of key".
- **DNS:** `v=nb3; id=<id>`, with up to 4 ids per name, as today. `v=nb1`
  records count as no record.
- **Manifest `fetch nb://<id>@host` lines** take an id. Old pages that embed
  keys stop matching their servers until they are rebuilt.
- **Pins go in a new profile file, `servers`,** as `host:port <id>` lines.
  The old `known_hosts` file is never written again, so an older `nb`
  running on the same profile cannot lose the new pins.
  - On the first NB/3 visit to a host that `known_hosts` has a pin for, the
    browser pins the new id and says that the identity changed with the
    NB/3 upgrade.
  - That visit is trust on first use: nothing cryptographic links the old
    key to the new id.
- **Pool and client:**
  - `Client.server_key` becomes the server's id.
  - Every handshake is NN, checked against the set of expected ids, so the
    single-key NK special case in `client_open` goes away.
  - A wrong id becomes `.Key_Mismatch`. The browser's specific explanations
    (pinned on your first visit, given in the address, published in DNS) key
    on `.Key_Mismatch` together with `pinned_from`, not on `.Handshake`.
- **Storage.** A site's storage origin is `nb:host:port#<id>`, so it starts
  fresh with NB/3: old stores are orphaned. This is the accepted one-time
  cost of option E. The release notes and the first-visit message should say
  so.

### Fingerprint display

The same rule applies to server ids and publishers:

| Where | Characters | Bits |
| --- | --- | --- |
| Status bar | 16 | 80, for recognition |
| First-pin messages, the moment a person compares | 26 | 130 |
| Mismatch errors and `nbd` startup output | all 52 | |

Pin files hold full values.

## Pinned publishers (G4)

- **New profile file `publishers`:** `host:port <BLAKE2b-256(publisher)>`
  lines, with full values.
- **The first signed page from a server** pins its publisher, and the first-pin
  message shows 26 characters.
- **Later pages from that server:**
  - signed by the pinned publisher: shown as now;
  - signed by another publisher, or unsigned: **refused**. The error names
    both fingerprints in full and the line to remove.

  Refusing unsigned pages is what stops stripping. It also keeps a
  replacement page away from the site's storage, which is keyed by server,
  not by publisher.
- **Scope and limits:**
  - **Per server (`host:port`),** like server pins. One publisher per server
    suits `nbd --sign`, which signs every page. It rules out a mirror
    carrying several publishers' pages; that waits for a tool that serves
    pre-signed bundles.
  - **Only page bundles (`get`) are signed and pinned.** Data read with
    `read`, including a page's manifest `fetch` requests, is never signed,
    so a mirror can alter fetched data. The docs must say this.
  - **A 304 answer** keeps the publisher of the cached copy.
  - **Removing a server pin does not remove the publisher pin.** That gives
    continuity across a server key change: "the server's id changed; its
    pages are still signed by the pinned publisher".
  - **Nice to have:** when a new host serves a page signed by a publisher
    that is already pinned for another host, say "signed by the publisher of
    example.org" (a reverse lookup in `publishers`).
- **Lifecycle:**
  - **Unsigned to signed:** the first signed page pins.
  - **Signed to unsigned, or a new publisher key:** returning visitors are
    refused until they remove the line. For operators, turning on `--sign`
    is a one-way door, and the docs must say so.
- **Later:** publishers named in addresses. When this comes, use the
  userinfo part, not a query: `parse_url` has no query handling, and
  relative links inherit userinfo.

## Rotation

Rotation stays manual for both server ids and publishers:

1. publish the new id in DNS next to the old one;
2. switch the server over;
3. returning visitors with a pin remove its line.

The version byte in frame 1 leaves room for a later "the old key vouches for
the new id" record that could repin clients automatically.

## Migration summary

| Who | What changes |
| --- | --- |
| Server operators | `nbd` creates `nbd.id` on first NB/3 start and prints the new id and DNS record. Update DNS (`v=nb3; id=`), addresses and manifests. Delete the old `nbd.key` when convenient; it is never served. |
| Browser users | One trust-on-first-use visit per server, and fresh site storage. `known_hosts` is no longer written; `servers` and `publishers` are new. |
| Pages | Rebuild manifests that name keys with the server's id. |

## Test plan

- **Round trips:**
  - trust on first use;
  - an id from an address, from a pin, and from DNS, including a set of
    several ids;
  - pool reuse matched by id.
- **Server keys:** wrong key bytes, or a `D.pub` that doesn't match the
  expected id, refused before frame 1 is read.
- **Message two:** the wrong size, refused.
- **Frame 1:** a signature that is wrong in either half, over the wrong
  transcript, with the wrong `ctx`, or with the wrong label in `M`, refused.
  So is a frame that is missing, truncated, oversized, has the wrong version
  or is followed by junk, and one replayed from another connection.
- **A changed ML-KEM ciphertext:** refused.
- **The client writes no bytes** between message one and a verified frame 1.
  Check this on the test pipe.
- **NB/2 peers** in both directions, and other mode bytes: refused.
- **Fixed vector:** the `id` derivation and the signed message `M`, checked
  against OpenSSL as in Phase 2. A whole-handshake vector isn't possible,
  because ML-KEM randomness cannot be injected.
- **Key files:**
  - `nbd.id` is created exclusively;
  - a bare-hex or legacy `nbd.key` is refused, and the file is untouched;
  - an unreadable file stops `nbd`;
  - the legacy `nbd.key` is excluded from serving.
- **DNS:** a `v=nb1` record is ignored and a `v=nb3` set is honoured.
- **Pins:**
  - `known_hosts` is never written;
  - the first NB/3 visit to a host with a legacy pin shows the message;
  - `servers` and `publishers` survive an older `nb` (it doesn't touch them).
- **Browser messages:** the right one for each `pinned_from` on
  `.Key_Mismatch`.
- **Publisher pins:**
  - the first pin;
  - the same publisher;
  - another publisher, refused;
  - unsigned on a pinned server, refused;
  - a 304;
  - a pin made while a page was loading.
- **Benchmarks:** the server's handshake rate before and after, as mean and
  p99.

## Review outcomes

What each review changed from the first draft:

| Change | Opus | Fable |
| --- | --- | --- |
| Option E: NNpsk2 with the composite signing key; no static X25519; no legacy-pin upgrade path | | proposed |
| Server public key in message two (in the transcript, hybrid-encrypted); only signatures in frame 1 | ✓ | ✓ |
| `ctx` and `id` in the signed message; algorithm-named id label | ✓ | ✓ (`ctx`) |
| Cost corrected: ≈ 3.6× today's server handshake, not 10×; no amplification; p99 matters | ✓ | ✓ |
| Server writes message two before signing | ✓ | |
| Storage origin keyed by identity: called out (fresh storage under E) | ✓ | ✓ |
| New pin file instead of typed `known_hosts` lines | ✓ | ✓ |
| `.Key_Mismatch` UI mapping; drop the NK single-key special case | ✓ | |
| Tagged key file; bare hex refused | | ✓ |
| `v=nb1` ignored; `v=nb3` for NB/3 | ✓ (ignore) | ✓ |
| Publisher pin limits documented: mirrors, unsigned `read` data, one-way `--sign` | ✓ | ✓ |
| Cross-host publisher recognition; publisher pin survives a server pin change | ✓ | |
| Fingerprint display: 16 / 26 / full | ✓ | ✓ |
| Version byte in frame 1 for future rotation | ✓ | |
| Connection limits as a separate change (PR #10) | defer | now |
| Legacy `nbd.key` kept excluded from serving | (found while revising) | |
