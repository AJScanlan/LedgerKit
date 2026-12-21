import Foundation

/// One conversation's read-side state: the fold, its classification, and the live
/// set reconciled against both. **The whole of what a reader has to get right**,
/// with no isolation of its own.
///
/// Extracted at rev 13 so that ``ConversationProjection`` (main actor, `@Observable`)
/// and ``ConversationUpdates`` (no actor) run **one** copy of the reconciliation
/// rather than two that must be kept agreeing. The rules below took three
/// trace-found fixes to get right (M8-PLAN D50.1–D50.3, and the 2026-09-28
/// resurrection), and two copies is how the fourth would land in only one of them.
///
/// A value type, mutated in place by whichever reader owns it: the projection keeps
/// it on the main actor, the stream keeps it as a local in its feed task. Neither
/// shares it, so it needs no lock.
struct LiveConversation: Sendable {

    let mapping: RecoverabilityMapping

    /// The folded layer — needed to route a generation to its message when pruning
    /// the live set, which is a *folded* property (`attemptID`).
    private(set) var folded: FoldedState
    /// The dead-log answer, cached so a delta costs one overlay rather than a
    /// re-classification. Refreshed only by ``repull(_:storeLive:)``.
    private(set) var classified: Conversation
    private(set) var messageForGeneration: [GenerationAttemptID: MessageID]
    /// What the store says is streaming, keyed by generation, each value the
    /// **whole** partial (D47). Never accumulated here — assigned.
    private(set) var live: LiveSet

    /// Attaches: classifies the fold and reconciles the store's live set against it.
    ///
    /// **Reconciled here too, not only on re-pull** (D50.3). Attaching is a read of
    /// both layers at slightly different instants, so it can land in the same window
    /// a re-pull can — between a terminal's append and its slot's release — where the
    /// store still names a generation the log has finished. Without this the overlay
    /// flipped a `.complete` message to `.streaming` and, because that terminal's
    /// `.changed` was published before the subscription existed, nothing ever arrived
    /// to correct it.
    ///
    /// Attaching **mid-generation** is an ordinary case (list → detail navigation),
    /// which is why `storeLive` is taken at all: without it the first render would
    /// show `.interrupted` for something still streaming, right up until the next
    /// delta.
    init(folded: FoldedState, storeLive: LiveSet, mapping: RecoverabilityMapping) {
        let classified = classify(folded, mapping: mapping)
        let routing = Self.routing(in: folded)
        self.mapping = mapping
        self.folded = folded
        self.classified = classified
        self.messageForGeneration = routing
        self.live = Self.reconciled(storeLive, with: storeLive, routing: routing, against: classified)
    }

    /// The conversation as it should be displayed now: §7.4's overlay over the
    /// classified fold.
    var rendered: Conversation {
        overlay(classified, live: live)
    }

    /// How many live generations belong to a message that has already classified
    /// to a terminal state — **P2 clause 3 violated**. Must be zero; see
    /// ``ConversationProjection``'s `apply()` for why it is counted, not trapped.
    var liveSetAnomalies: Int {
        var count = 0
        for (generation, _) in live {
            guard let message = messageForGeneration[generation],
                  let state = classified.messages[message]?.state
            else { continue }   // not folded yet — legitimately live, see `record`
            if case .interrupted = state { continue }
            count += 1
        }
        return count
    }

    /// Re-reduces from a fresh fold and the store's live set, read now.
    ///
    /// **The store's live set is authoritative here, not the accumulated one**
    /// (M7 Phase 3, found by the tier-2 pipeline test). `.delta` notifications are a
    /// low-latency *update* between re-pulls; they are not the only way a generation
    /// becomes live. A generation that has started and produced no text yet has no
    /// delta to announce it — so a reader relying on deltas alone rendered
    /// `.interrupted` for something actively running, for the whole window between
    /// the start append and the first snapshot. Against a real model that window is
    /// however long the provider takes to say its first word, so every generation
    /// began with a visible flash of "interrupted" — the one state whose entire job
    /// is to mean *this is not running*.
    mutating func repull(_ state: FoldedState, storeLive: LiveSet) {
        folded = state
        classified = classify(state, mapping: mapping)
        messageForGeneration = Self.routing(in: state)
        // **Merged, not assigned** — see ``record(_:for:)``. Either side can be the
        // newer one: the store's view is read *now*, while a queued `.delta` was
        // enqueued earlier and is still waiting to be processed.
        for (generation, partial) in storeLive { record(partial, for: generation) }
        live = Self.reconciled(live, with: storeLive, routing: messageForGeneration, against: classified)
    }

    /// Records a generation's shown partial, **never shortening it**.
    ///
    /// The one ordering rule a reader needs, and it is needed because the live set
    /// has two sources that can disagree about *when*. A `.delta` notification is
    /// enqueued at the instant the store received it; `store.liveSet(of:)` is read at
    /// the instant the re-pull asks. So a re-pull that suspends while deltas pile up
    /// behind it returns a **newer** partial than the notifications still queued —
    /// and applying those afterwards would walk the text backwards on screen.
    ///
    /// Measured, not anticipated: the tier-2 pipeline fix introduced exactly this, and
    /// it showed up as the parallel suite failing a test that passed in isolation
    /// every time. The window is a suspended re-pull, so it needs load to open.
    ///
    /// Comparing lengths is sound rather than a heuristic: a generation's partial is
    /// **append-only** (§7.3 — `deltaAppended` cannot express anything else), so of
    /// two values for one generation the longer is always the later. UTF-8 count
    /// rather than `Character` count, matching `SnapshotDiff`'s rule one seam over.
    mutating func record(_ partial: String, for generation: GenerationAttemptID) {
        // **A generation the fold says has ended is not live, whatever a
        // notification still in flight says** — tenet 2, applied at the one place
        // entries entered the live set without consulting the log.
        //
        // ⚠️ **Found by a real failure, not by reading** (2026-09-28). Without this,
        // `live` could hold a generation whose message had already classified to a
        // terminal state, which is **P2 clause 3 violated at runtime** — and the
        // overlay, correctly, renders what the live set says, so a `.complete`
        // message flipped back to `.streaming` on screen. `reconciled(_:with:…)`
        // prunes on exactly this condition, but it runs only on `.changed`; the
        // `.delta` path had no equivalent, so anything arriving after the pruning
        // re-pull resurrected the entry until the *next* re-pull healed it.
        // `reconciled`'s doc claimed that could not happen, on FIFO-ordering
        // grounds; the trace disagreed, which is why the invariant is now enforced
        // where entries are created rather than argued from delivery order.
        //
        // **Not the read-side repair `overlay(_:live:)` warns against.** That
        // warning is about rendering: given a live set, show it faithfully rather
        // than second-guess it, so a store defect surfaces instead of hiding. This
        // is upstream of rendering — it is about what may *enter* the set — and it
        // is the same category of rule as the length guard below.
        //
        // ⚠️ **The `nil` case must record**, and that is not an oversight: a
        // generation whose start this reader has not folded yet has no message and
        // no state, and it is exactly the just-started generation the store's live
        // set exists to make live before any delta arrives. Rejecting it would
        // reintroduce the flash of `.interrupted` that ``repull(_:storeLive:)``
        // documents.
        if let message = messageForGeneration[generation],
           let state = classified.messages[message]?.state {
            guard case .interrupted = state else { return }
        }
        guard partial.utf8.count >= (live[generation]?.utf8.count ?? 0) else { return }
        live[generation] = partial
    }

    /// Keeps only the generations **both layers still agree are running** — the
    /// read side's one reconciliation point (M8-PLAN D50.2/D50.3).
    ///
    /// Liveness has two sources that disagree about *when*, and each is right about
    /// one end of a generation:
    ///
    /// - **The store's live set adds the just-started one.** A generation that has
    ///   begun and produced no text has no delta to announce it, so without this the
    ///   reader rendered `.interrupted` — the crash state — for something actively
    ///   running, for as long as the provider took to say its first word.
    /// - **The log retires the just-finished one.** The store still holds the slot
    ///   `.running` between appending a terminal and releasing it, so for that
    ///   instant its live set names a generation the log has already ended.
    ///
    /// Hence a **conjunction**, and both halves are load-bearing. Checked against
    /// every window the audit enumerated:
    ///
    /// | Window | store live set | classified state | kept? |
    /// |---|---|---|---|
    /// | just started | present | `.interrupted` | **yes** — the case the store's view exists for |
    /// | finished, slot not yet released | present | terminal | no — the log wins |
    /// | finished, slot released | absent | terminal | no |
    /// | **abandoned** (D50.1) | absent | `.interrupted` | **no** — the case F1 got wrong |
    ///
    /// The last row is the whole of F1 on this side: an abandoned generation is
    /// `.interrupted` *forever*, so a state-only test keeps it forever. Adding the
    /// store's view is what distinguishes "no terminal because it is still running"
    /// from "no terminal because nobody could write one".
    ///
    /// **Attach and re-pull both reconcile through this one function** (D50.3, F6).
    /// The attach path once had no prune at all, which stuck a *successfully
    /// completed* generation as `.streaming` when a projection attached inside the
    /// wind-down window — and never healed, because that terminal's `.changed` was
    /// published before the projection subscribed and `release` publishes nothing.
    ///
    /// ⚠️ **This used to claim that a stale queued `.delta` could not resurrect a
    /// dropped entry**, reasoning from FIFO delivery per subscriber and `notify`
    /// being synchronous with the state change. **A trace falsified it**
    /// (2026-09-28): a `.delta` was recorded *after* a re-pull had already dropped
    /// its generation and published the terminal view, flipping a `.complete`
    /// message back to `.streaming` on screen until the next re-pull healed it.
    ///
    /// The reasoning was sound about the *stream* and wrong about the *invariant*:
    /// ordering of deliveries does not by itself constrain what `record(_:for:)`
    /// may put into the set, and this function — the only pruner — runs on
    /// `.changed` alone. So the invariant is now enforced where entries are
    /// created (see ``record(_:for:)``) rather than argued from delivery order, and
    /// ``liveSetAnomalies`` counts violations continuously so a regression is named
    /// rather than mistaken for a rendering bug. Kept as a correction rather than
    /// deleted: the deleted version would have taken the lesson with it.
    ///
    /// - Parameters:
    ///   - live: The shown live set — at attach this *is* `storeLive`, since nothing
    ///     has been shown yet; on a re-pull it is the merge of queued deltas and the
    ///     store's view (see ``record(_:for:)``).
    ///   - storeLive: What the store says is running, read now.
    private static func reconciled(
        _ live: LiveSet,
        with storeLive: LiveSet,
        routing: [GenerationAttemptID: MessageID],
        against classified: Conversation
    ) -> LiveSet {
        live.filter { generation, _ in
            guard storeLive[generation] != nil,
                  let message = routing[generation],
                  case .interrupted = classified.messages[message]?.state
            else { return false }
            return true
        }
    }

    /// Generation → message, from the **folded** layer.
    private static func routing(in state: FoldedState) -> [GenerationAttemptID: MessageID] {
        var routing: [GenerationAttemptID: MessageID] = [:]
        for message in state.messages.values {
            guard let generation = message.attemptID else { continue }
            routing[generation] = message.id
        }
        return routing
    }
}
