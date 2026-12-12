# Designing Frame Review around a photographer’s working day

On the second card from a shoot, a photographer should be able to choose the card, recognize the destination and filename, and press Start. On the first card from a new assignment, the slug, template, and caption should be within reach in that same window.

**Give the most space and the shortest path to the work that repeats. Keep enough context visible to tell whether the next action is right.** A destination may change once a week and still deserve a place on every transfer. A rating may change on every frame and deserve both a single keystroke and an immediately visible result.

## What Ingest gets right

| What the photographer sees | Design decision to carry forward |
| --- | --- |
| Source, Destination, and Naming sit across the top. The destination’s folder name is prominent, with its parent path underneath. A configured backup gets its own row. | Put the facts someone needs to check together. Use the name for recognition and the path to distinguish similar folders. Give a missing destination a **Reconnect** action on its row. [Ingest layout](../Sources/FrameReviewApp/Transfers/IngestOptionsView.swift) |
| Naming shows the job slug and next number when the active rules use them, with an example underneath. The pencil opens the patterns. Before a source supplies a capture date, the example can show `YYYYMMDD`. | Leave the assignment value and its consequence visible. Keep the rule that produces it one edit away. Distinguish an example from a checked result. [Naming](../Sources/FrameReviewApp/Transfers/IngestNamingSection.swift) |
| A divider gives the rest of the window to Metadata. The template sits beside the heading, the caption expands to fit the text, and Creator Defaults folds away. | Give the photographer one readable, editable caption. A desk template can put its credit field near Caption. A portrait template can use a different field order. Keep that order stable as photos change. Saving a reusable template is a deliberate action. [Metadata form](../Sources/FrameReviewApp/Transfers/IngestMetadataSection.swift) |
| Focus starts in Source. Arrows move between sources, Space toggles the highlighted source, and Tab moves to Naming, then Template and the assignment fields. Start can reveal the first blocking field and announce the problem. | Give practiced users a predictable route through the decisions they make. Keep occasional setup controls reachable. Put recovery where the photographer can act on it. [Keyboard navigation cases](../Tests/FrameReviewAppTests/MetadataTabNavigationTests.swift) · [Start validation](../Sources/FrameReviewApp/Transfers/Ingest.swift) |

The visual hierarchy comes from alignment, spacing, a few headings, and quieter secondary text. The small plus and pencil work because they sit beside the thing they change. Use a visible verb for an unfamiliar action. One detail worth tightening is the collapsed Creator Defaults summary. In the inspected layout its list of field names runs past the available width. The section name can stand alone until there is a job-specific exception worth showing.

Apple recommends placing frequently used controls above disclosures and keeping the disclosure next to its subject. Nielsen Norman Group recommends observing which controls people actually use before deciding what to fold. Camera Bits describes card intake as a background task and keyboard culling as a repeated decision on each frame. [Apple disclosure controls](https://developer.apple.com/design/human-interface-guidelines/disclosure-controls) · [Progressive disclosure research](https://www.nngroup.com/articles/progressive-disclosure/) · [Camera Bits on Ingest](https://docs.camerabits.com/support/solutions/articles/48000207409) · [Camera Bits on Preview](https://docs.camerabits.com/support/solutions/articles/48001144384-the-preview-window)

## Order of work

### 1. Copy Photos and Rename Selection

Copy Photos shows just the parent path and resolved folder name. Expand the row to change the destination, folder pattern, file type or completion action. The menu selects a template without opening the form. One press starts a clean copy. Conflicts pause the job for a decision. [Copy setup](../Sources/FrameReviewApp/Transfers/CopyPhotoOptionsView.swift) · [Checks and copy](../Sources/FrameReviewApp/Transfers/CopyPhotos.swift)

Rename uses the same row to show the selection count, original name and first result. Edit the prefix and padded first number together. Keep an explicit **Review Plan** step for in-place changes and preserve the single-photo inline editor. [Rename setup](../Sources/FrameReviewApp/Transfers/RenameOptionsView.swift) · [Plan and commit](../Sources/FrameReviewApp/Transfers/TransferViews.swift)

### 2. Protect the culling loop in Contact Sheet and Preview

On a narrow Contact Sheet, give active filters and Sort priority when toolbar items overflow. Keep filter stars grouped with the controls for *which photos I see*, and marking stars with *this photo or selection*. In Preview, try showing Pin Reference when Compare is active so a long filename has more room in single-photo view. Keep Fit/100%, tag, and rating directly operable with Details closed. When Details is open, let the photographer edit Caption and return focus to the same photo. Preserve custom toolbar layouts and explicit batch selections. [Review workflow](implementation-plan.md#1-review-and-compare) · [Preview](../Sources/FrameReviewApp/Preview/PreviewView.swift)

### 3. Align the editors and remaining windows

| Window | Proposed change |
| --- | --- |
| **Batch Template** | Keep one resizable window beside the photos. Choose a template above the assignment fields. Use Ingest’s pencil, drag handles, and field search. Show checked fields and explicit clears together. Put the folder beside **Apply to N Frames** and exclude hidden selections from that count. Keep the draft open for the next group. [Batch editor](../Sources/FrameReviewApp/Metadata/TemplateEditor.swift) |
| **Export and Capture One** | Lead with the exporter or catalog, destination, required inputs, and any excluded files. Fold optional exporter settings. Keep **Check Result** visible for an uncertain export. The catalog sheet already shows Catalog Name only when creating a catalog. [Export](../Sources/FrameReviewApp/Transfers/ExportWindow.swift) · [Catalog sheet](../Sources/FrameReviewApp/AppShell/FrameReviewApp.swift) |
| **Activity, Log, and Settings** | Use the existing footer for progress and issues while the photographer keeps culling. Open the affected job in Log for file details and recovery. Keep creator identity, editor preferences, and keyboard mapping in Settings. Offer an assignment override where it affects the job. [Progress and Log](implementation-plan.md#3-one-place-to-check-progress) · [Settings](../Sources/FrameReviewApp/AppShell/WorkspaceView.swift) |

## How to decide whether a change earns its place

1. **Establish the baseline.** Walk through a deadline assignment with a long caption and a portrait edit with RAW+JPEG pairs. Record which controls are used per frame, per card, and per job. Count clicks, disclosures opened, keyboard-to-pointer switches, and time to finish. Use the results to revise the proposed order.
2. **Compare the same tasks on both layouts.** With a saved Copy preset, change the slug, identify the first output path and file type, and copy using only the keyboard. Cull 50 frames, compare two, type a caption, and return to the grid. Check selection, focus, and time from a navigation key to the correct image while a transfer runs. Compare with the app’s existing benchmark on the same material. [Benchmark method](benchmark-method.md)
3. **Test where simplicity could hide a mistake.** Try a disconnected backup, a filename collision, and a filtered selection. Ask the photographer to identify the affected folder or frames and the corrective action before committing. Check the same tasks at laptop width, with keyboard alone, and with VoiceOver. Aim for nine in ten observed runs to finish from the main controls. Score per-frame and per-job work separately so a long cull cannot hide slow setup. Also require correct files and destinations and zero added steps per frame.

The visual inspection covered the installed Frame Review 0.1.1 build 2.1 Ingest and Contact Sheet with no card connected. The populated-source keyboard route and other window comparisons come from the project source and test cases. The rollout and its targets are proposals for testing.
