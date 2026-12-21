import Foundation

/// How a generation ended (SPEC §6.1). Every generation reaches exactly one
/// terminal outcome (I3) — or none, in which case the reducer derives
/// `.interrupted` (I5). There is deliberately no `Outcome.interrupted`:
/// interruption is the *absence* of a terminal and cannot be written to a log.
///
/// Decode note: within its `.failed` case the nested `GenerationError` decodes
/// tolerantly — an unknown error discriminator degrades to `.unrecognized`
/// rather than throwing (SPEC §6.6 row 3). An unknown *outcome* discriminator
/// throws here and is caught by `Payload`'s `generationEnded` branch, which
/// applies the same degradation. Both layers exist so a v0.2 log renders
/// historical failures as *failures* on v0.1 readers, never as fake crashes.
public enum Outcome: Sendable, Equatable {
    /// Usage, stop reason, resolved model identity (SPEC §7.7–7.8).
    case completed(StopInfo)
    case failed(GenerationError)
    /// User-initiated; partial content retained (SPEC §7.5).
    case cancelled
}

/// Completion metadata captured from the response (SPEC §7.7).
///
/// All fields optional: providers differ, and optional struct fields tolerate
/// additive change — enums are the evolution cliffs, structs are not.
///
/// Provenance differs per field, verified against the 27 SDK (SPEC §7.7,
/// rev 8): `usage` maps 1:1 from `Response.usage` (§7.7's table). `stopReason`
/// and `resolvedModelID` have **no dedicated surface anywhere in the
/// framework** — `Response` is `{content, rawContent, transcriptEntries,
/// usage}`, and the only free-form channel is the `metadata` dictionaries —
/// so both are per-provider convention, and **nil is the expected value
/// on-device**. A nil must never read as a failure.
public struct StopInfo: Sendable, Codable, Equatable {
    /// Why generation stopped, as reported by the provider — if it reports
    /// one at all. No standard key exists (see the type note); on-device this
    /// is expected nil.
    public var stopReason: String?
    public var usage: TokenUsage?
    /// The model identity the provider *reports* on the response — versus the
    /// *requested* `ModelDescriptor` on `generationStarted`. A provider
    /// silently upgrading its backend is visible as request ≠ resolved
    /// (SPEC §7.8).
    public var resolvedModelID: String?

    public init(stopReason: String? = nil, usage: TokenUsage? = nil, resolvedModelID: String? = nil) {
        self.stopReason = stopReason
        self.usage = usage
        self.resolvedModelID = resolvedModelID
    }

    private enum CodingKeys: String, CodingKey {
        case stopReason, usage, resolvedModelID
    }
}

/// Token accounting from `Response.usage` (SPEC §7.7). Spans input/output
/// including cached and reasoning tokens; per-message token/cost display is
/// table stakes for BYO-key apps.
///
/// ⚠️ **`cachedInputTokens` is a *subset* of `inputTokens`, not a sibling of
/// it — never add the two** (measured at M6; SPEC §7.7). Apple's input total
/// counts the whole input, cached portion included, so summing them
/// double-counts the cache and inflates every cost display on a warm
/// conversation. The safe arithmetic is `inputTokens + outputTokens`, which is
/// what Apple's own aggregate reports. `cachedInputTokens` answers "how much of
/// the input was already warm", which is a *ratio* question, not an additive
/// one.
///
/// Every field is optional because the ledger records what a provider
/// **reported**: nil means "not reported", which zero cannot say. A provider
/// outside Apple's path may report none of them.
public struct TokenUsage: Sendable, Codable, Equatable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedInputTokens: Int?
    public var reasoningTokens: Int?

    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        reasoningTokens: Int? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningTokens = reasoningTokens
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens, outputTokens, cachedInputTokens, reasoningTokens
    }
}

/// The *requested* provider + model + version, well enough for branch-compare
/// across models (SPEC §7.8). Rides `generationStarted`; the resolved identity
/// lands in `StopInfo` at completion.
public struct ModelDescriptor: Sendable, Codable, Hashable {

    /// Apple's on-device model — `provider: "apple"`, `name: "system"`,
    /// `version: nil`.
    ///
    /// **The one descriptor LedgerKit may supply for you** (M9-PLAN D64.2), and
    /// not a hole in OQ8's reasoning: model identity is underivable from the
    /// *protocol*, but `SystemLanguageModel` is a concrete type whose provider
    /// and model are exactly what its name says. Every other provider must supply
    /// its own, because nothing reachable through `any LanguageModel` exposes one
    /// (SPEC §7.8).
    ///
    /// **`version` stays nil, decided rather than deferred.** Which *build* of
    /// the on-device model answered is genuinely unknown, and a guess would be a
    /// fabrication in an append-only log. Beta 5 added `SystemLanguageModel.variant`,
    /// but its only public payload is a human-readable `displayName`, and §8's
    /// standing rule refuses human-readable detail as durable data (rev 11).
    ///
    /// ## Why this is a constant rather than two string literals
    ///
    /// These strings are **durable wire data** — they ride `generationStarted`
    /// and outlive every process that wrote them. Before M9 they were spelled by
    /// hand in two places (the `SystemLanguageModel` convenience initializer's
    /// default, and the demo's `AppModel`, which cannot reach that default
    /// because it holds an `any LanguageModel`). Two spellings of one model is
    /// one typo away from a log in which the same model looks like two, and no
    /// test would have caught it — branch-compare would simply, quietly, stop
    /// grouping. A test now asserts the convenience initializer's default **is**
    /// this value.
    public static let appleSystem = Self(provider: "apple", name: "system")

    /// Who serves the model — `"apple"`, `"anthropic"`, and so on.
    public var provider: String
    /// Which of the provider's models was requested — `"system"`,
    /// `"claude-sonnet-4-5"`, and so on.
    ///
    /// Encoded under the key `"model"`, which is what every log since `0.1.0`
    /// holds (ADR-001 R-2). The Swift name changed at rev 13 so that
    /// `GenerationDriver(model:descriptor:)` no longer has two different
    /// things called `model`; the wire did not.
    public var name: String
    /// The provider's version string for the model, or `nil` when the
    /// provider does not report one.
    public var version: String?

    public init(provider: String, name: String, version: String? = nil) {
        self.provider = provider
        self.name = name
        self.version = version
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case name = "model"
        case version
    }
}

// MARK: - Wire coding

extension Outcome: Codable {
    private enum Kind: String {
        case completed, failed, cancelled
    }

    private enum CodingKeys: String, CodingKey {
        case kind, stopInfo, error
    }

    private struct TagProbe: Decodable {
        var kind: String?
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = try container.decode(String.self, forKey: .kind)
        guard let kind = Kind(rawValue: rawKind) else {
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container,
                debugDescription: "unknown outcome kind: \(rawKind)"
            )
        }
        switch kind {
        case .completed:
            self = .completed(try container.decode(StopInfo.self, forKey: .stopInfo))
        case .failed:
            // Tolerant nested decode (SPEC §6.6 row 3): an unfamiliar error
            // written by a future LedgerKit stays a *failure* on this reader.
            //
            // "undecodable error" names the inner layer, distinct from
            // `Payload`'s "undecodable outcome" for a whole unreadable
            // Outcome — the tag being reported here is a GenerationError
            // discriminator, and conflating the two costs a triage step.
            do {
                self = .failed(try container.decode(GenerationError.self, forKey: .error))
            } catch {
                let tag = (try? container.decode(TagProbe.self, forKey: .error))?.kind ?? "<unreadable>"
                self = .failed(.unrecognized(description: "undecodable error: \(tag)"))
            }
        case .cancelled:
            self = .cancelled
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .completed(let stopInfo):
            try container.encode(Kind.completed.rawValue, forKey: .kind)
            try container.encode(stopInfo, forKey: .stopInfo)
        case .failed(let error):
            try container.encode(Kind.failed.rawValue, forKey: .kind)
            try container.encode(error, forKey: .error)
        case .cancelled:
            try container.encode(Kind.cancelled.rawValue, forKey: .kind)
        }
    }
}
