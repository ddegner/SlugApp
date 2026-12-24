# SwiftUI implementation status — 2026-12-04

**Historical checkpoint.** See the [review architecture](swiftui-review-architecture.md) for the Mac implementation and the [design reference](design-reference.md#code) for current responsibilities.

The SwiftUI implementation and the separately authorized concurrent Ingest changes were integrated on `main` in commit `7850291`. The independent interaction-fix patch remains available as a separate review artifact. This qualification did not push, deploy, or replace the existing `Build/Release/FrameReview.app`.

## Implemented

- Injectable defaults and disposable model/UI-host identities; serialized native/workflow checks and bounded qualification helpers.
- Immediate filmstrip selection on release, additional double-click behavior, stale pointer cancellation, and menu shortcuts respecting native shortcut ownership.
- A pure key router, per-window focus coordination, displayed-model metadata Tab order, controlled-value picker registration, and contextual Escape preserving Details and edits. Native marked-text state takes precedence.
- Stable per-capture marks and metadata draft sessions, narrow field observation, explicit mutations, checkpoint/autosave ownership, and task handles excluded from observation. Recovery availability observes busy tab identities.
- Pure preview request planning and a cancellable loader accepting committed targets synchronously, with frozen source/generation checks. Continuous transforms remain separate.
- Independent inspector sections and hidden-inspector suspension; feature state owners; centralized window registration; typed native drop boundary; shared photo accessibility descriptions and command-generated keyboard reference.
- Sources grouped under AppShell, Review, Preview, Metadata, Folders, and Transfers.
- Correlated timing instrumentation and memory-pressure cache/speculation trimming, retaining the normal 512 MiB budget.
- Portrait centering, filmstrip survival when Details is hidden, and a full-width SwiftUI folder drawer with subfolder icons and Up One Folder.

The viewport, filmstrip, drawer, Details, toolbars, and scenes remain SwiftUI. Native bridges retain the collection grid, folder outline, text responders, original-file/file-promise dragging, window registration, and display acknowledgment.

## Completed verification

- Shipping Release build succeeded; strict recursive code-signature verification passed. The SwiftUI source matched the frozen build when qualification finished. The integrated commit includes later changes to six Ingest-related source files and their workflow tests, outside that qualification snapshot; the earlier build result does not qualify those later changes.
- Six native UI regressions passed; the runner's timed CGEvent test explicitly skipped because injection permission was unavailable to that runner. Trusted standalone checks cover the filmstrip timing separately.
- Filmstrip release-to-Right at 50/200/700 ms passed in bottom/left orientations and 1-Up/Compare. Pinned-reference double-click passed in both orientations.
- A standalone 237-line behavior patch against the original dirty baseline built independently and passed the same filmstrip/Compare timing checks. Artifact: `../Build/Diagnostics/swiftui-implementation-2026-12-04/interaction-fixes.patch`.
- The broad model/integration run passed 63 groups. Its one timed-out group was isolated, a stale observation assumption was corrected, and all 17 ReviewTab tests then passed. Later focused state/write/focus checks passed 43 tests; the final four-test native focus suite passed, including picker traversal and the marked-text Escape guard.
- The native UI suite independently read back 20 distinct caption saves and verified retained editor focus.
- Final held-key qualification recorded 20 delivered events and correct targets in both 1-Up directions and Compare Left. Compare Right delivered 19 events and is an **invalid injection trial**, not a passing 20-event trial. Earlier incomplete receipt trials are retained; the recorder now records before adapters consume events and deduplicates receipts.
- UI soak before user-requested stop: 552 exact caption saves, 11,040 independently delivered navigation events, and 46 Compare-at-100% checks; 45.9 minutes represented by completed cycles.
- APFS ingest soak before user-requested stop: 84 verified rounds over two distinct temporary APFS volumes; each round independently checked source/destination SHA-256 for 32 JPEGs and 32 XMP sidecars at both destinations. Recorded active duration: 42.3 minutes.

## Open completion gates

The user asked to stop the long qualification runs. Both soaks and broad reruns were stopped, preserving partial reports. Neither soak completed the requested hour.

Warm-preview p95 improved in the earlier matched runs, but the required repeatable 20% improvement was **not achieved**. The first three 2,000-photo pairs improved approximately 17.4%, 19.0%, and 14.8%; two 10,000-photo pairs improved approximately 13.6% and 16.4%. The third 10,000-photo pair was not completed. Later diagnostic candidate comparisons also fell short. Two uninstrumented checks of the retained candidate measured 101.2 ms and 95.0 ms warm-preview p95 (98.1 ms mean of the two run p95s). The simpler Fit-only render experiment did not improve the matched run and was reverted.

Capture cadence was approximately 16.7 ms median with roughly 33–35 ms p95 gaps, despite requesting 120 Hz. Decode, submission, display acknowledgment, and observed pixels are distinct. Instrumented runs are excluded from qualification.

The final three-pair performance gate, matched first-viewport/caption/memory guardrails, a valid 20-event Compare Right trial, and one-hour final soak remain open. First-viewport and independent-readback caption benchmark tools are maintained but their final matched matrix was not completed. Genuine authorized camera RAW/JPEG fixture coverage was unavailable; synthetic RAW/model checks are not a replacement for it.

## Artifacts

- Release app: `../Build/QualificationIsolated/Build/Products/Release/FrameReview.app`
- Architecture: `swiftui-review-architecture.md`
- Reproduction/measurement tools: `../tools/qualification/README.md`
- Raw test logs, immutable candidate binaries, baseline snapshot, source manifests, measurements, and partial soak reports: `../Build/Diagnostics/swiftui-implementation-2026-12-04/`
