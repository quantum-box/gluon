# Cryptographic review brief

For a reviewer who has not seen Gluon before. It says what the cryptography is meant to do, how it is built, and where we want a second opinion. The other design records in this folder are in Japanese; this page stands on its own.

No outside expert has reviewed Gluon yet. Until that has happened, it is a trial version for replaceable secrets only.

## The system in one paragraph

Gluon is a local password vault for macOS. One background helper (the agent) holds the vault. A window, a browser extension, an AutoFill extension and a command (`vlt`) ask it for single values. There is no account, and the app does not sync or share, so the stored vault uses no public-key cryptography. (A sync layer exists as a trial that no app uses; see "Not part of this review".) The core is written in Rust; the agent is Swift and calls it through one narrow C interface.

## What it should guarantee

| # | Goal |
| --- | --- |
| G1 | Whoever holds a copy of the vault file or a backup learns nothing about the contents except what is listed under "Visible" below, unless they guess the master password or have the recovery code. |
| G2 | Whoever can rewrite the vault file cannot make Gluon accept an altered, swapped, removed or invented item. |
| G3 | An older copy of the vault file is refused, as long as the checkpoint kept outside it (in the keychain) is intact. |
| G4 | A save that was reported as done is not lost by a crash or a power cut, and a crash alone never locks the owner out. |
| G5 | After all keys are replaced (`rotate`), someone who knows every old password, code and key cannot read or forge what is saved later. |

**Attacker for G1 to G5:** reads and writes the vault file and backups at will, at any time, and knows the source code. Does not control the running agent or the kernel.

**Visible:** number of items, number of changes, identifiers, format numbers, and a coarse size for items above 1 KiB.

**Known and accepted:** a weak password can be guessed offline. Rolling back the file and the keychain checkpoint together is not noticed. A stolen password or recovery code together with a copy of the file from that time exposes the root key, and with it later secrets too, until `rotate`. An unlocked Mac that has been taken over is lost.

## Construction (format version 1, suite 1)

All keys are 256 bits. Randomness is the operating system's, with no fallback.

```mermaid
flowchart TD
  P["Master password"] -->|"Argon2id, then HKDF"| PS["Password slot"]
  R["Recovery secret, 256 random bits"] -->|HKDF| RS["Recovery slot"]
  PS -->|unwraps| ROOT["Root key, random"]
  RS -->|unwraps| ROOT
  ROOT -->|"HKDF item-wrap"| IW["Item wrapping key"]
  ROOT -->|"HKDF manifest-wrap"| MW["Manifest wrapping key"]
  IW -->|unwraps| IK["Key of one item, random"]
  IK -->|unwraps| CK["Key of one revision, random"]
  CK -->|opens| C["Item contents, padded"]
  MW -->|unwraps| MK["Key of one manifest, random"]
  MK -->|opens| M["Manifest: digests of everything"]
```

**Password.** Argon2id v1.3, m = 64 MiB, t = 3, p = 4, 16-byte random salt, used on the bytes exactly as typed (no Unicode normalisation). The app refuses fewer than 12 characters or a zxcvbn score below 3.

**Key derivation.** HKDF-SHA256 with a fixed salt label. `info` is canonical CBOR over a label, format version, suite, usage, owner ID, vault ID, root epoch and slot ID (empty where there is none).

**Sealing.** The one construction for every wrapped key and every payload (`Key::seal` in `vault-crypto`):

```text
k_enc = HKDF-SHA256(salt = "vlt-v1-seal", ikm = k, info = "encrypt")
k_com = HKDF-SHA256(salt = "vlt-v1-seal", ikm = k, info = "commit")
nonce = 24 random bytes
ct    = XChaCha20-Poly1305(k_enc, nonce, aad, plaintext)      (tag is its last 16 bytes)
com   = HMAC-SHA256(k_com, CBOR([nonce, tag, aad]))           (all 32 bytes)
stored: nonce, com, ct
```

`com` is checked in constant time before decryption. This follows the idea of CTX ([Chan and Rogaway, 2022](https://eprint.iacr.org/2022/1260)) but is not CTX: the original tag is kept, and the commitment is an HMAC under a derived key.

**Associated data.** Canonical CBOR over a label, format version, suite, a purpose number, owner ID and vault ID, followed by fields of that purpose:

| Purpose | Further fields |
| --- | --- |
| Root key under password | root epoch, slot ID, KDF number, salt |
| Root key under recovery secret | root epoch, slot ID |
| Item key | item ID, item epoch, key ID |
| Revision key, item contents | the fields of the item key, revision ID, revision key ID, schema |
| Manifest key, manifest | root epoch, commit ID, sequence, digest of the previous manifest, schema |

**Manifest.** Lists, for every item, its IDs and the SHA-256 digests of its two envelopes, and holds the digest of the bootstrap (the slots). Each save writes a new manifest that names the one before it. Digests are domain-separated by object kind.

**Checkpoint.** The identity and manifest digest last accepted, kept in the data-protection keychain. On opening, the current manifest must be that one, or lead back to it through at most four authenticated parent links. The four allow for keychain writes lost in a power cut.

**Padding.** Item contents are padded to 1 KiB, and above that by Padmé. The manifest is not padded.

**Encoding.** A strict subset of CBOR. Any value has one accepted encoding.

**Recovery code.** `VLT1-` and 58 characters of Crockford base32: 256 secret bits and a 32-bit check value, SHA-256 of a label and the secret, truncated. The app saves it as a PDF and reads the file back before it registers the code.

**Key replacement (`rotate`).** Builds a complete new vault with new IDs, root key, item keys, password and recovery code next to the old one, reopens it both ways, compares every item, announces it in the checkpoint, renames it into place, then confirms the checkpoint.

**Unlocking with Touch ID.** After a password unlock, the two wrapping keys (never the root key) are sealed under a random device secret, and stay in the agent's memory. That secret is sealed with AES-GCM under a key agreed between a throwaway P-256 key and a Secure Enclave key that needs the owner's fingerprint. On the Mac, nothing of this is stored on disk. It ends after 14 days, five failures, a change of fingerprints, or a restart. On an iPhone, which ends its programs at any time, the sealed keys and the sealed secret are stored together in the keychain, for this device only, and survive a restart; the other limits are the same. On Android the secret is encrypted to an RSA-2048 key (OAEP) in the hardware keystore, usable once per fingerprint or face, and the checkpoint is a plain file in the app’s own folder, so it catches accidents only ([0011](adr/0011-phone-vault.md), in Japanese).

**Approval from a phone (optional).** Left out of the app unless it is built with a relay address. The Mac shows a 256-bit secret as a QR code; letters through an untrusted relay are sealed with ChaCha20-Poly1305 under keys derived from it. A yes is made with ECDH between a hardware-held P-256 key in the phone and a one-time key of the Mac, over the exact bytes of the question. While the vault is locked, the agent keeps the device secret sealed for the phone's key, in memory only.

**Primitives.** RustCrypto `argon2`, `chacha20poly1305`, `hkdf`, `sha2`; `getrandom`; `zeroize`. Swift side: CryptoKit. Versions are pinned in [Cargo.toml](../Cargo.toml).

## Where we want your opinion

In order of importance.

1. **The sealing construction.** Is it a sound committing AEAD for this use? Is there any harm in keeping the original tag, in the key split, or in what the HMAC covers? The HMAC covers the tag, not the ciphertext, so whoever knows the key could make two ciphertexts with the same commitment; the digests in the manifest cover whole envelopes. Is that enough?
2. **The key hierarchy and the associated data.** Is anything missing, ambiguous or reusable across purposes, slots, vaults or format versions?
3. **Manifest, checkpoint and parent links.** Can a storage attacker get an old or mixed state accepted? Is it reasonable to follow four links? What does an attacker gain by replaying backups, and by stopping `rotate` at chosen moments?
4. **Replacing keys.** Does G5 hold in the code, including what stays in SQLite's free pages and journals?
5. **Password hardening.** Are the Argon2id settings and the password policy adequate for a file that may be attacked offline for years? Should the format carry a stronger profile from the start?
6. **Recovery.** One secret that opens everything, kept by the owner as a PDF: is the trade-off sound, and is it stated honestly?
7. **The ProVerif model.** It was written by hand. Does it match the code, and does it ask the right questions?
8. **Touch ID.** Does keeping the sealed wrapping keys in memory weaken anything above?
9. **Implementation.** Parsing of untrusted files, error handling, clearing of memory, timing, and use of the libraries.

Only if the wider scope is agreed: the phone protocol above, including pairing (what can someone do who photographs the QR code and answers first?), and the boundary between the Swift agent, its callers and Rust.

### Not part of this review

Syncing between devices is a trial: a Rust core ([`crates/vault-sync`](../crates/vault-sync/src)), its public-key part ([`hybrid.rs`](../crates/vault-crypto/src/hybrid.rs), behind the feature `hybrid`; the app contains it, but has no screen that uses it) and a server ([`sync/`](../sync)) that runs as a trial, only for secrets that can be replaced. It uses MLDSA65-Ed25519-SHA512 signatures and HPKE with X-Wing. It leaves the stored format described here unchanged. Its format may still change, so we would have it reviewed separately, before any real secret is synced. The design is in [ADR 0008](adr/0008-sync.md), in Japanese. If something in the construction above would make sync unsafe later, we would like to hear it now.

## Where to look

| Part | Code |
| --- | --- |
| Keys, sealing, password hashing, recovery code | [`crates/vault-crypto`](../crates/vault-crypto/src) |
| Associated data, envelopes, encoding, padding | [`crates/vault-format`](../crates/vault-format/src) |
| Creating, unlocking, saving, backups, rescue, replacing keys | [`crates/vault-protocol`](../crates/vault-protocol/src) |
| Checkpoint in the keychain | [`crates/vault-platform`](../crates/vault-platform/src) |
| SQLite storage of sealed objects | [`crates/vault-store`](../crates/vault-store/src) |
| Fixed numbers and labels | [`crates/vault-types/src/format.rs`](../crates/vault-types/src/format.rs) |
| Touch ID | [`crates/vault-protocol/src/device.rs`](../crates/vault-protocol/src/device.rs), [`apple/AgentCore/Enrolment.swift`](../apple/AgentCore/Enrolment.swift) |
| Phone (wider scope) | [`apple/PhoneLink`](../apple/PhoneLink), [`apple/AgentCore/Phone.swift`](../apple/AgentCore/Phone.swift), [`relay/worker.js`](../relay/worker.js) |
| ProVerif models | [`verification/proverif`](../verification/proverif) |

The first six crates are about 5,200 lines with their inline tests, not counting `hybrid.rs`. `unsafe` is forbidden everywhere except in `vault-ffi`.

```bash
cargo test --workspace
```

```bash
verification/run.sh
```

The second one needs Kani, Verus and ProVerif under `.tools`; [ci.yml](../.github/workflows/ci.yml) shows the versions and how to install them. `vectors/v1` holds a sample vault, checkpoint, backup and recovery code with dummy contents.

## What has been checked so far

- **ProVerif:** the design, with storage under the attacker's control, for G1, G2 and G5. Weakened copies of the model (no contexts and no digests, or an old password, code or item key reused) fail as expected.
- **Verus and Kani:** the rule that accepts or refuses a vault state, for any history; the parser and the recovery code, for bounded sizes.
- **Tests:** exhaustive small sequences of crashes and rollbacks, killed processes, and simulated power cuts.
- **Not checked:** timing side channels, a real power cut, and whether the models match all of the code.

## What we hope to receive

Findings with severity and a concrete way to fix each one, a retest of the fixes, and a plain statement of what was and was not covered. The review is done against one commit that we fix together at the start. The format can still change: a new suite or format number can be added, and `rotate` moves a vault to it.
