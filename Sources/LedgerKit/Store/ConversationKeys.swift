import CryptoKit
import Foundation

/// Holds the keys of a sealed store (SPEC §9.1).
///
/// Custody is the app's. LedgerKit never stores, wraps or derives a key, and asks
/// for one each time it needs it.
public protocol ConversationKeyProvider: Sendable {

    /// Makes the key for a new conversation.
    ///
    /// Return only once the key is durable: a row sealed under a key that a crash
    /// then loses can never be read again.
    func createKey(for conversation: ConversationID) async throws -> ConversationKey

    /// Looks up a conversation's key.
    ///
    /// Answer ``ConversationKeyLookup/destroyed`` only when no key can ever exist
    /// again. If unsure, answer ``ConversationKeyLookup/unavailable``, which costs a
    /// retry and not the conversation.
    func key(for conversation: ConversationID) async -> ConversationKeyLookup

    /// Destroys a conversation's key. Destroying one that is already gone succeeds.
    ///
    /// Return only once the key can't be recovered. A wrapped key whose wrapping key
    /// survives is not destroyed.
    func destroyKey(for conversation: ConversationID) async throws
}

/// One conversation's key. A conversation has the same one for its lifetime.
public struct ConversationKey: Sendable {

    public let id: ConversationKeyID
    /// 256 bits.
    public let key: SymmetricKey

    public init(id: ConversationKeyID, key: SymmetricKey) {
        self.id = id
        self.key = key
    }
}

/// A ``ConversationKeyProvider``'s answer about one conversation's key.
public enum ConversationKeyLookup: Sendable {
    case available(ConversationKey)
    /// Not now: the device is locked, or the keychain failed. Retry later.
    case unavailable
    /// Never again: no key exists for this conversation.
    case destroyed
}
