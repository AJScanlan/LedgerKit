import Foundation

/// One conversation as a sequence of `Sendable` values, current first, with no
/// main actor anywhere (SPEC §11, rev 13).
///
/// ```swift
/// for await conversation in try await store.updates(of: convo.id) {
///     render(conversation)   // .streaming partials included
/// }
/// // Here only if the conversation was deleted, or this task was cancelled.
/// ```
///
/// Make one with ``ConversationStore/updates(of:mapping:)``. It is the same view
/// ``ConversationProjection`` publishes, computed by the same reconciliation, for a
/// consumer that is not SwiftUI: a domain layer, a widget timeline, a test.
///
/// ## Newest wins
///
/// One element is buffered, and a newer one replaces it. A consumer that is slower
/// than the stream skips intermediate states and **never the latest**, so it cannot
/// fall behind. That loses nothing a reader needs, because every element is a whole
/// conversation rather than a change to apply (D47's argument, one layer out).
/// Consecutive elements are never equal.
///
/// ## How it ends
///
/// By itself, only when the conversation is **deleted**: deletion is irreversible
/// (§9), so the sequence finishes normally. If deletion lands while a final change
/// is still being read, that change is not delivered — there is nothing left to
/// show it in. Otherwise it ends when its consumer stops: cancelling the iterating
/// task, or dropping the sequence, releases the store subscription.
///
/// It never throws. A failed read that is not deletion keeps the last value and
/// waits for the next change, exactly as the projection does: stale, never wrong.
///
/// One consumer per sequence. Call ``ConversationStore/updates(of:mapping:)`` again
/// for a second reader.
public struct ConversationUpdates: AsyncSequence, Sendable {

    public typealias Element = Conversation
    public typealias Failure = Never

    /// Iterates a ``ConversationUpdates``.
    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate var base: AsyncStream<Conversation>.Iterator

        public mutating func next() async -> Conversation? {
            await base.next()
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async -> Conversation? {
            await base.next(isolation: actor)
        }
    }

    private let stream: AsyncStream<Conversation>

    /// The task that folds notifications into elements. Internal so a test can
    /// wait for it to finish rather than hoping it has (the parked-point
    /// discipline, §10.4).
    let feed: Task<Void, Never>

    fileprivate init(stream: AsyncStream<Conversation>, feed: Task<Void, Never>) {
        self.stream = stream
        self.feed = feed
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: stream.makeAsyncIterator())
    }
}

extension ConversationStore {

    /// Watches one conversation without the main actor: the conversation as it is
    /// now, then each new state as it happens, including streaming text.
    ///
    /// The subscription is live when this returns, so no change made after the call
    /// is missed. See ``ConversationUpdates`` for buffering and how the sequence
    /// ends.
    ///
    /// The work runs off the main actor and off this store's actor: notifications
    /// are folded into elements on the global executor, and reading the log hops
    /// onto the store only for the read.
    ///
    /// - Parameters:
    ///   - conversation: The conversation to watch.
    ///   - mapping: §8's error → affordance table, applied at classification time,
    ///     as on ``ConversationProjection``.
    /// - Returns: The conversation's states, current first.
    /// - Throws: ``LedgerError/unknownConversation(_:)`` if it does not exist, or a
    ///   persistence failure.
    public nonisolated func updates(
        of conversation: ConversationID,
        mapping: RecoverabilityMapping = .default
    ) async throws -> ConversationUpdates {
        // **Subscribe first, read second** — the projection's rule, for its reason:
        // a change landing between the two is buffered rather than lost. If the
        // read throws, `notifications` is dropped here and its `onTermination`
        // ends the subscription.
        let notifications = await notifications()
        let attached = LiveConversation(
            folded: try await foldedState(of: conversation),
            storeLive: await liveSet(of: conversation),
            mapping: mapping
        )

        let (stream, continuation) = AsyncStream<Conversation>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let first = attached.rendered
        continuation.yield(first)

        // Created in a nonisolated context, so it runs on the global executor
        // rather than on this actor or the caller's.
        let feed = Task { [store = self] in
            var state = attached
            var last = first
            feeding: for await notification in notifications {
                guard notification.conversation == conversation else { continue }
                switch notification {
                case .delta(_, let generation, let partial):
                    state.record(partial, for: generation)
                case .changed:
                    do {
                        let fresh = try await store.foldedState(of: conversation)
                        state.repull(fresh, storeLive: await store.liveSet(of: conversation))
                    } catch LedgerError.unknownConversation {
                        break feeding   // deleted under the read: same as `.deleted`
                    } catch {
                        continue        // stale, never wrong; the next change retries
                    }
                case .deleted:
                    break feeding
                }
                let rendered = state.rendered
                guard rendered != last else { continue }
                last = rendered
                continuation.yield(rendered)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in feed.cancel() }
        return ConversationUpdates(stream: stream, feed: feed)
    }
}
