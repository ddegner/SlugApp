# A 2,000-photo Save and Undo on Archive-1

## Working while the server saves · 29 December 2026

The Mac used to wait for the current save to finish before accepting several commands or changing folders. It could already read another photo between Save replies. Build 82 keeps the command order and lets the photographer move on. It also returns progress during metadata Undo and Redo. On Archive-1 the extra turns during Undo had a measurable cost.

### Time until the next action

[The Mac test](../Tests/FrameReviewAppTests/ServerBackgroundTests.swift) uses 41 disposable photographs, starts a rating change on 40 and holds the first save reply for 500 ms. Each action starts a fresh run. The second column of timings uses the focused server suite on the final sources. The preview test inspects the last photo and waits for a decoded 1,280-pixel request. The caption test waits for editable fields and enters text. The command test submits Duplicate. The folder test waits for the child listing to be displayed by the review model. Stop measures both the immediate Activity change and the settled result.

| Mac review controller | Build 81 | Build 82 |
| --- | ---: | ---: |
| View next photo | 63.23 ms | 58.97 ms |
| Accept next command | 524.53 ms | 0.10 ms |
| Type next caption | 30.54 ms | 35.90 ms |
| Open child folder | 539.12 ms | 28.58 ms |
| Show Stop requested | 0.39 ms | 0.06 ms |
| Receive stopped result | 512.42 ms | 507.20 ms |

Run `SLUG_MEASURE_SERVER=1 tools/qualification/run-tests.sh --filter heldSaveMeasurements` for the current implementation. This measures the controller with an in-process session, including its simulated read delays. It excludes physical keystrokes and screen presentation. Small differences in the fast paths vary with Mac load.

### A live worker on each host

A separate Mac client used the release worker over local pipes on macOS and a persistent SSH stream to Archive-1. During a 40-photo caption save, the client requested a preview and editable fields for the 41st photo at the first progress reply. It then followed each build’s folder rules. Build 81 finished the remaining save before listing the child. Build 82 listed it immediately in a separate visit on the same connection. Releasing the old visit costs one additional request after its work finishes. No extra request is needed to create a visit.

| Time from request | Mac 81 | Mac 82 | Archive-1 81 | Archive-1 82 |
| --- | ---: | ---: | ---: | ---: |
| First Save progress | 27.10 ms | 24.94 ms | 917.07 ms | 905.64 ms |
| Next preview reply | 3.54 ms | 3.34 ms | 82.45 ms | 75.28 ms |
| Next caption fields | 1.33 ms | 1.09 ms | 58.91 ms | 39.76 ms |
| Open child folder | 7.90 ms | 0.28 ms | 2,056.88 ms | 39.03 ms |
| Stop reply from a progress boundary | 1.61 ms | 1.56 ms | 108.48 ms | 101.15 ms |

Stop used a separate run with no intervening reads. It kept 32 verified photographs on the Mac and 11 on Archive-1 in both builds. A request during publication must also wait for the next safe boundary. In these Stop runs the first boundary took 24.96 and 24.18 ms on the Mac, 869.41 and 899.07 ms on Archive-1.

### Full Save and Undo, 2,000 photos

| Host and command | Build 81 | Build 82 | Round trips 81 → 82 |
| --- | ---: | ---: | ---: |
| Mac Save | 1.461 s | 1.352 s | 63 → 63 |
| Mac Undo | 1.764 s | 0.966 s | 1 → 63 |
| **Mac total** | **3.225 s** | **2.318 s** | **64 → 126** |
| Archive-1 Save | 165.931 s | 161.907 s | 187 → 181 |
| Archive-1 Undo | 139.711 s | 154.171 s | 1 → 175 |
| **Archive-1 total** | **305.642 s** | **316.078 s** | **188 → 356** |

Archive-1 Save took 4.024 s less. Undo took 14.460 s more. The two commands took 10.436 s longer together (3.4%). Previously the worker held the connection throughout Undo. With progress, the median interval between replies on Archive-1 was 866 ms during Save and 861 ms during Undo. The longest intervals were 2.452 s and 1.424 s. Disk and network stalls can extend these intervals. Each reply gives reads and Stop a turn. The cursor checks after 32 publications or 750 ms, whichever comes first, once the current photograph has settled.

The baseline was `31c3185` (build 81). Both new workers used the same build 82 sources. Each timed run used fresh 752-byte JPEGs, a new XMP caption per photo and one Undo. We checked the caption and filename of all 2,000 sidecars, the exact Undo set, every original JPEG byte and the absence of extra files after Undo. The Linux runs used disposable fixtures in **Slug Server Test/State** on Archive-1. Each duration includes the final reply and decoding. It excludes connection setup, listing and independent verification. One pair per host with normal background work cannot separate network cost from variation in storage latency.

Use [the batch tool](../tools/qualification/slug-server-metrics.py) with `--batches --progress` to exercise both progress loops. Its smaller groups and its 2,000-photo group also check receipt growth.

## Earlier storage measurements

**Performance and recovery checks · 28–29 December 2026 · build 80.** The slow part was waiting for storage. In the first measurement on Archive-1, the worker waited for syncs for 166.75 of 171.72 seconds during Save and 181.88 of 184.89 seconds during Undo. Rendering the caption took 2.14 seconds across 2,000 photographs. There were no full folder rescans during either command.

## Full commands over SSH

| Operation | Before | After | Time saved | Reduction |
| --- | ---: | ---: | ---: | ---: |
| Save | 167.091 s | 166.540 s | 0.552 s | 0.3% |
| Undo | 185.018 s | 169.966 s | 15.052 s | 8.1% |
| **Save and Undo** | 352.109 s | 336.505 s | 15.604 s | 4.4% |

Save was effectively tied over SSH. Storage waits fell by 12.16 s. The time outside those waits rose by 11.61 s, including 184 additional round trips. One pair of runs cannot isolate the exact network cost.

Undo accounted for nearly all the improvement. It eliminated a separate cleanup wait worth 47.20 s in the first run. The remaining waits took longer in the second run. For example, the 95th percentile for syncing the photo directory during Undo went from 40.01 ms to 78.95 ms.

A Mac test client used the app’s messages over one live SSH stream per run. Both workers ran in **Slug Server Test** on Archive-1. The original worker answered once. The updated worker returned 185 replies including the final Save result. Its median interval was 873.29 ms, the 95th percentile 1,120.46 ms and the longest 1,680.05 ms. Median ping time on each stream was 58.73 ms before and 45.78 ms after. Undo used a single request both times.

Each run started with a fresh set of 2,000 small JPEGs. We checked every target and sidecar name in the result, the exact Undo set, every original JPEG byte and the absence of extra files afterward. Commands include reply transfer and decoding. They exclude connection setup, listing, independent verification and Mac UI work. Each column is one observed run with normal host activity. Disk load and network latency vary.

### Time by step over SSH

| Elapsed seconds | Save before | Save after | Undo before | Undo after |
| --- | ---: | ---: | ---: | ---: |
| Wait for intent and any staged file | 78.269 | 61.816 | 44.323 | 53.894 |
| Sync the photo directory | 40.925 | 43.863 | 47.151 | 58.977 |
| Sync cleanup separately | — | — | 47.203 | — |
| Sync the verified result | 41.687 | 43.050 | 42.452 | 53.753 |
| Sync job start and final receipt | 0.091 | 0.084 | 0.132 | 0.103 |
| Preflight the Undo changes | — | — | 0.076 | 0.078 |
| Validate each photograph | 0.109 | 0.108 | 0.145 | 0.151 |
| Render or reconstruct metadata | 2.123 | 2.158 | 0.254 | 0.252 |
| Prepare the reverse changes | 0.065 | 0.061 | 0.091 | 0.093 |
| Encode journal entries | 0.451 | 0.441 | 0.459 | 0.452 |
| Append journal entries | 0.122 | 0.095 | 0.127 | 0.123 |
| Write the staged file | 0.066 | 0.060 | — | — |
| Read back the staged file | 0.070 | 0.069 | — | — |
| Rename the staged file | 0.440 | 0.454 | — | — |
| Read back the published file | 0.139 | 0.141 | — | — |
| Update the folder index | 0.449 | 0.435 | 0.137 | 0.138 |
| Encode and write the final receipt | 0.083 | 0.093 | 0.067 | 0.097 |
| All other work and communication | 2.003 | 13.608 | 2.401 | 1.857 |
| **Full command** | 167.091 | 166.540 | 185.018 | 169.966 |

Before, the worker spent 40.014 s syncing the intent and 38.255 s syncing the staged file. After the change those calls took 61.561 s and 44.763 s individually. The two waits overlapped. Their combined elapsed time fell from 78.269 s to 61.816 s. The table counts that interval once. Save used 8,004 sync calls in each run. Undo fell from 8,004 to 6,004 because one directory sync per removal now covers both operations. The remaining time includes protocol round trips, checks outside the timers, removal moves and unlinks. A dash marks a step that did not run separately. Times are rounded independently.

### Individual wait times over SSH

Each entry is the median / 95th percentile per call. There were 2,000 calls for each applicable step. The original worker timed the intent and staged file separately.

| Wait in milliseconds | Save before | Save after | Undo before | Undo after |
| --- | ---: | ---: | ---: | ---: |
| Intent | 18.96 / 33.51 | 25.61 / 53.15 | 19.88 / 37.57 | 20.67 / 77.06 |
| Staged file | 16.97 / 33.61 | 20.27 / 35.83 | — | — |
| Both waits together | — | 25.76 / 53.36 | — | — |
| Photo directory | 17.83 / 35.40 | 19.85 / 36.30 | 20.89 / 40.01 | 23.38 / 78.95 |
| Separate cleanup | — | — | 21.13 / 41.72 | — |
| Verified result | 19.57 / 34.99 | 20.15 / 36.45 | 19.27 / 38.32 | 20.62 / 74.91 |

A separate 40-photo test with the final worker received progress after 11 photos in 954 ms. At that point the Mac received a preview of another photo in 86 ms and its metadata in 53 ms. Stop took 160 ms to acknowledge once sent. A Stop requested during a save may also wait for the next reply. One Undo reversed the 11 completed changes. This test used the release worker without timers.

## What changed

[Protect the next keystroke and account for every edit](design-philosophy.md#slug-server). A long edit still has one job ID, a fixed selection in the accepted order and one Undo for the verified changes. See the [job rules](design-reference.md#jobs), [checklist](verification-checklist.md#jobs-and-recovery) and [worker regressions](../Tests/SlugWorkerTests/HistoryParityTests.swift).

- **Save.** The worker writes one private file. It waits for that file and its [recovery record](../Sources/SlugWorker/MetadataLog.swift) together. Both must succeed before it can publish. It checks the staged bytes, installs the file, syncs the directory, checks the published bytes and syncs the result before making another change.
- **Undo.** When removing a sidecar that this edit created, the durable intent contains the entire sidecar for Redo. The [worker](../Sources/SlugWorker/Directory.swift) moves it aside, checks its identity and the absence of the public name, unlinks the private file and syncs the directory once. Replacements still keep the previous file until the replacement is durable and verified.
- **Unchanged photos.** Each gets a result. An unchanged row can share the next intent or final receipt sync. Before a progress reply, the worker always syncs the result.
- **Progress and Stop.** Ordinary multi-photo Save reuses the existing metadata progress messages. The [Mac](../Sources/FrameReviewApp/Server/ServerReview.swift) can request previews, read visible fields for unrelated photos or stop. Each reply comes between photographs, after about 750 ms of work or 32 photos, whichever comes first. A single slow photograph can take longer. Undo still checks the whole selection first and returns one final reply.

## Archive-1 storage measurements

The first runs used a local pipe on Archive-1, with the test photos and recovery records on the same Btrfs volume in **Slug Server Test**. All workers ran inside restricted Docker containers with four CPUs and 3 GB of memory. Temporary release builds timed each operation. The timing code stayed out of the product.

The worker received 2,000 separate 752-byte JPEG fixtures and a literal caption. Save created a new `.jpg.xmp` for each. Undo removed the new sidecars. The test checked the result for every target, read each caption back and compared every JPEG byte for byte. Timing started with each command and ended with its final decoded reply. Fixture setup, process startup, listing and independent verification were outside the timers.

| Archive-1 local pipe | Save | Undo | Sum |
| --- | ---: | ---: | ---: |
| Original worker, one reply | 171.718 s | 184.893 s | 356.610 s |
| New storage code, one reply | 146.283 s | 133.915 s | 280.199 s |
| First progress setting, 150 ms or 32 photos | 155.239 s | 139.849 s | 295.088 s |

The single-reply comparison isolates the storage change as far as a live disk allows. The first progress setting made 707 replies. Its median interval was 212 ms and the longest was 964 ms. A separate repeat of the same caption before that Undo took 4.019 s and 66 syncs. It changed no files and is excluded from the sum. At the measured SSH latency, hundreds of round trips could consume the time saved on disk. The final SSH comparison includes the connection.

### Storage alone, by step

The same ordinary single request went through both workers. All values are accumulated seconds. A dash means the step did not run separately. The last row before the total includes uninstrumented checks, removal moves and unlinks, request handling and response transfer.

| Elapsed seconds | Save before | Save after | Undo before | Undo after |
| --- | ---: | ---: | ---: | ---: |
| Wait for intent and any staged file | 81.265 | 59.541 | 44.338 | 42.685 |
| Sync the photo directory | 42.690 | 40.590 | 47.336 | 47.270 |
| Sync cleanup separately | — | — | 46.586 | — |
| Sync the verified result | 42.701 | 41.168 | 43.511 | 41.136 |
| Sync job start and final receipt | 0.094 | 0.091 | 0.107 | 0.100 |
| Preflight the Undo changes | — | — | 0.091 | 0.120 |
| Validate each photograph | 0.112 | 0.113 | 0.157 | 0.160 |
| Render or reconstruct metadata | 2.139 | 2.152 | 0.269 | 0.264 |
| Prepare the reverse changes | 0.061 | 0.061 | 0.095 | 0.096 |
| Encode journal entries | 0.434 | 0.432 | 0.454 | 0.441 |
| Append journal entries | 0.120 | 0.097 | 0.125 | 0.123 |
| Write the staged file | 0.067 | 0.059 | — | — |
| Read back the staged file | 0.069 | 0.069 | — | — |
| Rename the staged file | 0.441 | 0.444 | — | — |
| Read back the published file | 0.150 | 0.148 | — | — |
| Update the folder index | 0.462 | 0.459 | 0.142 | 0.133 |
| Encode and write the final receipt | 0.066 | 0.086 | 0.085 | 0.068 |
| All other work and communication | 0.845 | 0.775 | 1.595 | 1.319 |
| **Full command** | 171.718 | 146.283 | 184.893 | 133.915 |

Before, the worker spent 41.547 s syncing the intent and 39.718 s syncing the staged file. After the change those calls took 59.353 s and 40.572 s individually. The two waits overlapped. Their combined elapsed time fell from 81.265 s to 59.541 s. The table counts that interval once.

Each cell below gives the median and 95th percentile for one wait. The baseline measured the two sequential waits separately. It had no combined timer.

| Wait in milliseconds | Save before | Save after | Undo before | Undo after |
| --- | ---: | ---: | ---: | ---: |
| Intent | 19.39 / 35.24 | 24.89 / 51.21 | 19.40 / 37.70 | 19.46 / 34.49 |
| Staged file | 18.19 / 34.41 | 19.31 / 33.37 | — | — |
| Both waits together | — | 24.94 / 51.23 | — | — |
| Photo directory | 19.31 / 36.67 | 18.93 / 34.85 | 22.00 / 41.16 | 21.57 / 37.91 |
| Separate cleanup | — | — | 21.07 / 40.27 | — |
| Verified result | 19.83 / 36.84 | 19.18 / 34.72 | 19.23 / 39.12 | 19.14 / 33.78 |

### Other paths and limits

A smaller paired run covered operations that create different recovery records. Each row used 20 JPEGs and one final reply. Replacing existing XMP took slightly longer in this sample. A replacement still requires two directory syncs. These figures do not establish a speedup for rewriting existing sidecars or embedding in large images.

| Operation | Original seconds | New storage seconds |
| --- | ---: | ---: |
| Create | 1.619 | 1.417 |
| Apply the same caption | 0.504 | 0.118 |
| Replace | 2.007 | 2.088 |
| Undo replacement | 2.205 | 1.726 |
| Undo creation | 1.805 | 1.705 |

The [batch runner](../tools/qualification/slug-server-metrics.py) accepts `--batches --progress` to exercise the app's requests and `--batches` for a single reply. On the Mac's internal APFS volume, the release worker with progress took 2.967 s for 2,000 new sidecars and 1.652 s for Undo. At 50, 100, 200, 500 and 2,000 photographs both modes restored the original bytes. The Mac results are a separate host check.

## Recovery checks

- The [worker tests](../Tests/SlugWorkerTests/HistoryParityTests.swift) forced a sync failure on either handle, checked that no sidecar was published, and covered torn records, unchanged rows, stale continuations, Stop, duplicate job IDs and exact Undo and Redo. The [Mac session test](../Tests/FrameReviewAppTests/ServerSessionTests.swift) checked focus, selection, an unrelated visible photograph and one Undo after Stop.
- The [process test](../tools/qualification/slug-wire-smoke.py) dropped the first ordinary Save reply and connected to a new worker. Only the verified photos could be reversed. Repeating the command returned the same receipt. Undo, Redo and a second Undo restored the expected files. This ran on both hosts, alongside the existing lost template reply and interrupted RAW companion tests.
- On Archive-1 a disposable fault build exited immediately before or after installing the second sidecar, after moving a sidecar aside for removal, and after unlinking it before the directory sync. A fresh worker identified one uncertain file, retained the verified changes, left later files untouched, refused unsafe Undo and never repeated the command. Both interrupted removals retained the full XMP bytes in the intent. A simulated full disk while staging the second file left the first change undoable.

These checks exercise worker termination, lost replies, simulated errors and torn records. Sudden hardware power loss was outside the test. No installed worker, pairing or personal photograph was changed.

---

## Historical investigation and proposal

**Superseded · 28 December 2026.** The first Mac experiment and proposal below preceded the Archive-1 measurements. The implemented change keeps every modified file’s verified result durable before the next change. It avoids groups of pending changes.

### What was timed

The [qualification run](verification.md#slug-server-0174-80--28-december-2026) took **189.500 seconds on Archive-1** and **2.639 seconds on the Mac**, about 72 times as long. That works out to 94.75 ms and 1.32 ms per photo respectively. The log and final receipt together were smaller on Linux, about 1,525 bytes per photo versus 1,671 on the Mac.

The [benchmark](../tools/qualification/slug-server-metrics.py) times one ordinary Save request and its reply over local pipes. A running worker receives all 2,000 IDs and one caption. It creates one new XMP sidecar per small JPEG. The timer excludes fixture setup, worker startup, listing and Undo. No SSH round trips, RAW rewrites or Batch Template continuations contribute to this number.

Both photo and receipt directories were on the test volume. The [Linux launcher](../tools/slug-server/launch-linux.sh) uses bind mounts. Archive-1 used Btrfs on a USB-connected mechanical disk. The Mac used APFS on its internal SSD. In the ten-minute interval containing the later 2,000-photo run, host statistics showed the disk busy 62% of the time and the CPUs 92% idle. Disk activity reached 93% in the preceding interval and fell to 3% in the following one. Other work overlapped qualification. Those host averages cannot divide the delay among Slug, concurrent work, the filesystem and the hardware.

### Where the waits come from

[Save](../Sources/SlugWorker/SlugWorker.swift) processes the accepted photos in sequence. It uses the [shared metadata rules](../Sources/SlugWorker/Rendering.swift) to work out what to change. For each new sidecar the worker then waits four times.

1. [MetadataLog](../Sources/SlugWorker/MetadataLog.swift) syncs the intended change and the information needed to reverse it.
2. [Directory.publish](../Sources/SlugWorker/Directory.swift) writes and syncs a private file, then checks its bytes.
3. The worker installs the file without overwriting another file, syncs the containing directory and checks the published bytes.
4. MetadataLog syncs a record of the verified result.

Starting the log and committing the [final receipt](../Sources/SlugWorker/Journal.swift) add two syncs each. Replacing a sidecar adds a directory sync after removing the displaced file. An unchanged photo still gets a synced result.

[Swift Foundation](https://github.com/swiftlang/swift-corelibs-foundation/blob/main/Sources/Foundation/FileHandle.swift#L592-L601) uses `fsync` on Linux. [Linux documents](https://man7.org/linux/man-pages/man2/fsync.2.html) why file contents and the directory entry require separate attention. [Btrfs can log changes](https://btrfs.readthedocs.io/en/stable/btrfs-man5.html) without committing the whole filesystem. These are counts of calls. Physical drive flushes and elapsed time need separate measurements.

### What the Mac experiment established

A temporary release worker timed the syncs and counted full folder listings during Save. It ran the current and experimental paths twice each, in the order current, experimental, experimental, current. Each run used 2,000 fresh JPEG copies. Times are the two observed ranges, rounded to milliseconds. Host load differed from qualification.

| Operation | Current syncs | Experimental syncs | Current seconds | Experimental seconds |
| --- | ---: | ---: | ---: | ---: |
| Create sidecars | 8,004 | 6,004 | 1.407–1.408 | 1.370–1.378 |
| Apply the same caption again | 2,004 | 4 | 0.624–0.637 | 0.512–0.529 |
| Replace sidecars | 10,004 | 8,004 | 2.214–2.220 | 2.048–2.115 |

No save triggered a full folder rescan. Syncs accounted for 197–203 ms of each original create run on this Mac. Removing a quarter of the calls saved only about 34 ms overall. A call count is a poor speed prediction.

The experiment still wrote every result. For ordinary multi-photo saves it deferred the result sync until the next intent or the durable final receipt. It retained the sync before returning intermediate Batch Template progress. Both Undo steps restored the preceding sidecars and original JPEGs byte for byte. The [process checks](../tools/qualification/slug-wire-smoke.py) also passed, including a lost template reply and interruption between a sidecar and a RAW write.

**The recovery tradeoff matters.** A forced exit after two publications left two confirmed photos when both records survived. Truncating or dropping the last unsynced result in the test left the first confirmed, the second unconfirmed and the remaining three unattempted. Exiting after the third intent left two confirmed and the third unconfirmed. Repeating the job ID never repeated the edit. The current [history rule](../Sources/FrameReviewApp/Server/ServerReviewHistory.swift) withheld Undo whenever a file was unconfirmed. A process exit and a simulated torn record do not establish power-loss behavior.

### Earlier recommendation

Follow [Protect the photographs, account for every edit and protect the next keystroke](design-philosophy.md#slug-server). A photographer applying a caption to a selection should get one ordered command, accurate progress, a clear account of any interruption and one Undo when the changes are safe to reverse.

1. **Measure the actual wait first.** Run the same generated workload on the private Archive-1 test volume. Time intent, staging, directory sync, result sync, rendering, readback and final receipt separately. Track disk load and alternate current and candidate workers. Include a single save, 50, 100, 200, 500 and 2,000 photos, with new, unchanged and replaced sidecars. Time Undo separately. Start with small samples to find the dominant cost.
2. **Remove redundant waits in the worker.** Keep one publication path for Save, reviewed metadata, templates and Undo. Preserve each command's preflight and stopping rules. Include unchanged results in the next durable record. Combine a verified result and the next intent when both are ready. Flush at the end, before acknowledging progress or Stop, before a long intervening operation and on failure. Never publish the next file before its intent is durable. Keep single-photo saves immediate. Test loss of the combined record before accepting this change.
3. **Choose the next change from the timings.** If staging dominates, first test overlapping the private file sync and the intent sync. Both must succeed before the rename. This preserves the limit of one pending change. If journal and directory syncs dominate, test small groups of new sidecars in one directory after addressing recovery below. Keep embedded images and multi-file photos on the existing path.
4. **Make recovery a prerequisite for grouping.** Today's receipt has one pending change and [the reply](../Sources/SlugWire/SlugWire.swift) has one unconfirmed path. For each member record its owner, prior revision or absence, private staging name and identity, intended destination, digest and inverse. On restart compare unresolved entries with the actual files. Matching bytes alone cannot establish ownership. Keep partial changes distinct from complete, failed, uncertain, unchanged and untouched work. Never replay an edit. Update the [Mac's reporting](../Sources/FrameReviewApp/Server/ServerReview.swift), history and worker together. Withhold Undo when safe reversal cannot be proved.

   For a group, stage and sync each file, record the intents durably, publish in accepted order, sync the directory once, verify each file and persist the results before reporting progress. Stop starting work at the first failure. Settle what already started. Bound groups by bytes, count and time. With eight new sidecars per group, 2,000 file syncs, 250 each for intents, directories and results, plus four for the job would give **2,754 calls**. This is a design estimate. Extending it to replacements would also require keeping displaced originals until safe cleanup.

5. **Measure when the photographer can work again.** An ordinary Save holds the [exclusive channel](../Sources/FrameReviewCore/SlugClient.swift) until the result arrives. Reuse the existing [progress and Stop pattern](../Sources/FrameReviewApp/Server/ServerBatchTemplate.swift) at settled boundaries so preview and field reads can run between them. Keep one job ID, the accepted order, selection, focus and newer edits. Measure next-preview latency and Stop latency separately from completion, including over SSH.

Before release on both hosts, extend the [recovery tests](../Tests/SlugWorkerTests/HistoryParityTests.swift) to interrupt before and after every publication boundary, lose replies, exhaust space and stop midway. Check a replacement with identical bytes, a later conflict during Undo, paired files, subfolder ownership, permissions, exact Undo and Redo, and a relaunch without replay. Leave the shared photo rules and the local Mac writer unchanged.
