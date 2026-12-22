# LedgerKit

A durable conversation-state engine for Foundation Models apps on iOS and macOS 27. It is an event-sourced ledger of conversation history, a typed message-lifecycle state machine, and a reconciliation layer between durable app state and the ephemeral `LanguageModelSession`. Positioning: *"the state layer Foundation Models doesn't ship."*

It is pre-1.0. Source may break in a minor version. The **wire format may not**, in any version.

## Which document wins

- **`Documentation/SPEC.md` is the contract, and it is binding.** Type names in it are illustrative; semantics are not. Read the relevant section before you implement anything. The design is unusually load-bearing, and most "obvious" simplifications are already-considered non-goals.
- `Documentation/ROADMAP.md` is the build order. `Documentation/ADR/` holds the reasoning.
- **On any conflict, the spec wins and the other document is stale, so fix that document.**
- The `M*-PLAN.md` files are records, not instructions. Paths, counts and commands in them can be out of date.
- `0.1.0` is tagged and M0 to M9 are done. What was handed to v0.2 is in `Documentation/M9-PLAN.md` §7.

## Commands

One package at the repo root, two products: `LedgerKit` and `Understudy` (a deterministic model test double).

```bash
xcrun swift build                              # the only ground truth for "does it compile"
xcrun swift test                               # both test targets
xcrun swift test --filter <TestTypeName>       # the type name, not the display name
LEDGERKIT_DEVICE=1 xcrun swift test            # adds the tests that need the on-device model
```

The iOS check, which CI also runs, and the demo app:

```bash
xcodebuild test -workspace LedgerKit.xcworkspace -scheme LedgerKit -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=27.0'
xcodebuild -workspace LedgerKit.xcworkspace -scheme Projection -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=27.0' build
```

- Use `xcrun swift`, not a bare `swift`. An older swiftly toolchain can come first on `PATH`, and it cannot read this package.
- Tests use **Swift Testing** (`@Test`, `#expect`), not XCTest.
- Never set `LEDGERKIT_RECORD=1` casually: it rewrites fixtures.

## Read this before you touch X

| Before you touch | Read |
|---|---|
| Anything in `Sources/` | The relevant part of `Documentation/SPEC.md`, and that directory's section in `Documentation/INTERNALS.md` |
| The event `Payload`, a wire tag or a field key | `Documentation/ADR/ADR-001-event-encoding.md` and `Documentation/TESTING.md` |
| Any test, fixture or test double | `Documentation/TESTING.md` |
| `Tests/LedgerKitTests/Corpus/` | `Tests/LedgerKitTests/Corpus/README.md` |
| Xcode, the SDK, CI, DocC or the simulator | `Documentation/TOOLCHAIN.md` |
| A Foundation Models API | `Documentation/TOOLCHAIN.md` (reading the real interface) and `Documentation/INTERNALS.md` (what it does when run) |
| The `Projection/` demo app, or a recording of it | `Documentation/DEMO.md` |
| Where `ConversationStore` suspends | `Formal/README.md` |
| `SPEC.md`, or wording it retires | `Documentation/ADR/README.md` (Amending the spec) |

## Design tenets (they constrain every change; SPEC §3)

1. **Illegal states are unrepresentable.** Closed enums, never an `isLoading: Bool` beside an `error: Error?`.
2. **The log is the truth.** State is a deterministic fold over an append-only log. Snapshots, the index and the projection are derived, rebuildable and deletable.
3. **The inference boundary is Apple's.** Never wrap, re-export or re-abstract `LanguageModelSession` or `any LanguageModel`.
4. **Signals cannot be skipped.** Every generation ends in exactly one terminal outcome (completed, failed, cancelled) or is derivably `.interrupted`.
5. **Test doubles are first-class.** See `ScriptedLanguageModel`.
6. **Strict concurrency clean.** No `@unchecked Sendable` in public API. The reducer is pure and isolated from UI.

## Architecture boundaries

**Apple owns inference; LedgerKit owns durable state** (SPEC §2). The left column of the §2 boundary map (inference protocol, providers, in-session transcript and compaction, tool execution) is a non-goal *forever*, not just for v0.1.

- `Core/`: event log and derived-state types. **Wire format is API forever.** Adding an event kind is a permanent commitment.
- `Reduce/`: the pure reducer, `fold → classify`. No clocks, no I/O, nothing throws. Everything else depends on it.
- `Store/`: SQLite persistence and the `ConversationStore` actor, the only writer. GRDB never leaks out of `SQLitePersistenceStore`.
- `Session/`: the only place that may import FoundationModels. `ImportBoundaryTests` enforces it.
- `Projection/`: the `@Observable` read side. Not the same thing as the top-level `Projection/` demo app.
- `Understudy` must never depend on LedgerKit.
- **Never raise a package floor to 27.** The packages deploy to 26. Gate 27 APIs with `@available`.
- Persistence is GRDB (ADR-003). SwiftData is the wrong shape for an append-only log; don't reach for it.

## Traps that look like success

- `--filter` on a `@Suite("display name")` matches zero tests and reports **success**.
- `xcodebuild` prints `Test case`, not `Test Case`. A grep for the wrong one finds nothing in a green run.
- A bare `guard` that skips a test shows a green tick. Gate with `.enabled(if:)`, which reports *skipped*.
- A filtered green run is not evidence that an async test is sound. Run the whole suite, more than once.
- A `Task.yield()` spin with no `try Task.checkCancellation()` defeats `.timeLimit` and wedges the run.
- Never let `Dictionary` iteration order reach output (the I1 hazard). It passes locally and flakes in CI.
- Reading the store back hides a non-canonical timestamp, because the wire formatter rounds. Assert on what was written.
- A cancelled `ResponseStream` ends silently instead of throwing, and a cancelled task cannot write its own `.cancelled` event.
- A corpus sweep over the bare `frozen` directory finds no files and passes. Iterate `CorpusFiles.allDirectories`. A diff under `frozen/` is always a regression, never a fixture to update.
- `xcodebuildmcp` without `--scheme` and `--simulator-id` builds the wrong scheme and reports success.

Two traps look like failure:

- SourceKit's "Cannot find type X in scope" and "No such module 'Testing'" in new files. The index goes stale constantly. Don't chase these.
- A SIGSEGV in dyld that points at innocent LedgerKit code. The usual cause is an SDK newer than the OS.

## Working agreements

**Testing**

- Test Driven Development.
- Do not mark a milestone done without all tests passing.
- **Never cut, even under time pressure:** invariants I1 to I7, property tests P1 to P3, interruption recovery, and `ScriptedLanguageModel`.
- The suite runs in about 1.2 s, and that is a budget. Put a high-volume loop behind `LEDGERKIT_DEEP=1`.
- Mutation-test anything whose failure mode is subtle: break it on purpose, confirm the suite catches it, revert. A mutation that cannot be caught is a result, not a gap.
- Bound non-vacuity assertions on measured values, not guesses. Put the measurement in a comment.

**Spec and documents**

- Reducer and spec work goes: audit → propose a SPEC amendment → get approval → implement.
- **Do not edit `SPEC.md` without asking.** Update `ROADMAP.md` freely if it is stale.
- When a SPEC revision lands, sweep the code and the docs for the wording it retires.

**Learn-by-doing handoffs**

- For dense, design-heavy code, Claude writes the scaffolding and leaves one branch as `TODO(human)`, with a precise contract and tests that fail until it is implemented. Offer this; don't impose it.

**Milestones, commits and dependencies**

- Prioritise milestone order, but exploratory spikes are allowed when valuable.
- Do not commit without asking.
- A new remote dependency is a person's decision, not Claude's.

**Code style**

- Follow Swift Package idioms and best practices.
- Order the members of a type like this, each group public, then internal, then private: inner types, static properties, properties, init and deinit, static functions, functions.
