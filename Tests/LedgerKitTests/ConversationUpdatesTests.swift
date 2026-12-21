import Foundation
import Testing
@testable import LedgerKit

// Rev 13: `ConversationStore.updates(of:mapping:)`, the read side without the main
// actor. One test per numbered semantic in SPEC Appendix K, plus agreement with the
// projection, which is the property that justifies sharing `LiveConversation`.
//
// **Deliberately not `@MainActor`.** The point of the API is a consumer that has no
// main actor, so the suite consumes from the global executor the way such a
// consumer would. The one test that compares against `ConversationProjection` hops
// to the main actor for the projection's side only.
//
// Same async discipline as `ProjectionTests`: wait on the assertion's actual
// precondition, never on a proxy. Here that is easy to state, because newest-wins
// means a consumer that keeps pulling is guaranteed to see the latest value.

/// Pulls elements until one satisfies `predicate`, returning it.
///
/// Sound only because the sequence is newest-wins (semantic 5): intermediate
/// values may be skipped, but the latest never is, so a state the conversation
/// settles in is always eventually delivered.
private func next(
    from iterator: inout ConversationUpdates.AsyncIterator,
    where predicate: (Conversation) -> Bool
) async throws -> Conversation {
    while let conversation = await iterator.next() {
        if predicate(conversation) { return conversation }
        try Task.checkCancellation()
    }
    throw UpdatesEnded()
}

private struct UpdatesEnded: Error {}

private func lastState(_ conversation: Conversation) -> MessageState? {
    conversation.activeMessages.last?.state
}

@Suite("Updates — the conversation view without the main actor", .timeLimit(.minutes(1)))
struct ConversationUpdatesTests {

    /// Semantic 1: a conversation that does not exist has no first value to give.
    @Test("attaching to an unknown conversation throws")
    func unknownConversationThrows() async throws {
        let fixture = try StoreUnderTest()
        await #expect(throws: LedgerError.unknownConversation(Fix.foreign)) {
            _ = try await fixture.store.updates(of: Fix.foreign)
        }
    }

    /// Semantic 3: the first element is the conversation as of the call — the same
    /// value the store's one read verb returns when nothing is live.
    @Test("the first element is the current conversation")
    func firstElementIsCurrent() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation(title: "Origami")
        _ = try await fixture.store.send("q", in: convo.id, using: ScriptedDriver(saying: "Dublin"))

        var updates = try await fixture.store.updates(of: convo.id).makeAsyncIterator()
        let first = try #require(await updates.next())

        #expect(first == (try await fixture.store.conversation(convo.id)))
        #expect(lastState(first) == .complete(MessageContent(text: "Dublin")))
    }

    /// Semantic 2: the subscription is live when the call returns. Nothing is
    /// iterated until *after* the change has fully landed, so the only way to see
    /// it is a subscription that already existed.
    @Test("a change after the call returns is never missed")
    func liveWhenItReturns() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()

        let updates = try await fixture.store.updates(of: convo.id)
        _ = try await fixture.store.send("q", in: convo.id, using: ScriptedDriver(saying: "Dublin"))

        var iterator = updates.makeAsyncIterator()
        let seen = try await next(from: &iterator) { lastState($0) == .complete(MessageContent(text: "Dublin")) }
        #expect(seen.activeMessages.count == 2)
    }

    /// Semantic 4, the delta path: streamed text reaches the consumer as
    /// `.streaming` **ahead of the flush** — §7.4's two cadences, off the main actor.
    @Test("streaming arrives as .streaming with the exact text, ahead of the flush")
    func streamingAheadOfTheFlush() async throws {
        let fixture = try StoreUnderTest(deltaFlush: .flushing(every: .seconds(3600), orAfterCharacters: 1_000_000))
        let convo = try await fixture.store.createConversation()
        var iterator = try await fixture.store.updates(of: convo.id).makeAsyncIterator()

        let paused = Latch()
        let running = Task {
            _ = try await fixture.store.send(
                "q",
                in: convo.id,
                using: ScriptedDriver([.delta("A valley "), .delta("fold "), .delta("brings"), .pause(paused)])
            )
        }
        await paused.waitForArrival()

        let seen = try await next(from: &iterator) { lastState($0) == .streaming(partial: "A valley fold brings") }
        #expect(lastState(seen) == .streaming(partial: "A valley fold brings"))
        let flushed = fixture.written.contains { if case .deltaAppended = $0.payload { true } else { false } }
        #expect(!flushed, "no delta should have reached disk under this policy")

        await paused.release()
        _ = try await running.value
        _ = try await next(from: &iterator) { lastState($0) == .complete(MessageContent(text: "A valley fold brings")) }
    }

    /// Semantic 3, mid-generation: attaching while a generation streams shows it
    /// streaming from the first element, never the crash state.
    @Test("attaching mid-generation starts with .streaming, not .interrupted")
    func attachingMidGeneration() async throws {
        let fixture = try StoreUnderTest(deltaFlush: .flushing(every: .seconds(3600), orAfterCharacters: 1_000_000))
        let convo = try await fixture.store.createConversation()

        let paused = Latch()
        let running = Task {
            _ = try await fixture.store.send("q", in: convo.id, using: ScriptedDriver([.delta("half an ans"), .pause(paused)]))
        }
        await paused.waitForArrival()
        try await spin(until: { await fixture.store.liveSet(of: convo.id).values.contains("half an ans") })

        var iterator = try await fixture.store.updates(of: convo.id).makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(lastState(first) == .streaming(partial: "half an ans"))

        await paused.release()
        _ = try await running.value
    }

    /// Semantic 3, the window before the first word: a started generation with no
    /// text is `.streaming(partial: "")`. Same regression as the projection's M7
    /// Phase 3 flash, through the shared reconciliation.
    @Test("a started generation with no text yet is .streaming, never .interrupted")
    func startedButSilent() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()
        var iterator = try await fixture.store.updates(of: convo.id).makeAsyncIterator()

        let paused = Latch()
        let running = Task {
            _ = try await fixture.store.send("q", in: convo.id, using: ScriptedDriver([.pause(paused), .delta("eventually")]))
        }
        await paused.waitForArrival()

        let seen = try await next(from: &iterator) { $0.activeMessages.count == 2 }
        #expect(lastState(seen) == .streaming(partial: ""), "a running generation must never arrive as the crash state")

        await paused.release()
        _ = try await running.value
    }

    /// Semantic 6: deletion finishes the sequence normally — the loop simply ends.
    @Test("deletion ends the sequence")
    func deletionEnds() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()
        let updates = try await fixture.store.updates(of: convo.id)

        try await fixture.store.deleteConversation(convo.id)

        var count = 0
        for await _ in updates { count += 1 }
        #expect(count >= 1, "the attach-time value is still delivered before the end")
    }

    /// Semantic 7: cancelling the consumer ends the store subscription, so an
    /// abandoned stream stops costing anything without having to say so.
    @Test("cancelling the consumer releases the store subscription")
    func cancellationReleasesTheSubscription() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()
        #expect(await fixture.store.subscriptionCount == 0)

        let updates = try await fixture.store.updates(of: convo.id)
        #expect(await fixture.store.subscriptionCount == 1, "live when it returns")

        let consumer = Task {
            for await _ in updates {}
        }
        consumer.cancel()
        await consumer.value

        try await spin(until: { await fixture.store.subscriptionCount == 0 })
    }

    /// Semantic 5: newest-wins, and never the same value twice in a row. A consumer
    /// that does not pull while a whole generation streams finds **one** element
    /// waiting, the settled state, rather than a backlog of every intermediate.
    ///
    /// Ended with `finishNotifications()` rather than deletion, and the feed
    /// awaited before pulling: deletion can legitimately cut off a final change
    /// still being read (see `ConversationUpdates`), and pulling while the feed
    /// is still draining would make the count a race.
    @Test("a slow consumer finds only the newest state waiting")
    func newestWins() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()
        let updates = try await fixture.store.updates(of: convo.id)

        _ = try await fixture.store.send(
            "q",
            in: convo.id,
            using: ScriptedDriver([.delta("one "), .delta("two "), .delta("three")])
        )
        let settled = try await fixture.store.conversation(convo.id)
        await fixture.store.finishNotifications()
        await updates.feed.value

        var received: [Conversation] = []
        for await conversation in updates { received.append(conversation) }

        #expect(received == [settled], "one element waiting, and it is the latest")
    }

    /// Semantic 5's other half: no two consecutive elements are equal. Setting the
    /// same instructions twice appends two events and publishes two `.changed`,
    /// but only the first changes the conversation, so only the first may yield.
    ///
    /// ⚠️ The consumer pulls *between* the two changes, so the buffer is empty when
    /// the duplicate would be yielded. Awaiting the feed with both changes queued
    /// let newest-wins overwrite the duplicate, and the test passed with the
    /// dedupe deleted (mutation-tested).
    @Test("a change that alters nothing visible yields nothing")
    func noRepeats() async throws {
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()
        let updates = try await fixture.store.updates(of: convo.id)
        var iterator = updates.makeAsyncIterator()
        _ = try #require(await iterator.next())

        try await fixture.store.setInstructions("Be brief.", in: convo.id)
        let changed = try await next(from: &iterator) { $0.instructions == "Be brief." }

        try await fixture.store.setInstructions("Be brief.", in: convo.id)
        await fixture.store.finishNotifications()
        await updates.feed.value

        let after = await iterator.next()
        #expect(after == nil, "the second, identical state must not be yielded: \(String(describing: after?.instructions)) after \(String(describing: changed.instructions))")
    }

    /// Semantic 4, the whole claim: for the same inputs, the stream and the
    /// projection agree — including the mapping, which both apply at
    /// classification time.
    @Test("the stream and the projection agree, mapping included")
    func agreesWithTheProjection() async throws {
        var lenient = RecoverabilityMapping.default
        lenient.guardrailViolation = .retryable(after: .seconds(5))
        let fixture = try StoreUnderTest()
        let convo = try await fixture.store.createConversation()

        let projection = try await ConversationProjection(of: convo.id, in: fixture.store, mapping: lenient)
        var iterator = try await fixture.store.updates(of: convo.id, mapping: lenient).makeAsyncIterator()

        _ = try await fixture.store.send(
            "q",
            in: convo.id,
            using: ScriptedDriver([.delta("partial")], ending: .failed(.guardrailViolation))
        )
        let streamed = try await next(from: &iterator) {
            if case .failed = lastState($0) { true } else { false }
        }
        try await spin(until: { @MainActor in projection.conversation == streamed })

        guard case .failed(_, _, let recoverability) = lastState(streamed) else {
            Issue.record("expected a failed message")
            return
        }
        #expect(recoverability == .retryable(after: .seconds(5)), "the stream must classify with the mapping it was given")
    }
}
