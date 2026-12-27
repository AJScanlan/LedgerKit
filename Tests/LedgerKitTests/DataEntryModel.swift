import Foundation
import FoundationModels
import UniformTypeIdentifiers

// A model that produces a `Transcript.DataEntry`, which `ScriptedLanguageModel`
// cannot: `Script` has no step for it, and one test does not justify new public
// API in `Understudy`.

/// Whether the running OS has `Transcript.Entry.data`, added in 27.2.
///
/// Pair it with `.enabled(if:)`, for the reason ``foundationModelsAvailable``
/// gives: an older system must report *skipped*, not a green tick.
let dataEntriesAvailable: Bool = {
    if #available(macOS 27.2, iOS 27.2, visionOS 27.2, watchOS 27.2, *) { true } else { false }
}()

/// Answers every prompt with text, a data entry, then more text.
///
/// The entry sits between the two halves so that a driver which mishandled it
/// could lose or reorder the text on either side.
@available(macOS 27.2, iOS 27.2, visionOS 27.2, watchOS 27.2, *)
@available(tvOS, unavailable)
struct DataEntryModel: LanguageModel {

    static let halves = ["before ", "after"]
    static let payload = Data(#"{"marker":"data-entry"}"#.utf8)

    let capabilities = LanguageModelCapabilities([])
    let executorConfiguration = Executor.Configuration()

    /// The opt-in Apple requires before a model may produce an entry of this type.
    nonisolated(nonsending) func supportsDataEntryType(_ type: UTType) async throws -> Bool {
        type == .json
    }

    struct Executor: LanguageModelExecutor {

        struct Configuration: Hashable, Sendable {}

        init(configuration: Configuration) throws {}

        func prewarm(model: DataEntryModel, transcript: Transcript) {}

        func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: DataEntryModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            await channel.send(.response(action: .appendText(halves[0], segmentID: nil, tokenCount: 1)))
            await channel.send(.data(action: .update(contentType: .json, content: payload)))
            await channel.send(.response(action: .appendText(halves[1], segmentID: nil, tokenCount: 1)))
        }
    }
}
