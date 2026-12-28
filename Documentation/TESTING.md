# Testing

Read this before you write, change or trust a test. The strategy itself is
[SPEC.md](./SPEC.md) §10. This file holds what running it has taught.

**Testing is the product differentiation.** That means golden-log fixtures, hostile
fixtures that mirror the §6.6 quarantine table row for row, crash-point fuzzing
(truncate every fixture at every prefix, "the single highest-value suite"), and
property tests P1 to P3.

## Running the suites

- `xcrun swift test` runs both test targets, `LedgerKitTests` and `UnderstudyTests`.
  It prints one `Test run with N tests` line per target, so read both.
- **The macOS 27 host is the honest substrate.** It runs the 27-gated tier natively and
  has a working on-device model (`com.apple.fm.language.instruct_3b`, loaded on the ANE).
  Keep device-gated work there.
- **The iOS 27 simulator is the second substrate.** Run it before you claim a gated suite
  is green, because it is the only iOS check. The `LedgerKit` scheme tests both targets:

  ```bash
  xcodebuild test -workspace LedgerKit.xcworkspace -scheme LedgerKit -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=27.0'
  ```

  The deployment target stays 26 there (`-sdk iPhoneSimulator27.0.sdk -target
  arm64-apple-ios26.0-simulator`), so the same test targets serve both tiers.
- Anything that reads the SDK must be inside `#if os(macOS)`. `Process` does not exist on
  iOS, and the test files compile for the simulator too.

### Environment flags

A bare run skips **nine** tests. Check that against a real run, not against this file:
the written count has gone stale each time a gate was added. Use
`grep -cE '^➜ Test .* skipped'` on the log.

| Flag | Skipped tests | What it does |
|---|---|---|
| `LEDGERKIT_DEVICE=1` | 3 | §14 residues that need the on-device model to generate |
| `LEDGERKIT_PCC=1` | 3 | Private Cloud Compute residues; they need an entitlement |
| `LEDGERKIT_RECORD=1` | 2 | **Rewrites fixtures** in `Corpus/` |
| `LEDGERKIT_DEEP=1` | 1 | The length-4 generated-log sweep, about 25 s |

### The time budget

The suite runs in about 1.2 s, and that is a budget, not a coincidence. One 25 s sweep is
96% of the total. Put any high-volume loop behind an environment flag, as
`LEDGERKIT_DEEP` does.

`uuid(_:)` in `ReducerFixtures.swift` dominates bulk log construction: `String(format:)`
plus `UUID(uuidString:)` per event costs more than the fold itself. Share log prefixes
instead of rebuilding each log from genesis.

### Gating a test

- Use `.enabled(if:)`, so a test that cannot run reports *skipped*. **Never gate with a
  bare `guard` alone:** it turns a test that did not run into a silent green tick.
- For 27-only code, use `foundationModelsAvailable` from `SessionFixtures.swift` in
  `@Suite(..., .enabled(if: foundationModelsAvailable))`, plus a
  `guard #available … else { return }` inside each body for the compiler. This mirrors
  `Understudy`'s spelling deliberately.
- **Never gate on model availability.** `SystemLanguageModel.default.availability` can
  report `.available` where generation then fails. That is why the device residues use an
  explicit flag.

### Reading xcodebuild output

- `xcodebuild` prints `Test case`, not `Test Case`. A grep for the capitalised form finds
  nothing in a fully green run. Read the `Test case '…' passed` lines or the
  `Executed N tests` summary.
- A transient `xctrunner` "failed to launch" in the log recovers. It is not a failure.
- `timeout` does not exist on macOS. Use Swift Testing's `.timeLimit` or a background
  command.

## Shared fixtures: reuse these, never rebuild them

| Where | What it gives you |
|---|---|
| `ReducerFixtures.swift` | `Log` builder, `Fix` identifiers, `reasons` accessors, at internal scope. A same-named `private enum` in another test file collides with it. `Log.records` (the wire records `append` takes) and `Log.timestampsAreCanonical` let the store suites replay exactly the logs the reducer suites fold |
| `WireFormatTests.swift`, `Wire` | The module's **only** exhaustive inventory of the wire surface: `allKinds`, `allOutcomes`, `allErrors`, `allToolRecords`. Every case is named there, so deleting an enum case is a compile error. Extend it, never fork a second one |
| `WireFormatTests.swift`, `ErrorDiagnosticsTests` | The pattern for testing `GenerationError`'s description: assert structure and payload propagation, never wording (ADR-001 makes the prose non-contractual) |
| `Registry/tags.json`, `RegistryTests.swift` | The discriminator registry (ADR-001 D-3): every tag and field key at every level, plus the reserved table, checked against the codecs in both directions. Hand-edited, never recorded |
| `Corpus.swift` | The fixture registry every sweep iterates. Add a fixture there and it inherits truncation, interior-gap, compound and P3 coverage |
| `LogGenerator.swift`, `GeneratedLogSweepTests.swift` | Bounded-exhaustive generated logs. See below |
| `InvariantChecks.swift` | `invariantProblems(in:)` and the bridging `(in:foldedFrom:)`, which asserts the `.open ⇒ .interrupted` correspondence |
| `InvariantCheckTests.swift` | Tests *the predicates*. Don't delete it: a vacuous predicate would silently gut the fuzz suite |
| `ProjectionChecks.swift` | P2's predicate, plus `LiveOverlay`, `identityOverlay` and `referenceOverlay`. See below |
| `StoreFixtures.swift` | The store harness. See below |
| `RawDatabase.swift` | A direct SQLite connection, for tests that must inspect or damage a store file without going through LedgerKit |
| `Stores/`, `PlaintextStoreFixture.swift` | Database files written by past releases, and what they hold. Never regenerate one: see its [README](../Tests/LedgerKitTests/Stores/README.md) |
| `ProjectionTests.swift` | `waitForLastMessage(of:toReach:)`, the right way to wait on a projection |

**Adding a payload kind or a field key** means editing `Registry/tags.json` and ADR-001's
R-3 table and landing a corpus fixture, all in the same change.

### The store harness

- `ScriptedIdentifiers` mints `Log`'s own identifier scheme, so verb output compares
  against hand-written fixtures. `SteppingClock` is its clock.
- `StoreUnderTest.continuing(_:)` seeds a `Log` and advances identifiers *and* clock past it.
- `RecordingStore` records what was written, one element per transaction. **Assertions
  about what the store wrote must observe the write, not the read-back.** The wire
  formatter rounds, so a re-read silently repairs a non-canonical timestamp.
- `ReadHostileStore` gates `events` failures. It is the only way to fail a *read* at a
  chosen moment, because a warm cache reads nothing. To reach a cold rehydration read,
  *inject* D29's eviction. Racing a real `edit` would test the scheduler instead.
- `ScriptedDriver` is the store-level driver double, and `Latch` is what it parks on.
  `Cue.park()` is internal to `Understudy`, so a store-level double cannot use a `Cue`.
- In driver tests, `Cue` is used as designed: the script player parks, and the test drives
  it through the public `reached()` and `signal()`.
- `firstUser` and `firstAssistant` are what the store **mints**. `Fix.*` is what
  hand-written logs use. A `send` draws two message IDs from one stream, so the assistant
  lands on `0x11`, not `Fix.assistantA`.
- `healthyLogProblems` checks that a store-written log reduces with empty `diagnostics`.
  **It is not a semantic check.** It proves the store wrote nothing the reducer would
  *reject*, not that it wrote the right thing: an edit missing its `activePathChanged`
  reduces cleanly. Keep semantic assertions per verb.
- `conversationsAwaitingStart` is exposed internally so that a test can *know* a wait was
  reached instead of hoping so. That is §10.4's parked-point discipline applied to a wait.

### Scripting a model with Understudy

- `Script.Step.revise(_:segmentID:tokenCount:)` emits `replaceTextSegment`, the only way to
  script a *non-prefix* stream. `emit` takes an optional `segmentID`, so a script can
  address the same segment twice.
- `Script.Step.callTool(_:arguments:id:tokenCount:)` drives a real tool exchange. It costs
  **two scripts**, because the framework runs the tool and then asks the model again. The
  framework also **refuses unless the model declares `.toolCalling`**, and
  `ScriptedLanguageModel` declares no capabilities by default. Pass
  `capabilities: LanguageModelCapabilities([.toolCalling])`.
- `Script`, `Script.Step`, `Cue` and `ScriptExhaustion` work from 26.
  `ScriptedLanguageModel` conforms to Apple's real protocols and is 27-only.

## The on-disk corpus

Read [Corpus/README.md](../Tests/LedgerKitTests/Corpus/README.md) before you touch
anything in `Tests/LedgerKitTests/Corpus/`. The short version:

- `dev/` is regenerable with `LEDGERKIT_RECORD=1`. `wire/` is hand-authored and never
  regenerated. A diff under `frozen/` is **always** a regression, and the remedy is an
  upcaster, never an edit.
- Sweeps must iterate `CorpusFiles.allDirectories`, never the bare `frozen` constant.
  Fixtures live one level down in `frozen/<version>/`, so a sweep over `frozen` finds zero
  files and **passes**. `frozenCorpusIsPopulated` is the tripwire.
- Dumps render `FoldedState`, not `Conversation`, so §8 mapping changes cannot break frozen
  fixtures.
- Build damaged rows from bytes, with `Log.unknownPayloadKind(_:)` or `Log.corruptRow(_:)`.
  They go through `SQLitePersistenceStore.load`, the production loader.
  `Log.undecodable(_:)` still synthesises. It is right for fold-level unit tests, and
  `CorpusDocument(_:)` refuses to serialise it.
- So the corpus depends on the loader. A loader change that breaks in-memory residue
  expectations is the coverage working, not a broken test.
- `Log.isStoreReplayable` states which fixtures can round-trip through the store: gapless,
  single-stream, no byte-built rows. Don't hard-code fixture names in its place.

## Sweeps and what they cannot see

- **Crash-fuzzing is exhaustive, not randomised.** Fixtures are at most 22 rows, so there is
  no seed to manage, and a failure reproduces by re-running.
- **Ask what the corpus cannot express, not only what it does.** The corpus went two
  milestones with 8 `.completed`, 2 `.cancelled` and 0 `.failed` generations. No sweep had
  seen the one `MessageState` case that carries `Recoverability`. `Corpus.failedGenerations`
  fixed it.
- **Generated logs reach orderings nobody wrote.** Corpus mutation can only remove or split
  (§10), so every corpus input is a subsequence of the fixtures. Add a shape to
  `LogGenerator.alphabet` and it inherits every oracle. One oracle is *containment*:
  refolding without the quarantined rows must reproduce the fold, which makes I2's
  "reduction continues as if the event were absent" executable.
- **Limit of the generated sweeps:** the universal predicates check the resulting *state*,
  never *which* quarantine reason fired. Reason selection stays the hostile fixtures' job.
- **Limit of P2's clause 1:** it checks the overlay's fidelity to its *input*, not the
  input's fidelity to the log. Against a live store it is tautological, because the overlay
  builds the shown partial *from* the live set. Rev 10 gives the stronger half (partial
  equals the log's deltas) to the store, with the script the provider was driven by as the
  independent oracle.
- In `ProjectionChecks.swift` the overlay is a parameter. `referenceOverlay` is a *control*:
  it proves the predicate is satisfiable with a non-empty live set. Don't mistake it for the
  production overlay or promote it out of the test target.
- **Every §10.5 error fixture asserts both layers:** the `GenerationError` *and* the
  `Recoverability` it classifies to. A plausible normalisation can still hand the user the
  wrong affordance.
- When you add differ cases, prefer the exactness property
  `previous.text + delta == current.text`, swept over hostile pairs too. It catches shapes
  nobody enumerated. It caught the dropped interior-growth check independently of that
  check's own unit test.

## Async tests

- **Spin on the assertion's actual precondition**, never on a proxy that tends to come
  first. Three proxies passed every filtered run and failed under the parallel suite:
  - `activeMessages.count == 2` is true when a message is *created*, not when it is `.failed`.
  - `live.isEmpty` is true after a generation finishes *and* before the projection has
    processed anything.
  - `live.count == 1` is true after the *first* delta.
- **A filtered green run is not evidence that an async test is sound.** Run the whole suite,
  more than once.
- **A bare `Task.yield()` spin defeats `.timeLimit`.** Swift Testing enforces limits by
  cancelling, and `Task.yield()` never throws. Without `try Task.checkCancellation()`, a
  failing test wedges the run until you kill it by hand. Use `spin(until:)`.

## Tests that drive the real framework

- **Assert text, never fragment boundaries.** The framework coalesces snapshots: three
  back-to-back `.emit`s arrive as one, and only pacing produces more.
- **A driver-produced log is byte-stable only because the store decides the row count.** The
  snapshot cadence varies per run, so the delta count does too. Pinning it needs a
  `DeltaFlushPolicy` that is never due, which collapses everything into §7.4's mandatory
  pre-terminal flush.
- **Assert usage exactly on the input side and loosely on the output side.** The framework
  adds output tokens on top of the provider's.
- **Never assert on cache warmth.** It is environmental.
- **The on-device model returns zero tokens for some ordinary prompts**, deterministically
  per prompt. `"Describe origami in two paragraphs."` fails reproducibly, and rewording
  fixes it. A test that generates must tolerate that, or it is testing the prompt.

`DriverPipelineTests` asserts the whole pipeline as one thing: script, framework, driver,
store, SQLite, reducer, plus chaos through a real session and §11's sketch.

## Mutation testing

- **Mutation-test anything whose failure mode is subtle.** Inject a deliberate breakage,
  confirm the suite catches it, then revert. The sharpest case: deleting the script player's
  between-step cancellation check left the entire suite green, because every *suspending*
  step already throws on cancellation by itself. Suspension points mask each other.
- **A mutation that cannot be caught is a result, not a gap.** Two at M7 were unobservable:
  statement order inside an actor with no suspension between the statements, and a detached
  notification that heals itself because re-reads are idempotent. Work out which property
  *would* break and test that. Never weaken the claim, and never write a test that only
  looks like proof.
- **Bound non-vacuity assertions on measured values, not guesses.** `#expect(checks >= 200)`
  against a real 132 fails for the test author's reason, not the code's. Measure first, then
  pin the number rounded down, with the measurement in a comment.
