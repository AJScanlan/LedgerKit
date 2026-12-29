# Store files from past releases

Whole database files, each written by the release it is named after. They prove
that a schema migration keeps the bytes a user already has. `StoreMigrationTests`
opens a copy of each one with today's code.

**Never regenerate or edit a file here.** A test that fails against one has found a
migration that loses data. Fix the migration.

| File | Holds |
|---|---|
| `ledger-0.1.0.sqlite` | The seven `Corpus/frozen/0.1.0` logs a store can express, each as its own conversation: 55 plaintext events. `multiTurn` also has a checkpoint at sequence 5 |

`PlaintextStoreFixture.swift` defines the contents. The file was written on
2026-12-28 by the `0.1.0` tag's own library code, built with Xcode 27.3. To make one
for a later release, check out its tag, add `PlaintextStoreFixture.swift` and this
test to `Tests/LedgerKitTests/`, then run it with `LEDGERKIT_STORE_FIXTURE` set to
the output path:

```swift
import Foundation
import Testing
@testable import LedgerKit

@Suite struct MakeStoreFixture {
    @Test func make() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["LEDGERKIT_STORE_FIXTURE"])
        let store = try SQLitePersistenceStore(.sqlite(at: URL(fileURLWithPath: path)))
        for fixture in try PlaintextStoreFixture.all() {
            _ = try await store.append(fixture.records, to: fixture.conversation)
            guard fixture.name == PlaintextStoreFixture.checkpointed.name else { continue }
            let upTo = PlaintextStoreFixture.checkpointed.upTo
            let prefix = fixture.rows.filter { $0.sequence <= upTo }
            try await store.saveSnapshot(of: fold(prefix, for: fixture.conversation), upTo: upTo)
        }
    }
}
```

SQLite leaves an empty `-wal` file and a `-shm` file beside it. Check that the `-wal`
file is 0 bytes, then delete both.
