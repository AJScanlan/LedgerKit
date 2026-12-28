import Foundation
@testable import LedgerKit

/// What `Stores/ledger-0.1.0.sqlite` holds: every frozen `0.1.0` corpus fixture
/// the store can express, each as its own conversation.
///
/// The expectations come from `Corpus/frozen/0.1.0`, never from `Corpus.all`,
/// so a fixture added or changed later cannot move them. How the file was made
/// is in `Stores/README.md`, and this type built the records on that side too.
struct PlaintextStoreFixture {

    /// The corpus fixture this conversation replays.
    let name: String
    let conversation: ConversationID
    let records: [LedgerEvent.Record]

    /// The conversation that also has a checkpoint, and the sequence it covers.
    /// Rows follow it, so reading from the checkpoint has a suffix to replay.
    static let checkpointed = (name: "multiTurn", upTo: Int64(5))

    /// The rows as the store numbers them: contiguous from 1.
    var rows: [LoadedEvent] {
        records.enumerated().map { offset, record in
            .decoded(LedgerEvent(record: record, sequence: Int64(offset + 1)))
        }
    }

    /// In the order they were written, which is also oldest first.
    static func all() throws -> [PlaintextStoreFixture] {
        let directory = "\(CorpusFiles.frozen)/0.1.0"
        var fixtures: [PlaintextStoreFixture] = []

        for name in CorpusFiles.names(in: directory) {
            let data = try CorpusFiles.read(CorpusFiles.logFile(directory, name))
            let document = try JSONDecoder().decode(CorpusDocument.self, from: data)
            guard let records = document.storeReplayableRecords else { continue }

            // The corpus logs share one conversation and one start time. A store
            // needs them apart: by ID to be separate rows, and by time so the
            // list has an order to keep.
            let position = fixtures.count
            let conversation = ConversationID(uuid(0x1000 + position))
            fixtures.append(PlaintextStoreFixture(
                name: name,
                conversation: conversation,
                records: records.map { record in
                    LedgerEvent.Record(
                        id: record.id,
                        conversationID: conversation,
                        timestamp: record.timestamp.addingTimeInterval(Double(position) * 1_000),
                        payload: record.payload
                    )
                }
            ))
        }
        return fixtures
    }
}

extension CorpusDocument {

    /// The records, if a store could have written this log: gapless,
    /// single-stream, no byte-built rows, and opened by its genesis. The
    /// on-disk counterpart of `Log.isStoreReplayable`.
    fileprivate var storeReplayableRecords: [LedgerEvent.Record]? {
        var records: [LedgerEvent.Record] = []
        for (offset, row) in rows.enumerated() {
            guard case .event(let record) = row.content,
                  row.sequence == Int64(offset + 1),
                  record.conversationID == conversationID
            else { return nil }
            records.append(record)
        }
        guard let first = records.first, first.payload.isGenesis else { return nil }
        return records
    }
}
