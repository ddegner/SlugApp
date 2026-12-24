# Slug: Codebase Recon Report

**Historical report.** The rankings and recommendations reflect revision `5296803`. See the [design reference](design-reference.md#code) for current code responsibilities.

## Repo vitals

| First commit | Latest commit | Commits | Branch references | Analysis window | Revision |
| --- | --- | ---: | ---: | --- | --- |
| 2026-11-25 | 2026-12-18 | 350 | 74 | All time | `5296803` |

## 1. Code hotspots

| Rank | Count | Path |
| ---: | ---: | --- |
| 1 | 76 | `docs/verification.md` |
| 2 | 72 | `README.md` |
| 3 | 70 | `docs/implementation-plan.md` |
| 4 | 63 | `Sources/FrameReviewApp/Workspace.swift` |
| 5 | 54 | `Tests/FrameReviewAppTests/ReviewWindowTests.swift` |
| 6 | 53 | `Sources/FrameReviewCore/XMPStore.swift` |
| 7 | 51 | `docs/antigravity-review.md` |
| 8 | 48 | `Sources/FrameReviewApp/WorkspaceView.swift` |
| 9 | 46 | `Sources/FrameReviewApp/ReviewState.swift` |
| 10 | 40 | `Sources/FrameReviewApp/FrameReviewApp.swift` |

## 2. Bug magnets

These counts reflect commit messages matching `fix`, `bug` or `broken`. Just 12 non-merge commit messages matched. The counts are a guide to where to look. A test file can rank highly because it records fixes made elsewhere.

| Rank | Count | Path |
| ---: | ---: | --- |
| 1 | 5 | `Sources/FrameReviewApp/Preview/PreviewView.swift` |
| 2 | 4 | `Tests/FrameReviewAppTests/ReviewWindowTests.swift` |
| 3 | 4 | `Sources/FrameReviewApp/Metadata/MetadataInspector.swift` |
| 4 | 4 | `Sources/FrameReviewApp/AppShell/ReviewCommands.swift` |
| 5 | 4 | `README.md` |
| 6 | 3 | `Tests/FrameReviewUITests/ReviewInteractionUITests.swift` |
| 7 | 3 | `Tests/FrameReviewAppTests/RenameWorkflowTests.swift` |
| 8 | 3 | `Tests/FrameReviewAppTests/MetadataTabNavigationTests.swift` |
| 9 | 3 | `Sources/FrameReviewApp/PreviewView.swift` |
| 10 | 3 | `Sources/FrameReviewApp/Preview/PreviewPaneLayout.swift` |

## 3. High-risk files

| Path in both top tens | Hotspot rank | Fix rank | Primary author |
| --- | ---: | ---: | --- |
| `README.md` | 2 | 5 | David Degner |
| `Tests/FrameReviewAppTests/ReviewWindowTests.swift` | 5 | 2 | David Degner |

No production path appears in both lists. The analysis counts historical paths separately, including files that moved. For example, PreviewView appears under two names.

## 4. Bus factor

David Degner authored all 310 non-merge commits. One of one contributors was active in the last three months. The code depends on one recorded author.

## 5. Team momentum

| Month | Commits |
| --- | ---: |
| November 2026 | 221 |
| December 2026 | 129 |

Both months are partial. The history is too short to compare consecutive three-month periods.

## 6. Firefighting frequency

No commit title matched `revert`, `hotfix`, `emergency` or `rollback` (0 of 350, 0%).

## 7. Recently added files

The ranking counts additions over the analysis window, including re-additions.

| Rank | Count | Path |
| ---: | ---: | --- |
| 1 | 2 | `Tests/FrameReviewCoreTests/PanasonicRW2MetadataTests.swift` |
| 2 | 2 | `Tests/FrameReviewAppTests/ReviewMarkPublicationTests.swift` |
| 3 | 2 | `Tests/FrameReviewAppTests/PreviewNeighborReplayTests.swift` |
| 4 | 2 | `Tests/FrameReviewAppTests/PhotoTrashSerializationTests.swift` |
| 5 | 2 | `Tests/FrameReviewAppTests/InlineNameEditorTests.swift` |
| 6 | 2 | `Tests/FrameReviewAppTests/FolderUndoAndRelocationTests.swift` |
| 7 | 2 | `Sources/FrameReviewApp/Review/InlineNameEditor.swift` |
| 8 | 2 | `Sources/FrameReviewApp/ContactSheetInspectorPresentation.swift` |
| 9 | 1 | `tools/qualification/test-application-export.sh` |
| 10 | 1 | `tools/qualification/summarize-presentation.py` |

The latest additions include `WorkspaceStartup.swift`, `ExportDestinationIcon.swift`, `FileLocationReceipt.swift` and `JobCoordinator.swift`.

## 8. Recommendations

- Start with [ReviewWindowTests](../Tests/FrameReviewAppTests/ReviewWindowTests.swift), the [README](../README.md) and the current [Workspace](../Sources/FrameReviewApp/AppShell/Workspace.swift). Trace PreviewView and MetadataInspector from there.
- David Degner is the primary author for both paths in the overlap.
- Check the newest job and file handling paths directly. The short history and path changes limit what the rankings can tell us about them.
