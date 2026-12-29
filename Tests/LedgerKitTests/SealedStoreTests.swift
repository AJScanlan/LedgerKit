import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import LedgerKit

// Sealed stores (SPEC §9.1): what reaches disk, what is refused, and what a missing
// key does. Deleting and overwriting are the next slice's.
//
// `RawDatabase` reads and damages the files, because LedgerKit's own reader is on
// trial. A test that damages a value first requires it to be sealed. Without that,
// "the damaged value was rejected" could pass on a store that never sealed it.

@Suite("Sealed stores", .timeLimit(.minutes(1)))
struct SealedStoreTests {

    // MARK: What reaches disk

    @Test("no content is readable in the files")
    func noPlaintextAtRest() async throws {
        let markers = ["marker-title", "marker-instructions", "marker-message", "marker-reply"]

        /// The markers found in the bytes of the database and both sidecars, read
        /// while the store is open and the sidecars still exist.
        func leaks(from configuration: PersistenceConfiguration, at url: URL) async throws -> [String] {
            let store = try ConversationStore(persistence: configuration)
            let id = try await store.createConversation(title: markers[0]).id
            try await store.setInstructions(markers[1], in: id)
            try await store.send(markers[2], in: id, using: ScriptedDriver(saying: markers[3]))

            // The content is really there, in all three tables.
            let conversation = try await store.conversation(id)
            #expect(conversation.title == markers[0])
            #expect(conversation.activeMessages.last?.state == .complete(MessageContent(text: markers[3])))
            for table in ["events", "snapshots", "conversations"] {
                #expect(try RawDatabase(url).count(table) > 0, "\(table) is empty")
            }

            let files = try ["", "-wal", "-shm"].map { try Data(contentsOf: URL(fileURLWithPath: url.path + $0)) }
            return withExtendedLifetime(store) {
                markers.filter { marker in files.contains { $0.range(of: Data(marker.utf8)) != nil } }
            }
        }

        try await withStoreURL { url in
            let found = try await leaks(from: .sqlite(at: url), at: url)
            #expect(found == markers, "the search itself is broken")
        }
        try await withStoreURL { url in
            let found = try await leaks(from: .sqlite(at: url, keys: InMemoryKeys()), at: url)
            #expect(found == [])
        }
    }

    @Test("each value seals to the bytes another AES-GCM implementation makes")
    func sealBytesMatchTheSpec() throws {
        let vectors = try SealVector.all()
        #expect(vectors.map(\.value) == ["event", "snapshot", "title"])

        for vector in vectors {
            let sealed = try ValueSeal.seal(
                Data(vector.plaintext.utf8),
                for: try vector.place,
                in: ConversationID(vector.conversation),
                under: ConversationKey(
                    id: ConversationKeyID(vector.keyID),
                    key: SymmetricKey(data: try bytes(fromHex: vector.key))
                ),
                nonce: AES.GCM.Nonce(data: try bytes(fromHex: vector.nonce))
            )
            #expect(hex(sealed) == vector.sealed, "\(vector.value)")
        }
    }

    /// `sealBytesMatchTheSpec` checks the seal alone. This checks that the store
    /// gives it the right place, key and plaintext: a store that bound every event to
    /// the wrong sequence would still read its own rows back.
    @Test("stored values open with the authenticated data in the SPEC")
    func storedValuesCarryTheSpecSeal() async throws {
        let log = Corpus.multiTurn.log
        let snapshot = try Snapshot(encoding: fold(Array(log.rows.prefix(5)), for: log.conversation), upTo: 5)

        /// Two appends, because the second one's sequences start from what is stored.
        func write(to configuration: PersistenceConfiguration) async throws {
            let store = try SQLitePersistenceStore(configuration)
            _ = try await store.append(Array(log.records.prefix(5)), to: log.conversation)
            _ = try await store.append(Array(log.records.dropFirst(5)), to: log.conversation)
            try await store.save(snapshot)
        }

        try await withStoreURL { plainURL in
            try await withStoreURL { sealedURL in
                let keys = InMemoryKeys()
                keys.prepareKey(for: log.conversation)
                try await write(to: .sqlite(at: plainURL))
                try await write(to: .sqlite(at: sealedURL, keys: keys))

                let key = try #require(keys.storedKey(for: log.conversation))
                let (plain, sealed) = (try RawDatabase(plainURL), try RawDatabase(sealedURL))
                var nonces: [Data] = []

                func check(_ kind: String, value: String, numbers: [String], in table: String) throws {
                    let columns = ([value] + numbers).joined(separator: ", ")
                    let query = "SELECT \(columns), key_id, seal_version FROM \(table) ORDER BY rowid"
                    let expected = try plain.rows(query)
                    let actual = try sealed.rows(query)
                    #expect(actual.count == expected.count)

                    for (row, plainRow) in zip(actual, expected) {
                        guard case .blob(let combined) = row[0], row[numbers.count + 1] != .null else {
                            Issue.record("\(kind): stored in plaintext")
                            return
                        }
                        #expect(row[numbers.count + 1] == .text(Data(key.id.uuid.uuidString.utf8)))
                        #expect(row[numbers.count + 2] == .integer(1))

                        let integers = try row[1...].prefix(numbers.count).map { value in
                            guard case .integer(let number) = value else { throw UnexpectedColumn() }
                            return String(number)
                        }
                        let fields = ["ledgerkit.seal.1", kind, log.conversation.uuid.uuidString, key.id.uuid.uuidString]
                        let opened = try AES.GCM.open(
                            AES.GCM.SealedBox(combined: combined),
                            using: key.key,
                            authenticating: Data((fields + integers).map { $0 + "\n" }.joined().utf8)
                        )
                        #expect(opened == plainRow[0].bytes, "\(kind): not the bytes a plaintext store writes")
                        nonces.append(combined.prefix(12))
                    }
                }

                try check("event", value: "payload", numbers: ["schema_version", "sequence"], in: "events")
                try check(
                    "snapshot",
                    value: "payload",
                    numbers: ["schema_version", "reducer_version", "up_to_sequence"],
                    in: "snapshots"
                )
                try check("title", value: "title", numbers: [], in: "conversations")

                // Ten events, a snapshot and a title, each with a nonce of its own.
                #expect(Set(nonces).count == 12)
            }
        }
    }

    // MARK: Reading it back

    /// P1 and P3 over a sealed store (SPEC §10.8): sealing is invisible above the
    /// loader.
    @Test("every corpus log folds the same from a sealed store, at every checkpoint")
    func corpusReducesTheSameWhenSealed() async throws {
        // `empty` has no rows, so it has nothing to seal.
        let fixtures = Corpus.all.filter { $0.log.isStoreReplayable && !$0.log.rows.isEmpty }
        #expect(fixtures.count == 7)

        for fixture in fixtures {
            let log = fixture.log
            let whole = log.folded()
            try await withStoreURL { url in
                let keys = InMemoryKeys()
                keys.prepareKey(for: log.conversation)
                let store = try SQLitePersistenceStore(.sqlite(at: url, keys: keys))

                let appended = try await store.append(log.records, to: log.conversation)
                try requireSealed(url, "events")
                #expect(try await store.events(in: log.conversation, from: 1) == appended.map(LoadedEvent.decoded))

                let replayed = try await store.loadedFold(of: log.conversation)
                #expect(replayed.state == whole, "\(fixture.name): replay from genesis")
                #expect(replayed.snapshotSequence == 0)

                for row in log.rows {
                    let prefix = log.rows.filter { $0.sequence <= row.sequence }
                    try await store.saveSnapshot(of: fold(prefix, for: log.conversation), upTo: row.sequence)
                    let resumed = try await store.loadedFold(of: log.conversation)
                    #expect(resumed.state == whole, "\(fixture.name): resumed at \(row.sequence)")
                    // A checkpoint that was discarded would give the same state.
                    #expect(resumed.snapshotSequence == row.sequence, "\(fixture.name): checkpoint not used")
                }
                try requireSealed(url, "snapshots")
            }
        }
    }

    // MARK: Values that were moved or altered

    @Test("a moved or altered event costs that event", arguments: Tampering.ofEvents)
    func movedOrAlteredValuesAreRejected(_ tampering: Tampering) async throws {
        try await withTamperedStore(.event, tampering) { store, contents in
            let events = try await store.events(in: contents.log.conversation, from: 1)

            #expect(
                fold(events, for: contents.log.conversation).residue
                    == [ExpectedDiagnostic(Contents.damagedSequence, .undecodableEnvelope)]
            )
            #expect(
                events.filter { $0.sequence != Contents.damagedSequence }
                    == contents.log.rows.filter { $0.sequence != Contents.damagedSequence }
            )
        }
    }

    @Test("a moved or altered snapshot is discarded, and the load still succeeds", arguments: Tampering.ofSnapshots)
    func movedOrAlteredSnapshotsAreDiscarded(_ tampering: Tampering) async throws {
        try await withTamperedStore(.snapshot, tampering) { store, contents in
            let loaded = try await store.loadedFold(of: contents.log.conversation)
            // The checkpoint holds a title the log does not, so using it shows.
            #expect(loaded.state == contents.log.folded())
            #expect(loaded.snapshotSequence == 0)
        }
    }

    /// The control for the test above: left alone, the same checkpoint is used.
    @Test("an untouched snapshot is used")
    func untouchedSnapshotIsUsed() async throws {
        try await withTamperedStore(.snapshot, nil) { store, contents in
            let loaded = try await store.loadedFold(of: contents.log.conversation)
            #expect(loaded.state == contents.checkpoint)
        }
    }

    @Test("a title that will not open is listed as nil, and its row stays", arguments: Tampering.ofTitles)
    func movedOrAlteredTitlesAreListedAsNil(_ tampering: Tampering) async throws {
        try await withTamperedStore(.title, tampering) { store, contents in
            let list = try await store.conversationSummaries()
            let titles = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.title) })
            #expect(titles == [contents.log.conversation: nil, contents.other.conversation: Contents.otherTitle])
            #expect(list.allSatisfy { !$0.isKeyDestroyed })
        }
    }

    // MARK: Missing keys

    @Test(
        "a missing key throws its own error and writes nothing",
        arguments: InMemoryKeys.Missing.allCases, ["Valley folds", nil]
    )
    func missingKeyThrows(_ missing: InMemoryKeys.Missing, title: String?) async throws {
        try await withStoreURL { url in
            let keys = InMemoryKeys()
            let configuration = PersistenceConfiguration.sqlite(at: url, keys: keys)
            let warm = try ConversationStore(persistence: configuration)
            let id = try await warm.createConversation(title: title).id
            let other = try await warm.createConversation(title: "Other").id
            try await warm.send("q", in: id, using: ScriptedDriver(saying: "a"))
            let before = try RawDatabase(url).contents()

            keys.answer(missing, for: id)
            let error = missing.error(for: id)
            let cold = try ConversationStore(persistence: configuration)

            await #expect(throws: error) { try await cold.conversation(id) }
            await #expect(throws: error) { try await cold.setTitle("New", in: id) }
            // This store has the conversation folded in memory, so only the write
            // needs the key.
            await #expect(throws: error) { try await warm.setTitle("New", in: id) }
            #expect(try RawDatabase(url).contents() == before)

            switch missing {
            case .unavailable:
                await #expect(throws: error) { try await cold.conversationSummaries() }
            case .destroyed:
                let list = try await cold.conversationSummaries()
                let row = try #require(list.first { $0.id == id })
                #expect(row.title == nil)
                #expect(row.isKeyDestroyed)
                let otherRow = try #require(list.first { $0.id == other })
                #expect(otherRow.title == "Other")
                #expect(!otherRow.isKeyDestroyed)
            }

            // One conversation's key is that conversation's problem. And one that
            // never existed is unknown, though the provider has no key for it either.
            #expect(try await cold.conversation(other).title == "Other")
            await #expect(throws: LedgerError.unknownConversation(Fix.foreign)) {
                try await cold.conversation(Fix.foreign)
            }
        }
    }

    /// - Parameter evicted: Whether the store has also dropped its folded copy, so
    ///   the projection's next read needs the key too.
    @Test("a key lost mid-reply interrupts the reply", arguments: [false, true])
    @MainActor
    func keyLostMidReplyInterrupts(evicted: Bool) async throws {
        try await withStoreURL { @MainActor url in
            let keys = InMemoryKeys()
            let configuration = PersistenceConfiguration.sqlite(at: url, keys: keys)
            let store = try ConversationStore(
                persistence: configuration,
                deltaFlush: .flushing(every: .zero, orAfterCharacters: 1)
            )
            let id = try await store.createConversation(title: "Origami").id
            let projection = try await ConversationProjection(of: id, in: store)

            let paused = Latch()
            let sending = Task {
                try await store.send(
                    "q",
                    in: id,
                    using: ScriptedDriver([.delta("kept"), .pause(paused), .delta(" lost")])
                )
            }
            await paused.waitForArrival()
            // The genesis, the message, the start and the first flush.
            let flushed = 4
            try await spin(until: { (try? RawDatabase(url).count("events")) == flushed })
            try await spin(until: { @MainActor in projection.live.values.contains("kept") })

            keys.answer(.unavailable, for: id)
            if evicted { await store.evict(id) }
            await paused.release()

            let failure = await #expect(throws: LedgerError.self) { try await sending.value }
            #expect(failure == .keyUnavailable(id))
            #expect(try RawDatabase(url).count("events") == flushed, "a terminal was written")
            // Without that error nothing below can happen, and the waits would hang.
            guard failure != nil else { return }

            if evicted {
                // The failed flush asked for the key once. The projection's read is
                // the second refusal, and it must leave the view alone.
                try await spin(until: { keys.refusals >= 2 })
            } else {
                try await spin(until: { @MainActor in projection.live.isEmpty })
                #expect(projection.conversation.activeMessages.last?.state == .interrupted(partial: "kept"))
            }
            #expect(!projection.isDeleted)
            #expect(projection.conversation.title == "Origami")
            #expect(projection.conversation.activeMessages.count == 2)

            keys.answer(nil, for: id)
            let reopened = try await ConversationStore(persistence: configuration).conversation(id)
            #expect(reopened.activeMessages.last?.state == .interrupted(partial: "kept"))
            #expect(reopened.diagnostics.isEmpty)
        }
    }

    // MARK: Opening

    @Test("the wrong mode is refused, and nothing changes", arguments: Mismatch.allCases)
    func mismatchedModeIsRefused(_ mismatch: Mismatch) async throws {
        let directory = try copyOfStoreFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        var url = directory.appendingPathComponent("ledger.sqlite")
        var configuration = PersistenceConfiguration.sqlite(at: url, keys: InMemoryKeys())

        switch mismatch {
        case .plaintextFrom010:
            break
        case .plaintextMigrated:
            _ = try ConversationStore(persistence: .sqlite(at: url))
        case .sealed:
            url = directory.appendingPathComponent("sealed.sqlite")
            configuration = .sqlite(at: url)
            let store = try ConversationStore(persistence: .sqlite(at: url, keys: InMemoryKeys()))
            _ = try await store.createConversation(title: "Origami")
        }

        let before = try RawDatabase(url).contents()
        #expect(throws: LedgerError.encryptionMismatch) { try ConversationStore(persistence: configuration) }
        #expect(try RawDatabase(url).contents() == before)
    }

    @Test("one plaintext event does not lock the user out of a sealed store")
    func mixedStoreStillOpens() async throws {
        let log = Corpus.ordinaryTurn.log
        try await withStoreURL { url in
            let keys = InMemoryKeys()
            keys.prepareKey(for: log.conversation)
            do {
                let store = try SQLitePersistenceStore(.sqlite(at: url, keys: keys))
                _ = try await store.append(log.records, to: log.conversation)
            }
            try requireSealed(url, "events")

            // One plaintext row after the sealed ones, and one before them all by key
            // and by rowid, so the first row found can't decide for the store.
            var forged = log
            let planted = forged.append(.titleChanged("Forged"))
            let json = String(decoding: try WireJSON.encoder().encode(try #require(forged.records.last)), as: UTF8.self)
            for (rowid, conversation, sequence) in [("NULL", log.conversation, planted), ("-1", ConversationID(uuid(0)), 1)] {
                try RawDatabase(url).execute("""
                    INSERT INTO events (rowid, conversation_id, sequence, schema_version, payload)
                    VALUES (\(rowid), '\(conversation)', \(sequence), \(LedgerSchema.payloadVersion), '\(json)')
                    """)
            }

            #expect(throws: LedgerError.encryptionMismatch) { try ConversationStore(persistence: .sqlite(at: url)) }
            let reopened = try ConversationStore(persistence: .sqlite(at: url, keys: keys))
            let conversation = try await reopened.conversation(log.conversation)
            #expect(conversation.residue == [ExpectedDiagnostic(planted, .undecodableEnvelope)])
            #expect(conversation.title == log.folded().title)
        }
    }

    /// Its index row has no key ID, like a plaintext one, so the index can't say
    /// which kind of store this is.
    @Test("a sealed store whose only conversation is untitled reopens")
    func untitledStoreStillOpens() async throws {
        try await withStoreURL { url in
            let configuration = PersistenceConfiguration.sqlite(at: url, keys: InMemoryKeys())
            let id = try await ConversationStore(persistence: configuration).createConversation().id
            try requireSealed(url, "events")
            #expect(try RawDatabase(url).rows("SELECT title, key_id, seal_version FROM conversations")
                == [[.null, .null, .null]])

            let reopened = try ConversationStore(persistence: configuration)
            #expect(try await reopened.conversation(id).title == nil)
            #expect(try await reopened.conversationSummaries().map(\.id) == [id])
        }
    }

    @Test("an empty store takes the mode it is opened in")
    func emptyStoreTakesEitherMode() async throws {
        try await withStoreURL { url in
            _ = try ConversationStore(persistence: .sqlite(at: url))
            let sealed = try ConversationStore(persistence: .sqlite(at: url, keys: InMemoryKeys()))
            _ = try await sealed.createConversation(title: "Origami")
            try requireSealed(url, "events")
            try requireSealed(url, "conversations")
        }
    }

    // MARK: Creating

    @Test("a create that fails leaves no row, and no key it knows of", arguments: FailedCreate.allCases)
    func failedCreateLeavesNothing(_ failure: FailedCreate) async throws {
        try await withStoreURL { url in
            let creating = Mutex<Task<Conversation, any Error>?>(nil)
            let keys = InMemoryKeys(beforeCreating: {
                switch failure {
                case .createKeyThrows: throw FailingStore.Failure(reason: "no keychain today")
                case .createKeyIsCancelled: throw CancellationError()
                case .appendFails: break
                case .appendIsCancelled:
                    // Cancelled once the key exists or is about to, so what fails is
                    // the append. The handle is set just after the task starts.
                    while creating.withLock({ $0 }) == nil { await Task.yield() }
                    creating.withLock { $0?.cancel() }
                }
            })
            let store = try ConversationStore(persistence: .sqlite(at: url, keys: keys))
            if failure == .appendFails {
                try RawDatabase(url).execute("""
                    CREATE TRIGGER refuse BEFORE INSERT ON events
                    BEGIN SELECT RAISE(ABORT, 'no room today'); END
                    """)
            }

            let task = Task { try await store.createConversation(title: "Origami") }
            creating.withLock { $0 = task }
            let error = await #expect(throws: (any Error).self) { try await task.value }

            for table in ["events", "conversations", "snapshots"] {
                #expect(try RawDatabase(url).count(table) == 0, "\(table) has a row")
            }
            let id = try #require(keys.requests.first, "no key was asked for")
            #expect(keys.requests.count == 1)

            switch failure {
            case .createKeyThrows:
                #expect(error as? LedgerError == .keyUnavailable(id))
            case .createKeyIsCancelled:
                #expect(error is CancellationError)
            case .appendFails:
                guard case .persistenceFailure? = error as? LedgerError else {
                    Issue.record("threw \(String(describing: error))")
                    return
                }
                #expect(keys.destructions == [.init(conversation: id, taskWasCancelled: false)])
            case .appendIsCancelled:
                #expect(error is CancellationError)
                #expect(keys.destructions == [.init(conversation: id, taskWasCancelled: false)])
            }
        }
    }

    enum Mismatch: String, CaseIterable, Sendable {
        case plaintextFrom010, plaintextMigrated, sealed
    }

    enum FailedCreate: String, CaseIterable, Sendable {
        case createKeyThrows, createKeyIsCancelled, appendFails, appendIsCancelled
    }
}

// MARK: - Tampering

/// One way to move or alter a sealed value. Each keeps the row valid for the
/// table's `CHECK` constraints, so only the seal can catch it.
enum Tampering: String, CaseIterable, Sendable {
    /// Another value of the same kind and conversation. Events only.
    case fromAnotherSequence
    case fromAnotherConversation
    case fromAnotherConversationWithItsKeyID
    /// A value of another kind from the same conversation.
    case fromAnotherTable
    case otherSchemaVersion
    case otherReducerVersion
    case otherUpToSequence
    case otherKeyID
    case otherSealVersion
    case nonceByteFlipped
    case ciphertextByteFlipped
    case tagByteFlipped
    /// Shorter than a nonce and a tag.
    case cutShort
    case replacedWithPlaintext

    static let ofEvents = allCases.filter { ![.otherReducerVersion, .otherUpToSequence].contains($0) }
    static let ofSnapshots = allCases.filter { $0 != .fromAnotherSequence }
    static let ofTitles = allCases.filter {
        ![.fromAnotherSequence, .otherSchemaVersion, .otherReducerVersion, .otherUpToSequence].contains($0)
    }
}

/// What a tampering test's store holds: two conversations, each with six events, a
/// title and a checkpoint.
private struct Contents {

    enum Target {
        case event, snapshot, title
    }

    /// A delta, because losing one orphans no other row.
    static let damagedSequence = Int64(5)
    static let otherTitle = "Mountain folds"

    /// The conversation whose value is damaged.
    let log = Corpus.ordinaryTurn.log
    let other: Log
    /// What `log`'s checkpoint holds: its state, under a title that is not in the log.
    let checkpoint: FoldedState

    init() {
        func copy(to conversation: ConversationID, title: String) -> Log {
            var copy = Log(conversation)
            copy.append(.conversationCreated(title: title))
            for record in Corpus.ordinaryTurn.log.records.dropFirst() { copy.append(record.payload) }
            return copy
        }
        self.other = copy(to: Fix.foreign, title: Self.otherTitle)
        self.checkpoint = copy(to: log.conversation, title: "From the checkpoint").folded()
    }

    func write(to store: SQLitePersistenceStore, withCheckpoints: Bool) async throws {
        for log in [log, other] {
            _ = try await store.append(log.records, to: log.conversation)
        }
        guard withCheckpoints else { return }
        try await store.saveSnapshot(of: checkpoint, upTo: log.lastSequence)
        try await store.saveSnapshot(of: other.folded(), upTo: other.lastSequence)
    }

    func damage(_ target: Target, _ tampering: Tampering, in file: RawDatabase) throws {
        let (table, column, idColumn): (String, String, String) = switch target {
        case .event: ("events", "payload", "conversation_id")
        case .snapshot: ("snapshots", "payload", "conversation_id")
        case .title: ("conversations", "title", "id")
        }
        func row(of conversation: ConversationID) -> String {
            "\(idColumn) = '\(conversation)'" + (target == .event ? " AND sequence = \(Self.damagedSequence)" : "")
        }
        func other(_ column: String) -> String {
            "(SELECT \(column) FROM \(table) WHERE \(row(of: self.other.conversation)))"
        }
        func flipped(_ position: (Data) -> Int) throws -> String {
            let value = try file.rows("SELECT \(column) FROM \(table) WHERE \(row(of: log.conversation))")
            var bytes = try #require(value.first?.first?.bytes)
            bytes[position(bytes)] ^= 1
            return "\(column) = x'\(hex(bytes))'"
        }

        let change: String = switch tampering {
        case .fromAnotherSequence:
            """
            payload = (SELECT payload FROM events
                WHERE conversation_id = '\(log.conversation)' AND sequence = \(Self.damagedSequence - 1))
            """
        case .fromAnotherConversation:
            "\(column) = \(other(column))"
        case .fromAnotherConversationWithItsKeyID:
            "\(column) = \(other(column)), key_id = \(other("key_id"))"
        case .fromAnotherTable:
            switch target {
            case .event: "payload = (SELECT title FROM conversations WHERE id = '\(log.conversation)')"
            case .snapshot, .title:
                """
                \(column) = (SELECT payload FROM events
                    WHERE conversation_id = '\(log.conversation)' AND sequence = 1)
                """
            }
        case .otherSchemaVersion: "schema_version = schema_version + 1"
        case .otherReducerVersion: "reducer_version = reducer_version + 1"
        case .otherUpToSequence: "up_to_sequence = up_to_sequence - 1"
        case .otherKeyID: "key_id = '\(uuid(0xBAD).uuidString)'"
        case .otherSealVersion: "seal_version = seal_version + 1"
        case .nonceByteFlipped: try flipped { $0.startIndex }
        case .ciphertextByteFlipped: try flipped { $0.startIndex + 12 }
        case .tagByteFlipped: try flipped { $0.endIndex - 1 }
        case .cutShort: "\(column) = substr(\(column), 1, 20)"
        case .replacedWithPlaintext:
            "\(column) = \(try plaintext(of: target)), key_id = NULL, seal_version = NULL"
        }
        try file.execute("UPDATE \(table) SET \(change) WHERE \(row(of: log.conversation))")
    }

    /// The value a plaintext store would hold there, as a SQL literal.
    private func plaintext(of target: Target) throws -> String {
        switch target {
        case .event:
            let record = log.records[Int(Self.damagedSequence) - 1]
            return "'\(String(decoding: try WireJSON.encoder().encode(record), as: UTF8.self))'"
        case .snapshot:
            return "x'\(hex(try Snapshot(encoding: checkpoint, upTo: log.lastSequence).payload))'"
        case .title:
            return "'Forged'"
        }
    }
}

/// Writes ``Contents`` to a sealed store, damages one value, and opens it again.
private func withTamperedStore(
    _ target: Contents.Target,
    _ tampering: Tampering?,
    _ body: (SQLitePersistenceStore, Contents) async throws -> Void
) async throws {
    let contents = Contents()
    try await withStoreURL { url in
        let keys = InMemoryKeys()
        keys.prepareKey(for: contents.log.conversation)
        keys.prepareKey(for: contents.other.conversation)
        do {
            let store = try SQLitePersistenceStore(.sqlite(at: url, keys: keys))
            // Only the snapshot tests want one: a load that used it would never read
            // the damaged event.
            try await contents.write(to: store, withCheckpoints: target == .snapshot)
        }

        for table in ["events", "conversations"] + (target == .snapshot ? ["snapshots"] : []) {
            try requireSealed(url, table)
        }
        if let tampering {
            let file = try RawDatabase(url)
            let before = try file.contents()
            try contents.damage(target, tampering, in: file)
            #expect(try file.contents() != before, "nothing was damaged")
        }
        try await body(SQLitePersistenceStore(.sqlite(at: url, keys: keys)), contents)
    }
}

// MARK: - Seal vectors

/// One entry of `Seals/seal-v1.json`.
private struct SealVector: Decodable {
    let value: String
    let schemaVersion: Int?
    let reducerVersion: Int?
    let sequence: Int64?
    let upToSequence: Int64?
    let conversation: UUID
    let keyID: UUID
    let key: String
    let nonce: String
    let plaintext: String
    let sealed: String

    private enum CodingKeys: String, CodingKey {
        case value, sequence, conversation, key, nonce, plaintext, sealed
        case schemaVersion = "schema_version"
        case reducerVersion = "reducer_version"
        case upToSequence = "up_to_sequence"
        case keyID = "key_id"
    }

    var place: ValueSeal.Place {
        get throws {
            switch value {
            case "event":
                .event(schemaVersion: try #require(schemaVersion), sequence: try #require(sequence))
            case "snapshot":
                .snapshot(
                    schemaVersion: try #require(schemaVersion),
                    reducerVersion: try #require(reducerVersion),
                    upToSequence: try #require(upToSequence)
                )
            default:
                .title
            }
        }
    }

    static func all() throws -> [SealVector] {
        let url = try #require(
            Bundle.module.url(forResource: "seal-v1", withExtension: "json", subdirectory: "Seals")
        )
        return try JSONDecoder().decode([SealVector].self, from: Data(contentsOf: url))
    }
}

private struct UnexpectedColumn: Error {}

private func hex(_ data: Data) -> String {
    data.map { byte in
        let digits = String(byte, radix: 16)
        return digits.count == 1 ? "0" + digits : digits
    }.joined()
}

private func bytes(fromHex text: String) throws -> Data {
    let digits = Array(text)
    return Data(try stride(from: 0, to: digits.count, by: 2).map { start in
        try #require(UInt8(String(digits[start..<start + 2]), radix: 16))
    })
}

// MARK: - Harness

/// Runs `body` with a path for a new store, in a directory of its own.
private func withStoreURL(
    isolation: isolated (any Actor)? = #isolation,
    _ body: (URL) async throws -> Void
) async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ledgerkit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory.appendingPathComponent("ledger.sqlite"))
}

/// Stops the test unless every value in `table` is a sealed blob.
private func requireSealed(_ url: URL, _ table: String) throws {
    let column = table == "conversations" ? "title" : "payload"
    let file = try RawDatabase(url)
    let plaintext = try file.count("\(table) WHERE key_id IS NULL OR typeof(\(column)) <> 'blob'")
    try #require(try file.count(table) > 0, "\(table) is empty")
    try #require(plaintext == 0, "\(table) holds \(plaintext) values that are not sealed")
}

extension RawDatabase {

    /// - Parameter source: What follows `FROM`: a table, and a `WHERE` if wanted.
    fileprivate func count(_ source: String) throws -> Int {
        guard case .integer(let count)? = try rows("SELECT COUNT(*) FROM \(source)").first?.first else {
            throw UnexpectedColumn()
        }
        return Int(count)
    }

    /// The schema and every row of every table, for "nothing changed".
    fileprivate func contents() throws -> [[[Value]]] {
        let tables = try rows("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")
            .compactMap { $0.first?.bytes }
            .map { String(decoding: $0, as: UTF8.self) }
        return try [rows("SELECT type, name, sql FROM sqlite_schema ORDER BY type, name")]
            + tables.map { try rows("SELECT * FROM \($0) ORDER BY rowid") }
    }
}

extension RawDatabase.Value {

    fileprivate var bytes: Data? {
        switch self {
        case .text(let bytes), .blob(let bytes): bytes
        case .null, .integer, .real: nil
        }
    }
}
