# SlugApp functional design

**Proposal.** This chapter translates the workflow research into testable design choices. The [implementation plan](../implementation-plan.md) records the earlier rollout. For current decisions, see the [design philosophy](../design-philosophy.md) and the rules for [Copy Photos](../design-reference.md#targets), [metadata](../design-reference.md#metadata) and [Ingest](../design-reference.md#jobs).

The app helps a photographer move from a card or job folder to a reviewed, captioned set ready for editing or delivery. A useful first release should support this complete loop on local files. The product reference explains the workflows that motivated it, the interaction reference describes established photographer expectations, and the technology reference explains the performance trade-offs. [Product and workflows](01-product-and-workflows.md) · [Documented behaviors and shortcuts](05-documented-behaviors-and-shortcuts.md) · [Performance and technology](03-performance-and-technology.md)

## Domain model and ownership

| Object | Proposed ownership and behavior |
| --- | --- |
| **Source and physical file** | A source is an authorized folder or removable volume. A physical file has a location, format, identity, and observable version. The filesystem owns the file and its current contents. Maintain identity across an app-managed rename. Use a filesystem identity where available to recognize external moves, and treat an unresolved path as unavailable. |
| **Capture and companions** | A capture is a logical item that can contain a RAW, JPEG or HEIF, XMP sidecar, and camera voice memo. Pair within each folder using documented matching rules and expose the component filenames. Store which component serves each role for display, metadata, editor handoff, and output. Keep an ambiguous group visible and resolve it before operations that depend on a unique member. |
| **Review session** | Each open source has view state for sort, filter, focused capture, selection, and scroll position. Persist this state separately from file metadata. A folder may gain files while the user is reviewing it. |
| **Review marks** | Keep binary picks, graded ratings, and categories independent. Ratings and color labels travel with the image through standard XMP fields. Display where a mark is saved when its portability affects a handoff. |
| **Metadata draft and recipe** | A per-capture draft is editable until committed. A recipe stores chosen fields and their operations, such as set, append, or clear. A saved preset stores input configuration. Expand values against the target capture and job once when freezing an operation. |
| **Job and operation** | A job can hold optional client, assignment, creator, and output defaults. An operation has a frozen manifest of captures, physical inputs, planned paths, settings, and per-item results. Its receipt belongs to the operation history. |
| **Derived data** | Thumbnails, display previews, sort keys, and optional rendered previews are local and rebuildable. Originals, sidecars, recipes, and operation receipts are durable records with different retention needs. |

## Interaction contract

- **Opening the folder is the entry point.** Offer an open dialog, drag-and-drop, and recently authorized locations. Populate the review workspace progressively and restore the session’s sort, filter, and review position where available. Clarify source disappearance and provide a reconnect action.
- **Keep focus, selection, visibility, and marks independent.** Focus drives stepping and preview. Selection supplies the initial scope for a batch. Filters control visibility. Marks survive view changes. A sort or refresh should preserve selection by capture identity and keep the focused frame visible when it remains eligible.
- **Make the action scope legible.** A command on a pointer target can name that capture. A batch command shows the visible selection size and affected file count. Count hidden selected captures separately and resolve the scope before beginning a write. Reviewing or marking a selection never starts an image copy.
- **Keep keyboard review continuous.** From the review workspace, use shortcuts to open an image, move through the current order, record a decision, and compare similar frames. From a text field, typing and navigation keys belong to the active editor. Show shortcut assignments with commands, surface conflicts when customized, and give the same commands accessible labels and pointer entry points.
- **Make comparison stable.** A picture pair has a reference frame and an active candidate. Stepping changes the candidate and leaves the reference visible. Synchronized zoom is an explicit mode. A late preview result applies only to the capture and pane that requested it.
- **Expose edit and output scope.** A soft crop, if added, belongs to the capture and is applied to derivatives according to their output settings. Zoom and pan belong to the immediate view. External editor handoff lists the files or components being opened and returns an outcome for that launch. Editor completion is a separate event.

## File and metadata lifecycles

### Review and write metadata

Opening a source first gathers lightweight facts from the folder and resolves likely companions. A preview can display the best immediately available representation while the app loads an appropriate representation for fit or zoom. Changes made outside the app become visible after refresh and should invalidate stale metadata and previews while preserving the user’s position when possible. [Performance and technology](03-performance-and-technology.md)

Before committing changes to a capture, check its media format, current file version, and write permissions. Use XMP sidecars for supported RAW writes by default. Read and preserve unrelated fields from a compatible existing XMP record. Enable embedded JPEG writes after fixtures establish that the serializer preserves the image bitstream and unrelated metadata. Show when metadata policy permits a write and when the source is read-only.

A per-image save should report the result before advancing. If a selected write and next action succeeds, focus advances to the next eligible capture in the review order. If the write fails or the source version has changed, hold the unsaved draft in context and show the affected fields or file. A batch template previews the evaluated inputs on a sample, shows the affected fields, and reports partial outcomes by capture. Unselected fields pass through untouched. On unsupported or incompatible metadata, preserve the original record and show which field could not be applied. [Product and workflows](01-product-and-workflows.md) · [Documented behaviors and shortcuts](05-documented-behaviors-and-shortcuts.md)

### Plan and execute file operations

Use three states visible to the user. **Plan** fixes the selected captures, relevant companions, source versions, destination paths, and collision policy. **Run** records progress by physical component and destination. **Review results** shows completed, skipped, failed, and canceled components.

| Operation | Proposed completion condition |
| --- | --- |
| **Copy or ingest** | Each destination receives a complete file that passes the configured copy verification. Publish working copies to the review view only after their temporary copy is finalized. Report verification type and outcome per destination. |
| **Rename** | The frozen set of media and intended companions has the planned names, with source/destination conflicts identified before writes and partial actions explicitly recorded for recovery. Update the session’s identity mapping on success. |
| **Move, if added** | Follow the recorded plan for same-volume moves. For cross-volume moves, finish and verify destination copies before source removal. Report both portions when removal fails after a successful copy. |
| **Derivative output** | A new file is complete at its intended path. Record its source component, output dimensions and format, applied metadata and crop, and conflict resolution. |
| **External editor** | The selected files were submitted to the chosen editor or the launch failed. Edits made in the other app are reflected on refresh when its files or readable metadata change. |
| **Upload, if added** | A service result is recorded by item and destination. Surface queued, in progress, confirmed, failed, and uncertain outcomes. Reconcile an uncertain outcome using the service’s available evidence before offering a retry. |

For a multi-destination intake, the primary can become reviewable while a second copy is still running. If the second copy fails, keep the valid primary result and show the specific incomplete destination. On retry, compare the planned output and recorded result with the destination to determine whether the component is already complete. Reuse the frozen unique name and sequence value for the same component where the output is unambiguous. Replan conflicts explicitly. Intake leaves the source intact by default. A watch folder can be added later with a file-stability policy and defined handling of paired arrivals. [Product and workflows](01-product-and-workflows.md) · [Performance and technology](03-performance-and-technology.md)

## Responsiveness priorities

| User-visible milestone | Proposed engineering priority |
| --- | --- |
| First usable viewport | Enumerate and apply inexpensive filename order, then give visible thumbnails priority. Allow scrolling and cancellation while slower metadata keys finish gathering. |
| Next frame | Prioritize the active request over thumbnails outside the viewport and over speculative work. Evaluate nearby-frame loading under rapid forward, reverse, and jump navigation. |
| Image detail | Use an embedded preview where suitable and offer a higher-quality representation on demand if the format is supported. Distinguish camera-rendered and RAW-rendered output when dimensions or color affect review. |
| Concurrent ingest | Limit the I/O and decoding work allowed to compete with review. Track the per-destination operation independently of requests from the browsing view. |
| Reopen and rescan | Reuse versioned cached data. Invalidate results on changed inputs or relevant settings, and make on-demand rescans available for editors that rewrite metadata. |

The macOS implementation can use a native UI and file-access layer with a background media pipeline. Compare system image APIs against fixture coverage before choosing a decoder for a format. Measure time to the first usable grid, input-to-usable Preview latency at the median and 95th percentile, final rendering latency, and culling latency during copy. Record hardware, storage, representative formats, app cache state, and repeated-access conditions before setting performance budgets. [Performance and technology](03-performance-and-technology.md)

## Proposed delivery phases and acceptance

| Phase | Scope | Acceptance examples |
| --- | --- | --- |
| **1. Local review** | Open folders in place, enumerate and pair media, display grid and single-image or comparison preview, sort and filter, make local review marks, and open chosen components in an editor. | A folder of mixed supported formats presents a usable viewport during enumeration. A paired RAW+JPEG is one capture with both components visible on demand. Fast navigation produces the intended frame, including during quality changes. Filtering and sorting preserve marks and keep batch scope explicit. |
| **2. Complete the working loop** | Add copy/ingest with progress, a second destination, common caption fields, XMP persistence, metadata recipes, and a local derivative workflow. | The first finalized primary output is reviewable during ingest. A simulated second-destination failure records which copies completed and retries the missing work. XMP changes round-trip through an independent reader, earlier metadata survives, and a per-image save failure preserves the draft. A derivative conflict yields a deliberate rename or skip, with the source and existing destination preserved by default. |
| **3. Extend repeated workflows** | Evaluate a watch-folder workflow, richer template values, controlled vocabulary, linked comparison zoom, additional format support, and selectable upload providers. | A partly written arrival never appears as a finalized copy. Arrival order does not split a declared pair into silently conflicting names. A recipe is deterministic against a frozen input set. A transfer result reports a confirmed or uncertain outcome per file. An accessibility review exercises the full keyboard review loop and reads focus, selection, marks, and task state. |
| **Later decision. Archive indexing** | Evaluate persistent multi-folder search and offline proxies once the local review workflow is proven. | If selected, verify offline preview availability, indexing completeness, stale-entry recovery, path changes, export of key metadata, and independent restoration of the index. |

The first milestone is a reliable sequence of opening, reviewing, marking, and handing off a real folder. The second adds the complete intake-to-derivative path. Test both with disposable fixtures covering paired and unpaired media, unreadable inputs, late arrivals, existing sidecars, external changes, interrupted operations, and duplicate names.
