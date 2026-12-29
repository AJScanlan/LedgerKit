import CryptoKit
import Foundation

/// The seal, version 1 (SPEC §9.1): AES-256-GCM, stored as
/// `nonce || ciphertext || tag`. **Wire format.**
enum ValueSeal {

    /// What is being sealed, and the place its authenticated data binds it to.
    enum Place: Equatable, Sendable {
        case event(schemaVersion: Int, sequence: Int64)
        case snapshot(schemaVersion: Int, reducerVersion: Int, upToSequence: Int64)
        case title
    }

    static let version = 1

    /// Seals `plaintext` for one place in one conversation.
    ///
    /// - Parameter nonce: Fixed by the test that pins the bytes. Everything else
    ///   leaves it out and gets a fresh random one.
    static func seal(
        _ plaintext: Data,
        for place: Place,
        in conversation: ConversationID,
        under key: ConversationKey,
        nonce: AES.GCM.Nonce = AES.GCM.Nonce()
    ) throws -> Data {
        // Not written yet: `sealBytesMatchTheSpec` fails on this.
        plaintext
    }
}
