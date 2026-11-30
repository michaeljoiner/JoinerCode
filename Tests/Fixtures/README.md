# Shared wire fixtures

Written by the Swift encoders and checked by the Swift, Rust and Kotlin tests. Do not edit by hand.
Regenerate after changing a wire type or a sample in `Tests/JoinerRemoteKitTests/WireFixtures.swift`:

```
JOINER_WRITE_FIXTURES=1 scripts/with-build-lock.sh xcrun swift test --filter FixtureTests
scripts/with-build-lock.sh xcrun swift test --filter FixtureTests
```

The second run must pass. `FixtureTests` fails when a file is stale, when a `Command`, `ServerEvent` or
`RemoteMessage` case has no line (`WireCases.swift` maps every case through a switch with no default, so a
new case does not compile until it is listed), or when a line does not survive decode and encode.

## wire.tsv

One `name<TAB>value` per line, no header. The first 62 lines are the old Android
`Apps/Android/app/src/test/resources/fixtures.tsv`, same names and values, so Android can switch files.
One exception: `push.sealed` now seals sorted-key JSON so the bytes are fixed. The nonce and the decrypted
content are the same as the old line; only the key order inside differs.

| Prefix | Value |
|---|---|
| `command.` | a `CommandEnvelope` as JSON |
| `event.` | a `ServerEvent` as JSON |
| `remote.` | a `RemoteMessage` as JSON (the body of a `0x01` frame) |
| `model.<Type>` | one model value as JSON (`model.<Type>.<variant>` for another shape). Some are arrays, the way the daemon sends that reply payload |
| `page.`, `imageData`, `filePreview` | older model names Android already used (`ReadableTurnsPage`, `ReadableImageData`, `FilePreview`) |
| `pairing.qr`, `pairing.qrMac`, `pairing.qrWindows` | the QR text: `JCPAIR1:` and base64url without padding of the sorted-key JSON `{exp, hosts, key, name, os?, port, secret, v}` |
| `pairing.code` | six digits for the handshake hash `00 03 06 ... 5d` (byte i is i*3 mod 256) |
| `pairing.fingerprint`, `pairing.computerID` | the computer id of the key `00 01 ... 1f` (see `noise/README.md`) |
| `push.key` | the push key used below, standard base64 |
| `push.sealed` | the sealed `"e"` field of a push (`model.PushContent` sealed with `push.key`) |
| `push.alertPayload` | a whole APNs alert body with `"aps"`, `"e"` and the computer id `"c"`, keys sorted |

JSON is UTF-8 with sorted keys, slashes not escaped, dates in ISO 8601 (whole seconds, `Z`) and `Data` as
standard base64. A nil optional is left out. Compare as parsed JSON, not as text.

## noise/

Noise handshake transcripts and encrypted frame samples with fixed keys. See `noise/README.md`.
