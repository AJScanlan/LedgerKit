import CryptoKit
import Foundation
import Synchronization
@testable import LedgerKit

/// A ``ConversationKeyProvider`` for tests (SPEC §9.1): keys in a dictionary, and
/// answers a test can change at a moment it picks.
final class InMemoryKeys: ConversationKeyProvider {

    /// Why a conversation has no key to give.
    enum Missing: String, CaseIterable, Sendable {
        case unavailable, destroyed

        func error(for conversation: ConversationID) -> LedgerError {
            switch self {
            case .unavailable: .keyUnavailable(conversation)
            case .destroyed: .keyDestroyed(conversation)
            }
        }
    }

    /// One call to ``destroyKey(for:)``.
    struct Destruction: Equatable {
        let conversation: ConversationID
        /// A real provider writes to disk or the keychain here, and a cancelled task
        /// can make that throw. So LedgerKit must not call from one.
        let taskWasCancelled: Bool
    }

    private struct State {
        var keys: [ConversationID: ConversationKey] = [:]
        var missing: [ConversationID: Missing] = [:]
        var requests: [ConversationID] = []
        var destructions: [Destruction] = []
        var refusals = 0
    }

    private let state = Mutex(State())
    private let beforeCreating: @Sendable () async throws -> Void

    /// - Parameter beforeCreating: Runs inside ``createKey(for:)`` before there is a
    ///   key. If it throws, so does the call.
    init(beforeCreating: @escaping @Sendable () async throws -> Void = {}) {
        self.beforeCreating = beforeCreating
    }

    /// Conversations LedgerKit asked for a new key for, in order.
    var requests: [ConversationID] { state.withLock { $0.requests } }
    var destructions: [Destruction] { state.withLock { $0.destructions } }
    /// Lookups answered with ``Missing``.
    var refusals: Int { state.withLock { $0.refusals } }

    /// The key itself, whatever ``key(for:)`` would answer now.
    func storedKey(for conversation: ConversationID) -> ConversationKey? {
        state.withLock { $0.keys[conversation] }
    }

    /// Makes a key ahead of time, for tests that append through the persistence seam.
    /// They write a genesis with an identifier of their own, and whether the seam or
    /// the store asks for a new key is not theirs to decide.
    func prepareKey(for conversation: ConversationID) {
        state.withLock { $0.keys[conversation] = Self.makeKey() }
    }

    /// Makes every lookup for this conversation answer `missing`, or the key again
    /// for `nil`.
    func answer(_ missing: Missing?, for conversation: ConversationID) {
        state.withLock { $0.missing[conversation] = missing }
    }

    func createKey(for conversation: ConversationID) async throws -> ConversationKey {
        state.withLock { $0.requests.append(conversation) }
        try await beforeCreating()
        return state.withLock { state in
            let key = state.keys[conversation] ?? Self.makeKey()
            state.keys[conversation] = key
            return key
        }
    }

    func key(for conversation: ConversationID) async -> ConversationKeyLookup {
        state.withLock { state in
            switch state.missing[conversation] {
            case .unavailable:
                state.refusals += 1
                return .unavailable
            case .destroyed:
                state.refusals += 1
                return .destroyed
            case nil:
                // This provider always knows, so no key means there will never be one.
                return state.keys[conversation].map { .available($0) } ?? .destroyed
            }
        }
    }

    func destroyKey(for conversation: ConversationID) async throws {
        let destruction = Destruction(conversation: conversation, taskWasCancelled: Task.isCancelled)
        state.withLock { state in
            state.destructions.append(destruction)
            state.keys[conversation] = nil
        }
    }

    private static func makeKey() -> ConversationKey {
        ConversationKey(id: ConversationKeyID(UUID()), key: SymmetricKey(size: .bits256))
    }
}
