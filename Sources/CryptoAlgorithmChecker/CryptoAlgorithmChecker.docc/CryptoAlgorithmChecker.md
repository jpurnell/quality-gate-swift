# ``CryptoAlgorithmChecker``

Reports classical and broken cryptography that no inventory entry accounts for.

## Overview

A project moving away from 256-bit elliptic-curve cryptography needs to know where it still uses
it, and which of those uses are there on purpose. This checker answers both. It finds the uses
by syntax, and it reads the exceptions from a file, `cryptography-inventory.json`, at the root
of the project being checked.

It is **report-only**. Every diagnostic is a note and the checker's status is always passed, so
it cannot change whether a run passes, with or without `--strict`. It is in the default set.

## Rules

| Rule ID | Reports | Severity |
|---|---|---|
| `crypto-algorithm.classical-curve` | `P256.Signing`, `P256.KeyAgreement`, `Curve25519.Signing` or `Curve25519.KeyAgreement`, in expression or type position, module-qualified or under `SecureEnclave`. Also SwiftSigning's fenced ES256: `DictatedES256Signer` as a type, an initializer call or the base of a member; `SignatureAlgorithm.ecdsaP256SHA256`; and a bare `.ecdsaP256SHA256` in a file that imports `SwiftSigning` or `SwiftSigningCrypto` | note |
| `crypto-algorithm.insecure-primitive` | Any member of `Insecure`, such as `Insecure.MD5` or `Insecure.SHA1` | note |
| `crypto-algorithm.tls-classical-group` | A `curves = [...]` assignment that lists `.x25519` or `.secp256r1`, once per group | note |
| `crypto-algorithm.tls-hybrid-missing` | A `curves = [...]` assignment that does not list `.x25519_MLKEM768` | note |
| `crypto-algorithm.rsa-key-size` | An `_RSA` key size below 3072 bits, where the size is written as a literal | note |
| `crypto-algorithm.inventory-malformed` | `cryptography-inventory.json` exists and could not be used, with the reason | note |
| `crypto-algorithm.coverage` | Files examined, findings reported, findings covered by the inventory | note |

`P384`, `P521`, `.secp384r1`, `.secp521r1` and RSA at 3072 or 4096 bits are not reported.

## What is examined

Every `.swift` file under the project root that the gate's source walk reaches, which leaves out
build output, git-ignored paths, nested packages and anything matched by `excludePatterns`.

Test code is not reported. A file is test code when any directory on its path is named `Tests`
or has a name ending in `Tests`: `Tests/AppTests/KeyTests.swift` and `AppUITests/Login.swift`
are, `Sources/App/KeyTests.swift` and `Sources/TestSupport/Keys.swift` are not.

## What the syntax can and cannot see

The checker reads one file at a time and resolves no types. That fixes what it can say:

- A name is matched as written. A `typealias` for `P256.Signing`, or a project type that happens
  to be called `Insecure`, is read by its spelling.
- `DictatedES256Signer` and `SignatureAlgorithm.ecdsaP256SHA256` are SwiftSigning's names, not
  swift-crypto's. A package that signs ES256 through them writes no `P256` type, so they are
  reported under the same rule and covered by an inventory entry in the same way. The message
  says the use is the fenced ES256 for a counterparty that dictates it. A bare `.ecdsaP256SHA256`
  is reported only where the file imports `SwiftSigning` or `SwiftSigningCrypto`, because a case
  name alone does not say whose enum it belongs to; the cost is that a bare case in a file that
  reaches the type through a re-export, or inside the `SwiftSigning` module itself, is not seen.
  Declaring a type of that name is not a use. A comment or a string that mentions a name is not
  one either.
- A `curves` assignment is judged only when its right-hand side is an array literal whose
  elements are all written as members (`.x25519` or `NIOTLSCurve.x25519`) and at least one is a
  group `NIOTLSCurve` defines. `curves = nil`, `curves = []`, `curves = preferred`, and a list
  holding a variable are not judged. The receiver's type is not checked.
- An RSA key size is judged when it is written at the call: `.bits2048`,
  `.init(bitCount: 2048)`, `KeySize(bitCount: 2048)` as a `keySize:` or `unsafeKeySize:`
  argument of an `_RSA` initialiser, or `_RSA.Signing.KeySize(bitCount: 2048)` anywhere. A size
  held in a variable, and a key loaded from PEM or DER, are not judged.

A use that is not judged is not reported and is not counted in the coverage note.

## The inventory

An exception is data, with an owner and a date after which it stops applying. There is no
comment that silences a finding.

```json
{
  "version": 1,
  "entries": [
    {
      "id": "apns-auth-key",
      "purpose": "APNs provider token",
      "algorithm": "ES256",
      "location": "provider key file, outside the repository",
      "verifier": "Apple",
      "dictatedBy": "Apple",
      "rotation": "manual, Apple developer portal",
      "owner": "PushPackage",
      "reviewBy": "2027-06-30",
      "sourcePatterns": ["Sources/PushPackageSender/Credentials.swift"]
    }
  ]
}
```

A finding in a file matched by an entry's `sourcePatterns` is covered by that entry, whichever
rule it falls under. Coverage is by file: an entry does not name a rule or a line, and its
`algorithm` field is a record for the reader, not something the checker compares.

### Patterns

A pattern is a path relative to the project root, with `/` separators, compared
case-sensitively, one path component at a time.

| Pattern | Matches |
|---|---|
| `Sources/App/Keys.swift` | That file |
| `Sources/App` or `Sources/App/` | Everything beneath that directory |
| `Sources/App/*.swift` | Swift files directly in `Sources/App`; `*` does not cross a `/` |
| `Sources/App/Key?.swift` | `?` is exactly one character |
| `Sources/**/Credentials.swift` | That file name at any depth under `Sources`, including directly in it |
| `Sources/App/**` | Everything beneath `Sources/App` |
| `**/*.swift` | Every Swift file |

A leading `./` is ignored. A pattern that starts with `/` matches nothing: the inventory is
committed, and an absolute path would describe one machine.

### When an entry stops covering

An entry covers through its `reviewBy` date, inclusive, in UTC. From the following day it no
longer covers, and each finding it used to cover is reported with a message naming the entry and
the date. A file matched by several entries is covered while any one of them is in date.

Because of this the checker's findings depend on the date as well as the tree, and it declares
`Hermeticity.temporal`. The clock is injected, so the tests hold it still.

### When the file is missing or wrong

| Situation | Result |
|---|---|
| No `cryptography-inventory.json` at the project root | Every use is reported; the message says there is no inventory |
| The file is not JSON, has a `version` other than `1`, or has no `entries` array | One `crypto-algorithm.inventory-malformed` note with the reason; every use is reported |
| An entry lacks a field, has an empty one, has a `reviewBy` that is not a real `YYYY-MM-DD` date, or has no `sourcePatterns` | The same: the note names the entry and the field, and the whole file is set aside |
| Two entries share an `id` | The same |
| `"entries": []` | Valid; covers nothing |

All ten fields of an entry are required. A file that is partly wrong is not partly used, so a
typing mistake cannot leave some exceptions in force while others quietly lapse.

Only the file at the project root is read. One elsewhere in the tree is ignored.

## Relation to `security.weak-crypto`

`safety`'s `security.weak-crypto` rule also reports MD5 and SHA-1, as an error where it is
enabled, and takes a `// Justification:` comment under its `justified` policy. This checker does
not replace it and does not read those comments. A use of `Insecure.MD5` can be reported by
both.

## Topics

### Essentials

- ``CryptoAlgorithmChecker/CryptoAlgorithmChecker``
