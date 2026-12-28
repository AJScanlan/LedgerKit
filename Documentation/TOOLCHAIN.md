# Toolchain, SDK and CI

Read this before you move to a new Xcode or SDK, read Apple's interface, change CI, build
the DocC catalogues, or drive the simulator with XcodeBuildMCP.

## Which toolchain

- LedgerKit compiles against the macOS 27 SDK with Swift 6 language mode and strict
  concurrency. The verified SDK build is the string in `sdkBuildIsPinned`
  (`AppleErrorSurfaceTests.swift`). That test is the authority, not this file.
- **The test target needs Xcode 27.2 or later**, because `DataEntryModel.swift` uses
  `Transcript.DataEntry`. The library itself still builds with Xcode 27.0.
- **Use `xcrun swift`, not a bare `swift`.** On the development machine a swiftly toolchain
  (Swift 6.0.3) comes first on `PATH`, and it cannot read this package's
  `swift-tools-version: 6.3` (checked 2026-12-22).
- **The host OS and Xcode must come from the same train.** Building against a newer SDK than
  the OS makes the test process **SIGSEGV in dyld**. It is not a link error, and the stack
  points at LedgerKit code that contains nothing unsafe. Beta 5's SDK did this by declaring a
  `Transcript.Response.init` with a `metadata:` type that the Beta 4 OS did not export.
  Compare `sw_vers` with the SDK build, and reproduce it in a ten-line standalone program
  before you suspect this repo.
- **Never raise a package floor to 27.** The packages deploy to 26. The floor is a promise
  to consumers on 26, CI runners and other machines may not be on 27, and the iOS tier
  deploys to 26. That the local host could launch a 27-floor binary is not a reason.
  Use `@available` guards and `.enabled(if:)` test gates instead (M6-PLAN D31, and the
  comment in `Package.swift`). The demo app's floor *is* 27, on purpose (M9-PLAN D70).

## Reading Apple's interface

Don't guess the Foundation Models API from WWDC coverage. The authoritative copy is:

```
`xcrun --show-sdk-path`/System/Library/Frameworks/FoundationModels.framework/Versions/A/Modules/FoundationModels.swiftmodule/arm64e-apple-macos.swiftinterface
```

- **Resolve it through `xcrun`, never by pasting a versioned Xcode path.** A pasted path
  can read a stale beta installed beside the current one.
- `/Applications/Xcode.app` on the development machine is a **dangling symlink**. It is harmless:
  `xcrun` ignores it, and CI's selection script skips it with `[ -d "$developer" ]`.
- **Read the tabulated answers first:** [M4-PLAN.md](./M4-PLAN.md) §2 and
  [M6-PLAN.md](./M6-PLAN.md) §2a.
- **Re-read a citation before anything depends on it.** One row of M4-PLAN §2 was wrong. It
  said `Transcript.Entry` had gained a case, but the cited line belonged to the neighbouring
  `Transcript.Segment`.

## When the SDK moves

`AppleErrorSurfaceTests` parses the installed interface and compares it with checked-in
manifests, so a new SDK fails a test instead of being discovered later. The history of
each move is in the comment above `sdkBuildIsPinned`.

1. Expect `sdkBuildIsPinned` to fail. Its fix is one line, made *after* you re-verify.
2. Check the two manifests:
   - **`appleErrorSurface`** lists every public `Error` type with LedgerKit's disposition:
     normalised, or unreachable *with the reason*. A new entry is a §8 decision, not a
     manifest edit.
   - **`consumedSurface`** pins the shapes §7 is written against: `Transcript.Entry`,
     `Transcript.Segment` and the channel's response actions. The manifest is the truth, so
     read the counts there.
3. Check that `parserIsNotVacuous` passed. It is the only thing that separates "Apple
   changed nothing" from "the parser found nothing". With it green, a null result is a result.
4. Run the device residues by hand with `LEDGERKIT_DEVICE=1`. CI does not.
5. Remember that **a surface can shrink**. Beta 5 removed a `Transcript.Segment` case and a
   channel action.

Two limits:

- The tripwire pins **shape**. It cannot check a disposition. `ParsingError` was spelled
  exactly as the manifest said. What was wrong was the prose calling it unreachable, and only
  running code can falsify that.
- "Unchanged since the last SDK" is a claim about the *manifest*. Old SDKs do not survive on
  the machine, which is why the manifests are checked in.

## CI

`.github/workflows/ci.yml` runs the host suite, and the simulator suite on iOS 27.0 and
the newest iOS 27 installed, on push, on pull requests and weekly. The schedule is the point:
the tripwires only help if something runs them when nothing in this repo changed. The
workflow's comments explain each step.

- Both jobs **fail rather than skip** when the toolchain or the iOS 27 runtime is missing. A
  green run must mean that the suite ran.
- **Trusted jobs run on the runner that the `CI_RUNNER` repository variable names**, and all
  others on GitHub's hosted `xcode-27`. Trusted means that AJScanlan triggered the job from this
  repo's own branches. Set the variable to `ledgerkit-mac` for the self-hosted Mac, or to
  `xcode-27` for hosted runners. The Mac is a stopgap: hosted jobs kept failing with "The job was
  not acquired by Runner of type hosted", which means that no test ran.
- **The self-hosted Mac is shared with Whisper**, whose repo holds its setup steps
  ([CONTRIBUTING.md](https://github.com/AJScanlan/whisper/blob/main/CONTRIBUTING.md#set-up-the-ci-runner))
  and the check that refuses untrusted jobs. This repo is public, so never approve a fork's
  workflow run without reading its diff. A job there waits while the Mac is asleep or signed out,
  and GitHub drops it after 24 hours.
- **Select Xcode by SDK version, never by whether FoundationModels exists.** The framework
  shipped in the 26 SDK, so that test matches Xcode 26 and builds against the wrong API.
- **`.github/scripts/select-xcode.sh` picks the newest Xcode**, by SDK version and then build.
  It must stay newest and never become a pin, because a new SDK on the runner is what makes
  `sdkBuildIsPinned` fail. An earlier loop compared only the major version, chose 27.0 over
  27.3, and passed against a stale pin (M9-PLAN D72). The script is safe to run locally.
- **`.github/scripts/select-simulators.sh` picks the two simulators** and fails if the newest
  is older than its `newest_floor`. When you gate a test on a later 27.x, raise that floor, or
  the test can skip in CI while the job stays green.
- **The simulator job runs one test at a time.** Dozens of unrelated `Time limit was exceeded`
  issues in one run mean a starved runner, not a bug: in parallel, each limit also counts the
  time a test waits for a core. Don't raise the limits.
- **D72's other two parts are still open:** an app-build step, and `LEDGERKIT_DEVICE=1` on a
  self-hosted runner.
- **GitHub disables a scheduled workflow in a public repo after 60 days without activity**, and
  a disabled workflow doesn't run on pull requests either. It happened in December 2026, and
  six pull requests merged unchecked. If a pull request shows no checks, run
  `gh workflow list --all`, then `gh workflow enable ci.yml`.
- **CI does not set `LEDGERKIT_DEVICE`, `LEDGERKIT_PCC` or `LEDGERKIT_DEEP`.** Of M6's four
  residues, only `concurrentRequests` is re-asked there, because its check belongs to the
  session and not to a model. The other three are a manual step in each SDK pass.

## DocC

There are two catalogues: `Sources/LedgerKit/LedgerKit.docc` (a landing page and three
articles) and `Sources/Understudy/Understudy.docc` (which assumes no LedgerKit, per §10.1).
The `LedgerKit` scheme does **not** cover `Understudy`, so build both:

```bash
xcodebuild docbuild -workspace LedgerKit.xcworkspace -scheme LedgerKit -destination 'platform=macOS'
xcodebuild docbuild -workspace LedgerKit.xcworkspace -scheme Understudy -destination 'platform=macOS'
```

- **`docbuild` is the only link checker in this repo. Run it after you touch public doc
  comments**, and filter GRDB's own warnings out of the log.
- DocC cannot resolve *internal* symbols from public docs. Use plain code font for those, not
  double backticks. The dangling links it first found are in
  [ENHANCEMENTS.md](./ENHANCEMENTS.md) §2.
- **Don't add `swift-docc-plugin`.** SPM has no dev-only dependency, so every consumer would
  resolve it. Xcode's Product ▸ Build Documentation already previews, and `.spi.yml` hosts.

## The simulator and XcodeBuildMCP

- `xcodebuild -list` prints "Supported platforms … is empty". That is generated-scheme
  noise, not a failure.
- If two iOS 27.0 runtimes are installed, `name=iPhone 17 Pro,OS=27.0` is ambiguous.
  Address the simulator by UDID instead (M9-PLAN F41).
- **Whether the simulator can generate on-device has flipped twice.** It once reported
  `.available` and then failed with `SensitiveContentAnalysisML error 15`. Since the Beta 5
  OS update it has generated for real (M8 Phase 3). Re-check, and don't trust either answer.

The rest of this section applies only where the `xcodebuildmcp` CLI or MCP server is
installed. It was not on the development machine on 2026-12-22, so treat it as **unverified**
since then. It is the fastest way to *run* the demo: one step boots, installs, launches and
captures logs (52.6 s cold, measured 2026-08-25).

```bash
xcodebuildmcp simulator build-and-run --workspace-path LedgerKit.xcworkspace --scheme Projection --simulator-id <iPhone 17 Pro / iOS 27.0>
```

- **Always pass `--scheme` and `--simulator-id`.** Two stores of defaults exist, and they
  disagree. The CLI reads `sessionDefaults` from `.xcodebuildmcp/config.yaml`. The MCP
  `session_set_defaults` tool writes a separate store, and `persist: true` does not reach the
  yaml. A bare CLI command silently builds the wrong scheme on the wrong simulator and
  reports success. Keep the two in step by hand.
- `.xcodebuildmcp/config.yaml` is gitignored, because it pins a machine-specific
  `simulatorId`. Create it with `xcodebuildmcp setup`, or edit it by hand.
- The observation tools (`screenshot`, `snapshot_ui`) take no simulator argument. They fail
  with `MISSING_REQUIRED_PARAMETERS` until `session_set_defaults` has run in that session.
- **Drive the simulator with XcodeBuildMCP, not `mcp__Claude_Code_iOS_Simulator__control`**,
  which crashed repeatedly at M8 Phase 2. `build_run_sim` with session defaults set is one
  call.
- Call `wait_for_ui` immediately before `type_text` or `tap`, because snapshots expire
  between calls. **Tap a text field before typing into it**, or the typing silently does
  nothing.
- Build products and logs land in `~/Library/Developer/XcodeBuildMCP/workspaces/LedgerKit-*/`,
  not in Xcode's shared root. `logs/` holds the runtime and oslog captures for each launch,
  which is how you confirm that a launch was clean.
