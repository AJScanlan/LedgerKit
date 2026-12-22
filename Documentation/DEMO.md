# The Projection demo app

Read this before you change the app in the top-level `Projection/` directory, or record it.
The app shows two things: recovery from a kill in mid-stream (DoD-1) and a one-line provider
swap (DoD-2). It uses only LedgerKit's public API.

## Building it

```bash
xcodebuild -workspace LedgerKit.xcworkspace -scheme Projection -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=27.0' build
```

- `LedgerKit.xcworkspace` ties together the root package, the app, `Documentation/`,
  `Formal/` and a playground. **The package is referenced as `location = "group:"`.** The empty
  location means the workspace's own directory, and it is what gives the workspace its
  `LedgerKit` and `Understudy` schemes.
- New `.swift` files under `Projection/Projection/` are picked up with **no
  `project.pbxproj` edit** (`PBXFileSystemSynchronizedRootGroup`).
- Package *dependencies* do need hand edits there: `XCRemoteSwiftPackageReference`,
  `packageReferences` and a product dependency. The links to `LedgerKit` and `Understudy` were
  also patched in by hand, so treat that file as load-bearing.
- **`microsoft/SwiftStreamingMarkdown` is pinned to `branch: main`**, because it depends on
  `highlightswift` at an unstable version, and SPM refuses to mix that with a `from:`
  requirement. So every resolve hits the network, and a build can fail with a bare
  `Could not resolve package dependencies:`. Re-run before you believe it. Read the whole log,
  not a grepped tail: that line and `** BUILD SUCCEEDED **` look equally like the end.
- The package costs seven transitive dependencies, and assistant turns surface to VoiceOver as
  **editable text fields** (M8-PLAN §5, Phase 2).

## How it fits together

`ProjectionApp` opens the store, then `AppModel` owns the store, the **one**
`GenerationDriver(` construction and the rendered throw channel (D55). The screens are
`ConversationListScreen`, `ChatScreen`, `ChatComposer`, `MessageBubble`, `AssistantMarkdown`
(in `MarkdownMessageText.swift`), `TypingIndicator` and `RenameConversation`.

- **The pacer owns the cadence, not the provider.** `StreamingPartialSource` holds the newest
  partial as a *target* and releases a prefix at about 100 characters a second. A real provider
  is both too fast and lumpy, and no per-character animation can smooth a lump that arrives in
  one frame. This is sound only because partials are cumulative and monotonic.
- **Pace only what arrives after the view is watching.** Text already present was read from the
  log, and typing it out replays history.
- **`--uitest`** selects `ScriptedLanguageModel` and a throwaway store per launch, so
  `ProjectionUITests` asserts the app and not a model. Its assertions key on accessibility
  labels.
- **The Claude wiring for DoD-2 stays on branch `m8-dod2-claude`**, by decision (M9-PLAN D69).
  When that was decided (2026-09-28), no tagged `ClaudeForFoundationModels` release built
  against the Xcode 27.0 GA SDK, and pinning `main` to a vendor revision is ruled out (M8-PLAN
  D58). The evidence for DoD-2 is the log, not a build file.

## Timing a demo on the on-device model

The model is prefill-dominated (M8 Phase 3, simulator): cold, 7.1 s to the first token and then
344 characters in 1.34 s; warm, 4.0 s and then 2.6 s.

- So a partial exists with no terminal for only 1.3 to 2.6 s, and no fixed `sleep` reliably lands
  a kill in mid-stream. **Trigger off the log:** poll `events` until `deltaAppended >= N`.
- **Warm the model with a throwaway generation first.** About 3 s of the cold latency is ANE load.

## Recording the simulator

All measured while shooting `assets/dod1.gif` at M8 Phase 3.

- Record with
  `xcrun simctl io <device> recordVideo --codec h264 --mask black --force <out.mov>`, and stop it
  with `kill -INT`. **Don't use XcodeBuildMCP's `record_sim_video`: it loses the file.** It
  ignores `outputFile` on `start`, reports `SUCCEEDED`, then on `stop` tries to move from
  `/axe-video-*.mp4` at the filesystem root and fails.
- **Hold for about 30 s after the last on-screen action.** The recorder discards 7 to 9 s of tail
  on SIGINT.
- **A recorder killed uncleanly leaks a host-recording claim.** Every later start fails with
  `Resource busy: Host recording is already in progress`. The claim survives the process dying,
  the panel's `detach` and killing the `claude-ios-sim` helper. Only `simctl shutdown` and `boot`
  clear it. The live panel and the recorder otherwise coexist, so don't chase the helper.
- **The capture has a variable frame rate** (about 14.5 fps on average). Normalise it with
  `-fps_mode cfr -r 24` before any timestamp arithmetic. AVFoundation reported a 77.7 s file as
  93.6 s, where `ffprobe` was right. Current ffmpeg has dropped `-vsync` for `-fps_mode`.
- The ffmpeg used then had **no `drawtext`** filter (no libfreetype), so label contact sheets by
  grid position.
- **Enter text with `printf '…' | xcrun simctl pbcopy <device>`**, then tap the field twice and
  tap Paste. The simulator-control `text` action silently never delivered a keystroke in this
  repo. Composing off camera also keeps the Paste and AutoFill callout out of the take.
- **Crop the status bar** (`crop=1206:2492:0:130` on an iPhone 17 Pro). It carries no
  information, shows the black dynamic-island mask, and makes a splice between two takes visible.
