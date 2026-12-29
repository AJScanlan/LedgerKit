import Foundation
import Testing
@testable import LedgerKit

// The schema that can hold sealed values (SPEC §9.1, "Physical shape"), and the
// promise that moving a 0.1.0 store onto it costs nothing. Nothing is sealed yet.
//
// `RawDatabase` reads and edits the files, because LedgerKit's own reader is one
// of the things on trial. Every test that opens the fixture goes through
// `migrate(_:)`, which first requires the new columns: without that, "the bytes
// did not change" would pass on a store that was never migrated.

@Suite("Store migration — a 0.1.0 store")
struct StoreMigrationTests {

    @Test("every event keeps its exact bytes, its text type and its key")
    func migrationKeepsPlaintextBytes() throws {
        try withStoreFile { url in
            let events = """
                SELECT conversation_id, sequence, schema_version, payload
                FROM events ORDER BY conversation_id, sequence
                """
            let before = try RawDatabase(url).rows(events)
            try migrate(url)
            let file = try RawDatabase(url)
            let after = try file.rows(events)

            #expect(after == before)
            // 55 rows in the fixture, so neither side is vacuously empty.
            #expect(before.count == 55)
            #expect(after.allSatisfy { row in
                if case .text = row[3] { true } else { false }
            })
            // Plaintext rows claim no key.
            #expect(try file.rows("SELECT 1 FROM events WHERE key_id IS NOT NULL OR seal_version IS NOT NULL").isEmpty)
            // A rebuilt table loses its indexes unless they are made again. The
            // list still sorts correctly without this one, only slower.
            #expect(try file.indexes(on: "conversations").contains("conversations_by_last_event"))
        }
    }

    @Test("a title that looks like a number is still the same text")
    func numericTitlesStayText() throws {
        try withStoreFile { url in
            let titles = "SELECT id, created_at, title, last_event_at FROM conversations ORDER BY rowid"
            do {
                // No fixture title looks like a number, so three are renamed
                // before the store migrates.
                try RawDatabase(url).execute("""
                    UPDATE conversations SET title =
                        CASE rowid WHEN 1 THEN '2026' WHEN 2 THEN '007' WHEN 3 THEN '1e3' ELSE title END
                    """)
            }
            let before = try RawDatabase(url).rows(titles)
            #expect(before.prefix(3).map { $0[2] } == ["2026", "007", "1e3"].map { .text(Data($0.utf8)) })

            try migrate(url)
            #expect(try RawDatabase(url).rows(titles) == before)
        }
    }

    @Test("every table is still STRICT")
    func tablesStayStrict() throws {
        try withStoreFile { url in
            try migrate(url)
            // `ANY` keeps a value as written only in a STRICT table. In any other
            // it converts text that looks like a number.
            let strict = try RawDatabase(url).rows("""
                SELECT name FROM pragma_table_list
                WHERE strict = 1 AND name IN ('events', 'conversations', 'snapshots') ORDER BY name
                """)
            #expect(strict == ["conversations", "events", "snapshots"].map { [.text(Data($0.utf8))] })
        }
    }

    @Test("every conversation, and the list, reads as it did before")
    func migratedStoreReadsTheSame() async throws {
        let fixtures = try PlaintextStoreFixture.all()
        #expect(fixtures.count == 7)

        try await withStoreFile { url in
            try migrate(url)
            let store = try SQLitePersistenceStore(.sqlite(at: url))

            for fixture in fixtures {
                let expected = fold(fixture.rows, for: fixture.conversation)
                let events = try await store.events(in: fixture.conversation, from: 1)
                #expect(events == fixture.rows, "\(fixture.name) loaded differently")
                // The path an app takes, through the checkpoint where there is
                // one. Whether the migration kept or dropped it, the state holds.
                let state = try await store.foldedState(of: fixture.conversation)
                #expect(state == expected, "\(fixture.name) reduced differently")
            }

            let expectedList = try fixtures.reversed().map { fixture in
                let first = try #require(fixture.records.first)
                let last = try #require(fixture.records.last { $0.payload.updatesIndex })
                return ConversationSummary(
                    id: fixture.conversation,
                    createdAt: first.timestamp,
                    title: fold(fixture.rows, for: fixture.conversation).title,
                    lastEventAt: last.timestamp
                )
            }
            #expect(try await store.conversationSummaries() == expectedList)
        }
    }

    @Test("an event payload of the wrong type costs that row and nothing else", arguments: WrongPayload.all)
    func wrongTypedPayloadIsQuarantined(_ wrong: WrongPayload) async throws {
        let fixture = try #require(try PlaintextStoreFixture.all().first { $0.name == "ordinaryTurn" })
        // A delta, because losing one orphans no other row: whatever residue
        // appears is this row's own.
        let damaged = Int64(5)
        guard case .decoded(let event) = fixture.rows[4], case .deltaAppended = event.payload else {
            Issue.record("row \(damaged) of ordinaryTurn is no longer a delta")
            return
        }

        try await withStoreFile { url in
            try migrate(url)
            do {
                let file = try RawDatabase(url)
                // The constraints exist to stop this write. Switched off, it
                // stands in for a damaged file or another program's edit.
                try file.execute("PRAGMA ignore_check_constraints = ON")
                try file.execute("""
                    UPDATE events SET payload = \(wrong.expression)
                    WHERE conversation_id = '\(fixture.conversation)' AND sequence = \(damaged)
                    """)
            }

            let store = try SQLitePersistenceStore(.sqlite(at: url))
            let events = try await store.events(in: fixture.conversation, from: 1)
            let residue = fold(events, for: fixture.conversation).residue

            #expect(residue == [ExpectedDiagnostic(damaged, .undecodableEnvelope)])
            #expect(events.filter { $0.sequence != damaged } == fixture.rows.filter { $0.sequence != damaged })
        }
    }

    @Test(
        "a title of the wrong type is listed as untitled, and the list still loads",
        arguments: ["42", "x'FFFE00'", "CAST(title AS BLOB)"]
    )
    func wrongTypedTitleIsListedAsNil(_ wrong: String) async throws {
        try await withStoreFile { url in
            try migrate(url)
            let before = try await SQLitePersistenceStore(.sqlite(at: url)).conversationSummaries()
            let damaged = try #require(before.first { $0.title != nil })
            do {
                let file = try RawDatabase(url)
                try file.execute("PRAGMA ignore_check_constraints = ON")
                try file.execute("UPDATE conversations SET title = \(wrong) WHERE id = '\(damaged.id)'")
            }

            let after = try await SQLitePersistenceStore(.sqlite(at: url)).conversationSummaries()
            let expected = before.map { summary in
                summary.id != damaged.id ? summary : ConversationSummary(
                    id: summary.id,
                    createdAt: summary.createdAt,
                    title: nil,
                    lastEventAt: summary.lastEventAt
                )
            }
            #expect(after == expected)
        }
    }

    /// A payload no plaintext store writes.
    struct WrongPayload: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let expression: String

        static let all = [
            WrongPayload(testDescription: "an integer", expression: "42"),
            WrongPayload(testDescription: "a blob that is not UTF-8", expression: "x'FFFE00'"),
            // The bytes are right and only the type is wrong. A loader that lets
            // the database library turn blobs into strings would accept it.
            WrongPayload(testDescription: "a blob of valid JSON", expression: "CAST(payload AS BLOB)"),
        ]
    }
}

@Suite("Store migration — half-sealed rows")
struct SealedRowShapeTests {

    @Test("the database refuses a row whose type, key ID and seal version disagree", arguments: RowShape.refused)
    func halfSealedRowsAreRefused(_ shape: RowShape) throws {
        try withStoreFile { url in
            try migrate(url)
            let file = try RawDatabase(url)
            let failure = #expect(throws: RawDatabase.Failure.self) { try file.execute(shape.insert) }
            // The exact code, so that a missing column or a mistyped statement
            // cannot pass for a refusal.
            #expect(failure?.code == RawDatabase.checkFailed, "\(failure?.description ?? "accepted")")
        }
    }

    @Test("it accepts every whole row, sealed or plaintext", arguments: RowShape.accepted)
    func wholeRowsAreAccepted(_ shape: RowShape) throws {
        try withStoreFile { url in
            try migrate(url)
            try RawDatabase(url).execute(shape.insert)
        }
    }

    /// One row to insert, given as SQL literals.
    struct RowShape: Sendable, CustomTestStringConvertible {
        let table: String
        let value: String
        let keyID: String
        let sealVersion: String

        var testDescription: String { "\(table): \(value), key \(keyID), seal \(sealVersion)" }

        var insert: String {
            switch table {
            case "events":
                """
                INSERT INTO events (conversation_id, sequence, schema_version, payload, key_id, seal_version)
                VALUES ('new', 1, 1, \(value), \(keyID), \(sealVersion))
                """
            case "conversations":
                """
                INSERT INTO conversations (id, created_at, last_event_at, title, key_id, seal_version)
                VALUES ('new', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', \(value), \(keyID), \(sealVersion))
                """
            default:
                """
                INSERT INTO snapshots
                    (conversation_id, reducer_version, schema_version, up_to_sequence, payload, key_id, seal_version)
                VALUES ('new', 1, 1, 1, \(value), \(keyID), \(sealVersion))
                """
            }
        }

        private static let text = "'plain'"
        private static let blob = "x'00FF'"
        private static let key = "'k'"

        static let accepted = [
            RowShape(table: "events", value: text, keyID: "NULL", sealVersion: "NULL"),
            RowShape(table: "events", value: blob, keyID: key, sealVersion: "1"),
            RowShape(table: "conversations", value: text, keyID: "NULL", sealVersion: "NULL"),
            RowShape(table: "conversations", value: blob, keyID: key, sealVersion: "1"),
            // Untitled, in either kind of store: there is nothing to seal.
            RowShape(table: "conversations", value: "NULL", keyID: "NULL", sealVersion: "NULL"),
            // A snapshot is a blob either way, so only its key columns can disagree.
            RowShape(table: "snapshots", value: blob, keyID: "NULL", sealVersion: "NULL"),
            RowShape(table: "snapshots", value: blob, keyID: key, sealVersion: "1"),
        ]

        static let refused = [
            RowShape(table: "events", value: blob, keyID: key, sealVersion: "NULL"),
            RowShape(table: "events", value: text, keyID: "NULL", sealVersion: "1"),
            RowShape(table: "events", value: text, keyID: key, sealVersion: "1"),
            RowShape(table: "events", value: blob, keyID: "NULL", sealVersion: "NULL"),
            RowShape(table: "events", value: "42", keyID: "NULL", sealVersion: "NULL"),
            RowShape(table: "conversations", value: blob, keyID: key, sealVersion: "NULL"),
            RowShape(table: "conversations", value: text, keyID: "NULL", sealVersion: "1"),
            RowShape(table: "conversations", value: text, keyID: key, sealVersion: "1"),
            RowShape(table: "conversations", value: blob, keyID: "NULL", sealVersion: "NULL"),
            RowShape(table: "conversations", value: "NULL", keyID: key, sealVersion: "1"),
            RowShape(table: "snapshots", value: blob, keyID: key, sealVersion: "NULL"),
            RowShape(table: "snapshots", value: blob, keyID: "NULL", sealVersion: "1"),
        ]
    }
}

// MARK: - Harness

/// Runs `body` on a throwaway copy of the 0.1.0 store.
private func withStoreFile(_ body: (URL) throws -> Void) throws {
    let directory = try copyOfStoreFile()
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory.appendingPathComponent("ledger.sqlite"))
}

private func withStoreFile(_ body: (URL) async throws -> Void) async throws {
    let directory = try copyOfStoreFile()
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory.appendingPathComponent("ledger.sqlite"))
}

/// A new directory holding a copy of the 0.1.0 store as `ledger.sqlite`. The caller
/// deletes it.
func copyOfStoreFile() throws -> URL {
    let original = try #require(
        Bundle.module.url(forResource: "ledger-0.1.0", withExtension: "sqlite", subdirectory: "Stores")
    )
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ledgerkit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: original, to: directory.appendingPathComponent("ledger.sqlite"))
    return directory
}

/// Opens the store with today's code and closes it again, then requires that
/// all three tables gained the columns a sealed row needs.
private func migrate(_ url: URL) throws {
    _ = try SQLitePersistenceStore(.sqlite(at: url))
    let file = try RawDatabase(url)
    for table in ["events", "snapshots", "conversations"] {
        let columns = try file.columns(of: table)
        try #require(
            columns.contains("key_id") && columns.contains("seal_version"),
            "\(table) was not migrated: \(columns)"
        )
    }
}
