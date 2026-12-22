# Library internals

Read the section for a directory before you change code in it. [SPEC.md](./SPEC.md) holds
the contract. This file holds the implementation rules that are easy to break and hard to
notice. "Mutation-tested" means that breaking the rule on purpose fails a test.

## Rules for every module

- **Derived state is constructible only by reducing a log.** `Conversation(reducing:loadedFrom:mapping:)`
  is the only public way in, and there is no top-level `reduce`. The initialisers of
  `Message`, `Conversation` (memberwise), `QuarantinedEvent` and `ConversationSummary` are
  internal. `MessageContent.init` is public *deliberately*: a string wrapper has no invariant
  to violate, and previews need it. Don't "fix" either half.
- **Enums for values consumers destructure, structs with static factories for instructions
  consumers construct.** `PersistenceConfiguration`, `ScriptExhaustion`, `DeltaFlushPolicy`
  and `SnapshotPolicy` follow this. New config-shaped types must too.
- **Anything that mints a wire-encoded value must canonicalise it at birth** (ADR-001 R-5).
  That covers durations as well as timestamps. The driver measures a tool call with a
  `ContinuousClock`, so `ToolRecord.duration` arrives in nanoseconds while the wire form is
  whole milliseconds. Left raw, the store's cache disagrees with disk.
- `IDGenerator` vends through `make*` methods, because they mutate.
- Assert on typed cases, never on prose. ADR-001's sentinel strings and `GenerationError`'s
  description are non-contractual.

## `Core/`: events and derived-state types (§6.1, §6.2)

- **This is wire format, so it is API forever.** Adding an event kind is a permanent
  commitment. For what to update with it, see [TESTING.md](./TESTING.md).
- `WireJSON` in `WireCoding.swift` is the **one** production encoder: compact,
  `[.sortedKeys, .withoutEscapingSlashes]`. Anything that asserts literal bytes must go
  through it, or it pins bytes nobody writes. Corpus *files* pretty-print; that is the file
  format, not the store's.
- **Don't replace `ISO8601DateFormatter` with `Date.ISO8601FormatStyle`.** The first rounds
  and the second truncates. Swapping them moves about 74% of timestamps by 1 ms and breaks
  `WireDate.canonical`. The cached formatter's `nonisolated(unsafe)` is deliberate and
  measured (about 120 µs per construction, ADR-001 R-5).
- **The generation vocabulary is layered on purpose; don't make it uniform.** The type is
  `GenerationAttemptID`, because Apple ships a public `GenerationID` that `@Generable` expands
  to unqualified. The wire and the events keep `generation` and the `"generationID"` key.
  `Message` says `attemptID`, and `QuarantineReason.generationIDAlreadyUsed` keeps its name.
  The reasons are in [ADR-002](./ADR/ADR-002-identifiers.md) §6.
- `MessageTree.updateStates` is the overlay's only way to touch a tree (D49). It uses
  `mapValues`, so the key set is preserved by construction, and "the overlay changes state and
  nothing else" is a property of the type.

## `Reduce/`: the pure reducer, `fold → classify` (§6.3, I1 to I7)

This is the load-bearing wall. It is `nonisolated` and deterministic, with no clocks and no
I/O. Persistence, the store, the projection and the demo all depend on a correct fold.

- **Never let `Dictionary` iteration order reach output.** Swift's hasher seed varies per
  process, so a leak breaks I1 by passing locally and flaking in CI. Iterate ordered arrays,
  and use dictionaries for keyed lookup.
- **No `!`, no `precondition`, no recursion over tree depth.** I2 forbids trapping *and*
  hanging, and tree depth tracks the message count in a linear conversation.
- **Quarantine is data, not error handling.** Nothing in the fold throws. An event already
  happened, so the fold can only decide what it means. Wanting `throws` is the smell.
- **Two parallel state enums, deliberately.** `FoldedMessageState` is internal, has 4 cases
  and is `Codable`: it is the snapshot schema. `MessageState` is public, has 5 cases and is
  **not** `Codable`. `.open ⇒ .interrupted` happens only in `classify`, and `.streaming` only
  in the projection's overlay. `MessageState.failed(partial:error:recoverability:)` is
  labelled and `FoldedMessageState.failed` is deliberately not.
- **Snapshot `Codable` is disposable; the event `Payload` encoding is permanent.** Snapshots
  are discarded on mismatch and never migrated, so widening a folded type is free. Don't
  conflate the two.

## `Store/`: SQLite, snapshots and the store actor (§9, §6.5, §11)

### Persistence

- `SQLitePersistenceStore` is the only place GRDB appears and the only place bytes are
  decoded. **GRDB must never leak:** not in signatures, not in thrown errors, not re-exported.
  `PersistenceStore`, `Snapshot` and the store class are internal. Consumers see only
  `PersistenceConfiguration`.
- The persistence seam has **six verbs**, capped by ADR-003 rule 4. Policy above it goes in a
  protocol *extension*, as `foldedState(of:)` does.
- Three `STRICT` tables. `events.payload` is **TEXT**, so `sqlite3` and `json1` can read it
  (D19). `snapshots.payload` is BLOB. `sequence` and `schema_version` are column-only.
  `conversation_id` is deliberately in the column *and* the blob, which is what §6.6 row 4
  checks. Rev 13's sealed stores change some of this, so read SPEC §9.1.
- `LedgerSchema` holds **two** versions that fail in opposite directions. `payloadVersion` is
  the wire: a bump selects an upcaster and invalidates nothing. `reducerVersion` is snapshots:
  a bump discards them and migrates nothing. Don't merge them.
- **`append` asserts that timestamps are already canonical. It must never canonicalise them.**
  Repairing at write time would give an event two identities, depending on whether it had been
  to disk. P1 and P3 exist to catch that bug class (ADR-001 R-5).
- Index maintenance skips `deltaAppended` **only**, through the exhaustive
  `Payload.updatesIndex`, so nobody can add a payload kind without deciding its side.

### Snapshots (`Snapshots.swift`)

- The pieces are `Snapshot(encoding:upTo:)`, `snapshot.foldedState`, `store.foldedState(of:)` and
  `store.saveSnapshot(of:upTo:)`, all above the seam.
- `foldedState` returns `nil` on **four** conditions, in one branch: either version
  mismatched, payload undecodable, payload names another conversation, or `upToSequence < 1`.
  It is never fatal. The worst case is the replay it was avoiding.
- **Resume reads from `upToSequence + 1` and passes `upToSequence` as `after:`.** An
  off-by-one re-reads the last row and silently doubles text, because `deltaAppended` and
  `toolInvocationRecorded` are the two non-idempotent kinds. Losing `after:` blinds gap
  detection across the checkpoint. Both are mutation-tested.
- A snapshot **read** failure is swallowed, because the truth is the log. An `events` failure
  propagates, because that *is* the truth failing.

### The store actor (`ConversationStore.swift`)

- **It is the only place that writes.** Verbs mint identity and canonical timestamps
  (`WireDate.canonical(now())` when the record is minted, and nowhere else), append through
  the seam, and **fold the returned tail forward** into a per-conversation cache instead of
  re-reading (D23, licensed by P1). The cache is *dropped, never repaired*, whenever
  reentrancy makes it untrustworthy (D29).
- **A cancelled task cannot record its own cancellation.** GRDB honours task cancellation, so
  an append inside a cancelled task *throws instead of writing*. Cancellation stops the
  **driver**. The wind-down (final flush, then the terminal) runs in an unstructured task that
  does not inherit it. Partial content survives for the same reason: the consume loop's only
  exit is the stream ending.
- **There is one wind-down**, `windDown(_:in:flushing:as:)`. A second copy of "flush, then
  terminal" is how §7.4's mandatory pre-terminal flush would get forgotten.
- **A slot has two states**, `.reserved(cancelled:)` then `.running(generation:task:)` (D24).
  The window between claiming and confirming is where the single-flight race lives. A stop
  that lands in it is honoured, not dropped.
- In `run`, **nothing may suspend between creating the generation's task and `confirm`**, or
  `drive` could observe an unconfirmed slot.
- `deleteConversation` waits out a `.reserved` slot before it waits on a `.running` one, using
  continuations resolved by **both** `confirm` and `release`. A start that rolls back must wake
  its waiters too.
- The rehydration read sits inside `drive`'s `defer { release }`. A `CancellationError` there
  goes to the wind-down; it must not escape as a throw after the append (§7.2).
- Interleavings are modelled in TLA+. Read [Formal/README.md](../Formal/README.md) before you
  change where the actor suspends.

### The driver seam (`GenerationDriving.swift`, D21, §7.9)

A `ModelDescriptor` plus one **non-throwing** `generate(_:streamingInto:) async -> Outcome`.
Non-throwing is load-bearing: `generationStarted` is appended *before* the call, so every later
failure is an `Outcome` (§7.2), and cancellation *returns* `.cancelled`. Only the store can
construct `GenerationRequest` and `GenerationChannel`.

### The feed to the projection (`StoreNotification.swift`, D38, D39, D47)

Three cases, `.delta`, `.changed` and `.deleted`, fanned out per subscriber.

- **Recorded events publish `.changed` from one place, `foldForward`**, because every write
  path converges there. Don't publish from the callers. The one other site is `abandon`, which
  covers a generation that ended *without* a recorded terminal: a failed append never reaches
  `foldForward` (M8-PLAN D50.1).
- **`.delta` carries the *cumulative* partial, never a suffix** (D47). A suffix would need
  reconciling against the base on every re-pull, and would double-count a flush that lands
  between the two.

## `Session/`: the Foundation Models seam (§7, §8)

**All the risk from Apple's SDK is isolated here.** `ImportBoundaryTests` fails if
`import FoundationModels` or an Apple inference type name appears anywhere else in
`Sources/LedgerKit`. The module is availability-gated; the package floor stays at 26.

- **`SnapshotDiff.swift`** (D34) has two rules that are not obvious, both mutation-tested:
  - **Compare UTF-8, never `Character`s.** A grapheme `hasPrefix` treats `"e"` plus a combining
    acute as a *revision*, and fails a well-behaved generation.
  - **Growth must be confined to the tail.** A segment that grows while a later one already
    holds text is a legal append for the framework. An append-only ledger cannot express it,
    because it would have to *insert* mid-string.
- **`Normalization.swift`** does not import FoundationModels. It holds `ProviderFault` and the
  lift rules, all three `Retry-After` forms, `URLError` bucketing and `DriverDiagnostic`. Mint
  driver-side `unrecognized` values **only** through `DriverDiagnostic`, which enforces §8's
  `"driver:"` prefix.
- **`NormalizeAppleErrors.swift`** imports FoundationModels and is un-gated, with `#available`
  inside. That keeps the deprecated 26 family testable everywhere.
- **`ToolRecording.swift`** holds `ToolRecordingPolicy`, which is public and ungated.
- **`GenerationDriver.swift`** is the 27-gated actor. It takes `any LanguageModel` (implicit
  existential opening carries it into the session initialiser) and rebuilds a session per
  generation (D33). Its `SystemLanguageModel` convenience defaults the descriptor
  to `.appleSystem` with **version nil**. Its `tools:` parameter is not decoration: the
  framework only invokes tools the session was given, so §7.6 is unreachable without it.

### What the framework does (measured, not inferred)

- **`ResponseStream` ends *silently* when its consumer is cancelled. It does not throw.** A
  driver that only catches `CancellationError` returns **`.completed` for a generation the user
  stopped**, the one mistake §7.5 exists to prevent. `GenerationDriver` checks
  `Task.isCancelled` **after** the loop. Do not remove that.
- **It coalesces fragments**, so §7.3's round trip recovers the text, never the fragment
  boundaries.
- **No provider revision was ever observable**, at any scripted pacing tried (0, 60, 600 ms) or
  across 412 snapshots from the real model. The channel still has `replaceTextSegment`, so
  prefix stability is provider behaviour and not an API guarantee. Leave §7.3's fail-loud branch
  in place. The differ's refusal is proved by unit tests instead.
- **It adds output tokens** on top of the provider's usage. **Input totals include cached
  tokens** (§7.7), so an app must never sum `input.total + cached`.
- **The on-device context is 4096 tokens** (N3, §7.1), exhausted by two or three turns of about
  2k. Quote the budget, never the turn count, which varies with how much the model generates.
  Rehydrating a full path overflows on ordinary conversations, not only on long ones.
- **`concurrentRequests` is thrown, not trapped** (§7.2). It normalises to
  `driver: session busy`. The deprecated iOS 26 enum mixed it with `rateLimited`. That enum is
  deprecated, not removed, so normalisation must recognise both families (§8).
- **Apple ships four error families**, not one: `LanguageModelError`,
  `LanguageModelSession.Error`, `SystemLanguageModel.Error` and
  `PrivateCloudComputeLanguageModel.Error`, all from 27, plus the deprecated
  `LanguageModelSession.GenerationError` from 26. All are mapped (§8's two coverage tables).
- **Two error shapes fall outside the typed taxonomy** (§8): an untyped `NSError` in Apple's own
  domain, and `GeneratedContent.ParsingError` on the plain-`String` path when the model returns
  zero tokens. The second normalises to `providerFailure(code: "emptyResponse")`, and
  `terminal` is the right affordance: 0 of 10 retries worked, against 5 of 5 rewordings.
- **An affordance claim is an empirical claim.** That one was first argued as "obviously
  retryable", which nobody had measured and which was false. One ten-line probe settled it.
- **Availability is advisory.** `.available` does not promise that generation works.
- `StopInfo.stopReason` and `resolvedModelID` have no dedicated SDK surface. Expect nil
  on-device.
- The transcript the executor receives includes the prompt the framework appends, so correct
  rehydration produces exactly **one** prompt entry. `transcriptEntries` can be *ahead of*
  `content` in the same snapshot.
- **Still open:** the three `PrivateCloudComputeLanguageModel.Error` mappings have never been
  run (SPEC §14, `LEDGERKIT_PCC`).

## `Projection/`: the observable read side (§6.2, §7.4)

This is `Sources/LedgerKit/Projection/`, not the top-level `Projection/` demo app, which older
notes may call "Scroll". It never imports FoundationModels.

- Public: `ConversationProjection`, `ConversationListProjection`, and `ConversationUpdates`
  (from `store.updates(of:)`, an `AsyncSequence` off the main actor). Internal:
  `overlay(_:live:)` with `LiveSet`, and `LiveConversation`.
- **`LiveConversation` owns the reconciliation**, and both readers of a conversation hold a copy
  of it. `record`, `reconciled` and `repull` live there and can be unit-tested without a store.
  Don't fork them back into either reader.
- **There is no facade** that owns both projections, deliberately (D42). It would hold
  projections for conversations nobody is displaying. Both initialisers are `async throws`,
  because attaching *reads the log*. That is what lets `conversation` be non-optional, with
  `isDeleted` as the one lifecycle flag.
- **The live set has two sources that disagree about *when*.** Four rules reconcile them.
  Removing any one walks text backwards on screen or shows the wrong state. The first three were
  mutation-tested at M7, and `LiveConversationTests` covers the fourth:
  - A re-pull takes the store's live set. That makes a *just-started* generation live before any
    delta exists. Without it, every generation flashed `.interrupted` until its first word.
  - The prune retires a *just-finished* generation, because the store still holds the slot
    `.running` between appending the terminal and releasing it.
  - `record(_:for:)` never shortens a shown partial, because a queued `.delta` can be older than
    the store's view. That is sound because §7.3 makes partials append-only.
  - `record(_:for:)` also ignores a delta for a generation the log says has ended. Without that,
    a late `.delta` flipped a `.complete` message back to `.streaming` (found 2026-09-28).

## `Understudy`: the test double

- It ships `ScriptedLanguageModel` as a **separate product** on purpose: it is useful to any
  Foundation Models app, and it lets the whole library test with no network and no Apple
  Intelligence eligibility.
- **It must not depend on LedgerKit.** LedgerKit's *test* target imports it.
  `UnderstudyBoundaryTests` checks the manifest and the sources.
- Older notes and SPEC rev 6 and earlier call it `LedgerKitTestSupport`.
