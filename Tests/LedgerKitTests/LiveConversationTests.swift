import Foundation
import Testing
@testable import LedgerKit

// `LiveConversation`'s rules, deterministically. Each was found by a trace or a
// parallel-suite flake while it lived inside `@MainActor` `ConversationProjection`,
// where the only way to reach it was to open a scheduling window. Extracting it
// into a pure value type for rev 13 made it reachable without one: these tests
// hand it a fold and a live set and check what comes out, with no store, no
// task and no timing.
//
// ⚠️ The first test closes a gap that predates the extraction: deleting
// `record(_:for:)`'s terminal guard left the whole suite green on `main`
// (mutation-tested 2026-12-21), because the window it guards needs load to open.

@Suite("LiveConversation — the shared reconciliation")
struct LiveConversationTests {

    /// The 2026-09-28 fix: a `.delta` still in flight for a generation the fold
    /// has already ended must not re-enter the live set. If it did, the overlay
    /// would show a `.complete` message as `.streaming` again.
    @Test("a late delta for an ended generation is not recorded")
    func lateDeltaForAnEndedGenerationIsDropped() {
        var state = LiveConversation(folded: Log.withCompletedTurn().folded(), storeLive: [:], mapping: .default)

        state.record("A valley fold, late", for: Fix.genA)

        #expect(state.live.isEmpty)
        #expect(state.liveSetAnomalies == 0)
        #expect(state.rendered.messages[Fix.assistantA]?.state == .complete(MessageContent(text: "A valley fold")))
    }

    /// The `nil` half of the same guard: a generation this reader has not folded
    /// yet *must* record, or a just-started generation flashes `.interrupted`.
    @Test("a delta for a generation not yet folded is recorded")
    func deltaForAnUnfoldedGenerationIsRecorded() {
        var state = LiveConversation(folded: Log.withUserMessage().folded(), storeLive: [:], mapping: .default)

        state.record("early", for: Fix.genA)

        #expect(state.live == [Fix.genA: "early"])
    }

    /// The ordering rule: of two partials for one generation, the longer is the
    /// later (§7.3), so a stale shorter one never walks the text backwards.
    @Test("a shown partial never shortens")
    func partialNeverShortens() {
        var log = Log.withUserMessage()
        log.append(.generationStarted(generation: Fix.genA, message: Fix.assistantA, parent: Fix.userA, model: Fix.model))
        var state = LiveConversation(folded: log.folded(), storeLive: [Fix.genA: ""], mapping: .default)

        state.record("A valley fold", for: Fix.genA)
        state.record("A valley", for: Fix.genA)

        #expect(state.live[Fix.genA] == "A valley fold")
        #expect(state.rendered.messages[Fix.assistantA]?.state == .streaming(partial: "A valley fold"))
    }

    /// D50.3 at attach: a generation the store still holds `.running` but the log
    /// has ended (the wind-down window) is not live.
    @Test("attach drops a generation the log has already ended")
    func attachPrunesTheWindDownWindow() {
        let state = LiveConversation(
            folded: Log.withCompletedTurn().folded(),
            storeLive: [Fix.genA: "A valley fold"],
            mapping: .default
        )

        #expect(state.live.isEmpty)
        #expect(state.rendered.messages[Fix.assistantA]?.state == .complete(MessageContent(text: "A valley fold")))
    }
}
