# Noise vectors for jc-remote

These files pin the bytes the Swift side (`Sources/JoinerRemoteKit`) puts on the socket, so a Rust
`jc-remote` can be checked byte for byte. They are written by
`Tests/JoinerRemoteKitTests/FixtureTests.swift`, and that test fails when they are stale. Regenerate with:

```
JOINER_WRITE_FIXTURES=1 scripts/with-build-lock.sh xcrun swift test --filter FixtureTests
```

All hex is lowercase with no separators. All keys are fixed test keys, never used for anything real.

| File | What it holds |
|---|---|
| `ik.json` | `Noise_IK_25519_ChaChaPoly_SHA256`, mode 1, payloads "hello from phone" / "hello from mac", and two transport messages each way. The same handshake and payloads as the vectors in `NoiseVectorTests.swift`, which were made with the Python `noiseprotocol` 0.3.1 library, so this file is checked against an independent implementation. |
| `ikpsk2.json` | `Noise_IKpsk2_25519_ChaChaPoly_SHA256`, mode 2, same keys plus the PSK, same payloads. Also matches the Python vectors. Includes the six-digit pairing code. |
| `ikpsk2-pairing.json` | The pairing handshake as the phone really runs it: message 1 carries the phone's `PairingDeviceInfo` JSON, message 2 is empty. |
| `frames.json` | An IK handshake with empty payloads (what the phone sends on a normal connection), then six encrypted records through the real `SecureChannel`: `0x01` JSON frames both ways and `0x02` terminal frames. |

Fields in a transcript: `protocol`, `mode` (the mode byte), `prologue`, the four key pairs
(`initiatorStatic`, `responderStatic`, `initiatorEphemeral`, `responderEphemeral`, each `private` and
`public`), `psk` (absent for IK), `payload1`, `message1`, `frame1`, `payload2`, `message2`, `frame2`,
`handshakeHash`, `pairingCode` (pairing only), `responderComputerID`, and `transport`. Each transport entry
has `direction` (`initiatorToResponder` is phone to computer), `nonce`, `plaintext` and `ciphertext`
(ciphertext followed by the 16-byte tag, empty associated data).

The initiator is always the phone. The responder is the computer (the Mac's gateway today, `jc-gateway` on
Windows).

## Handshake

Noise revision 34 with X25519, ChaCha20-Poly1305 and SHA-256 (`Noise.swift`).

- Normal connections use IK: `<- s`, then `-> e, es, s, ss` and `<- e, ee, se`. The phone already knows the
  computer's static key from pairing.
- Pairing uses IKpsk2: the same, with `psk` at the end of message 2. The PSK is the 32-byte `secret` from
  the QR code.
- In a PSK handshake every `e` token also runs `MixKey(e.public)` after `MixHash(e.public)`, as the Noise
  spec requires.
- Protocol names are longer than 32 bytes, so `h` starts as SHA-256 of the name and `ck = h`.
- The prologue is the ASCII bytes `JoinerCode/1` followed by the mode byte: `4a6f696e6572436f64652f31 01`
  for normal, `... 02` for pairing. It is mixed in before the pre-message (the responder's static key).
- Cipher nonces are 12 bytes: four zero bytes, then the 64-bit counter little-endian.
- Encrypted handshake fields and transport messages use `h` as associated data during the handshake and
  empty associated data afterwards.
- `Split()` gives two keys: the first encrypts phone to computer, the second computer to phone. Each
  direction counts its own nonce from 0.
- Message 1 of IK is 32 (`e`) + 48 (encrypted `s`) + payload + 16 bytes. Message 2 is 32 (`e`) + payload +
  16 bytes.

## Handshake framing

Each handshake message travels as one plain frame: a 4-byte big-endian length, then the body. The length
is at most 65535.

- Frame 1 (phone to computer): body is the mode byte (`0x01` normal, `0x02` pairing) followed by message 1.
  The length counts the mode byte. `frame1` in each file is the whole thing.
- Frame 2 (computer to phone): body is message 2. `frame2` is the whole thing.

The responder reads the mode byte before anything else. In pairing mode with no open offer it closes the
connection without answering. A responder that does not know the phone's static key in normal mode
finishes the handshake and then sends `{"error":{"_0":"not paired"}}` (a `0x01` frame) in place of the
welcome.

## Transport records

After the handshake every logical message is split into records (`SecureChannel.send`):

```
record on the wire = length (4 bytes, big-endian) || ciphertext || tag (16 bytes)
record plaintext   = flag (1 byte) || chunk
```

- `flag` is `1` when more records of the same message follow and `0` on the last one.
- A chunk is at most 65000 bytes, so a record is at most 65000 + 1 + 16 = 65017 bytes. Readers refuse a
  length over 65535.
- A logical message is at most 16 MiB after reassembly. Readers refuse anything larger.
- Every record uses the next nonce of its direction, including continuation records.
- An empty message is one record whose plaintext is just the flag byte `00`.

In `frames.json` every sample fits in one record, so `record` is `00` followed by `frame`, and `wire` is the
length, ciphertext and tag of that record.

## Inner frames

The reassembled message is one frame (`RemoteMessage.swift`, `RemoteFrame`):

```
0x01 || JSON                                   a RemoteMessage
0x02 || n (1 byte) || session id (n bytes, UTF-8) || terminal bytes
```

- The JSON is UTF-8 with keys sorted, slashes not escaped, dates in ISO 8601 and `Data` as standard
  base64 (`JoinerWire.encoder`). Swift enums encode as `{"case":{"label":value}}`, with an unlabeled value
  under `_0` and an empty object for a case with no values (`{"pairingProof":{}}`). Readers must accept any
  key order.
- A session id longer than 255 bytes cannot be sent. The terminal bytes may be empty.
- An unknown first byte is an error.
- Event messages carry `seq`. `0` means not replayed (replies). A reader that cannot decode an event
  still reads its `seq` and moves past it.

## Pairing code and ids

- Pairing code: `SHA-256("JoinerCode pairing code" || handshakeHash)`, take the first 4 bytes as a
  big-endian `UInt32`, reduce mod 1 000 000 and print with six digits, zero padded.
- Fingerprint of a static public key: the first 8 bytes of `SHA-256(publicKey)` in hex, in groups of four
  separated by spaces (`630d cd29 66c4 3366`).
- Computer id: the fingerprint without spaces (`630dcd2966c43366`). A phone keeps each paired computer
  under this id (`PairedMac.id`) and every push carries it in the clear as `"c"`, so the computer must make
  it with the same function (`PairingCode.computerID`). `responderComputerID` in each file is this id for
  the responder's static key.

## Pushes

Not Noise, but the same Rust crate will need it. See `push.key`, `push.sealed` and `push.alertPayload` in
`../wire.tsv`.

- The push key is 32 bytes, given to the phone in `pairingAccepted`.
- `"e"` is standard base64 of the AES-256-GCM combined form: 12-byte nonce, ciphertext, 16-byte tag, no
  associated data. The plaintext is the `PushContent` JSON.
- `"c"` is the computer id above. Pushes from older Macs have no `"c"`, and then the phone tries every key.
- A silent removal push is `{"aps":{"content-available":1},"r":"<attention id>","c":"<computer id>"}`.
