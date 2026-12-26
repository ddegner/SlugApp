# Slug decision owners and direct callers

This appendix accompanies the [command and state matrices](architecture-review.md). It records production references to the shared decisions, including calls inside closures. Look up a Swift file by its stem. The name after the dot is the enclosing declaration, with overloads and repeated references in the same declaration grouped. A line number marks an unscoped reference. Properties include reads by views. File-local helpers appear alongside cross-file uses. The same name in a different type does not count as a reference.

The Swift compiler index supplies declaration identities and references from the development build. The matrices supply the event, delegate, task, cancellation and result edges that a static reference cannot prove. Tests, inactive compilation branches, platform internals, generated accessors as separate calls and third-party codecs are outside this index. Only tests directly call currentCapture(containing:), applyCaptureProjection, pasteEditorialMetadata, isManualIngest and verifiedIngestOutputs in this build. Their shared production rules appear below. A surface can use a family of commands without naming each case. See the final table for explicit case references.

## Identity, scope and ownership · F1–F13, B5

| Source of decision | Direct consumers |
|---|---|
| `CaptureGroup.from` | `CaptureGroup` · isDevelopedImageSidecar <br> `FileLocationReceipt` · removedPhotoFile, restorations <br> `FileOperationHistory` · fileHistoryReceipt, fileHistorySources <br> `FileOperationPlanning` · conflict, finderCopyNames, init, inspectIngestDestinations, planCopyImageMetadata, prepareCopyCapture, previewIngestSample, previewPhotoTransfer, refreshSidecars <br> `FileOperationStorage` · captureStem <br> `FilenameFindQuery` · hasImageExtension <br> `FinderDocuments` · init <br> `FolderEvents` · classify <br> `IngestGridPlan` · init <br> `MetadataRenderer` · accepts <br> `PhotoLibrary` · publishFlatScan, readCaptureMembers, refresh, scanRecursively <br> `ReviewMarksStore` · recordWrite <br> `ReviewPhotoDrag` · checkPromisedFile, supportsImageType, transferDroppedPhotos <br> `TIFFCaptureMetadata` · mayContainClassicTIFF <br> `XMPStore` · init, renderMetadataProjection, requireReadableImage |
| `CaptureGroup.role` | `CaptureGroup` · forEachCompanion, isDevelopedImageSidecar, isImage, photos, sidecarKinds <br> `MetadataRenderer` · writesRAWPacket <br> `MetadataWritePolicy` · requestsProjection <br> `PhotoLibrary` · currentCompanions, role <br> `TIFFCaptureMetadata` · mayContainClassicTIFF <br> `XMPStore` · init |
| `CaptureGroup.isImage` | `CaptureGroup` · photos <br> `CaptureMetadataWriter` · commit, embed, followRegroupedPhoto <br> `CopyPhotoOptions` · includes <br> `ExportJobStaging` · validateSources <br> `ExportMetadata` · exportContext <br> `ExportProtocol` · imageKinds <br> `ExternalEditorPreferences` · files <br> `FileJob` · relocatedCaptureGroups <br> `FileOperationPlanning` · conflict, finderCopyNames, init, inspectIngestDestinations, keepsSeparate, prepareCopyCapture, previewIngestSample, previewPhotoTransfer <br> `FilenameFindQuery` · hasImageExtension <br> `FinderDocuments` · finishFinderSelection, init <br> `Ingest` · makeIngestGroups <br> `IngestGridPlan` · init <br> `IngestNamingSection` · example <br> `MetadataHistoryReplay` · replayHistory <br> `PhotoLibrary` · matchReviewPhotos, publishFlatScan, publishingSidecar, relocatedPhotos, scanRecursively <br> `PhotoToolTip` · init <br> `PreviewRequestPlan` · belongs <br> `ReviewPhotoDrag` · checkPromisedFile, supportsImageType, transferDroppedPhotos <br> `ReviewTab` · setIngestGridSlots <br> `SavedMetadataEmbedding` · retry <br> `Transfers` · reviewableIngestCaptures <br> `WorkspaceArrangement` · arrangementCaptures, retainArrangementAfterEmbedding <br> `WorkspaceEmbeddedMetadata` · retryableInspectorWrite <br> `WorkspaceMetadata` · recheckMetadataVersion, requireMetadataDestinations <br> `WorkspaceUndo` · publishUndoMetadata <br> `XMPStore` · embedSavedMetadata, planCaptureWrite, planEditorialMetadataPaste, requireReadableImage, writeProjection |
| `CaptureGroup.isJPEGExtension` | `CaptureGroup` · photos <br> `ExportProtocol` · init <br> `MetadataWritePolicy` · init <br> `ReviewCustomSort` · stockJPEG <br> `ReviewPhotoDrag` · previewLabels |
| `CaptureGroup.isTIFFExtension` | `MetadataWritePolicy` · init <br> `TIFFCaptureMetadata` · mayContainClassicTIFF <br> `XMPStore` · usesStoredTIFFReviewLabels |
| `CaptureGroup.captureStem` | `FileOperationPlanning` · finderCopyNames, previewPhotoTransfer, stem <br> `FileOperationStorage` · captureStem, conflictingCompanion <br> `PhotoLibrary` · captureID, currentCapture, publishFlatScan, readCaptureMembers, refresh, relocatedPhotos <br> `PhotoToolTip` · filename |
| `CaptureGroup.isDevelopedImageSidecar` | `CaptureGroup` · captureStem, companionExtension, forEachCompanion, photos <br> `PhotoLibrary` · fileID, makeCapture, reviewSidecar <br> `XMPStore` · inheritedJPEGCreators |
| `CaptureGroup.forEachCompanion` | `FileOperationStorage` · conflictingCompanion <br> `PhotoLibrary` · nearbyCaptureFiles |
| `CaptureGroup.photos` | `FileOperationPlanning` · keepsSeparate <br> `PhotoDropPlan` · fileGroups <br> `PhotoLibrary` · identifiedGroups |
| `PhotoLibrary.resolvedMemberURL` | `FileOperationPlanning` · confirmPhotoTransfer, prepareCopyCapture, previewPhotoMove, readPlannedSource <br> `FileOperations` · captureOnePaths <br> `FolderAccess` · originalBookmarkMatches <br> `Transfers` · transferBlock <br> `WorkspaceHandoff` · matchingMembers |
| `PhotoLibrary.reviewDirectory` | `FileOperationHistory` · fileHistoryReceipt <br> `FolderAccess` · init <br> `PhotoLibrary` · relocatedPhotos <br> `Transfers` · reviewDirectory |
| `PhotoLibrary.canonicalPath` | `ApplicationExportMove` · moveForApplication <br> `FileOperationPlanning` · previewPhotoMove <br> `PhotoLibrary` · path |
| `PhotoLibrary.groupFiles` | `PhotoLibrary` · currentCapture, matchingCapture, publishFlatScan, refresh, relocatedPhotos, scanRecursively |
| `PhotoLibrary.scan` | `Ingest` · scanIngestSource <br> `Workspace` · init, startFolderRefresh <br> `WorkspaceFolderBrowser` · prepareBrowserFolderMove <br> `main` · runTrial |
| `PhotoLibrary.refresh` | `PhotoLibrary` · scan |
| `PhotoLibrary.captureID` | `FileJob` · captureID <br> `FileOperationExecution` · runRenames <br> `IngestGridPlan` · init <br> `MetadataSaveCoordinator` · includes <br> `PhotoDropPlan` · fileGroups <br> `PhotoLibrary` · currentCapture, relocatedPhotos, scanRecursively <br> `ReviewFolderDrop` · folderMetadataBlock, folderMutationBlock <br> `ReviewGrid` · gridItemIDs <br> `ReviewUndoHistory` · invalidate, rebindCaptureFiles <br> `WorkspaceFolderActions` · authorizeFolderMutation <br> `WorkspaceFolderBrowser` · canApplyBrowserFolderMove <br> `WorkspaceHandoff` · acceptFileCommand <br> `WorkspaceUndo` · reviewHistoryBlocksWrites |
| `PhotoLibrary.fileID` | `PhotoLibrary` · identifiedGroups <br> `ReviewUndoHistory` · rebindCaptureFiles <br> `Workspace` · relocateReviewFolder |
| `PhotoLibrary.reviewSidecar` | `CaptureProjectionTargets` · writesSidecar <br> `ExportJobStaging` · sidecarToEmbed <br> `FileOperationPlanning` · prepareCopyCapture <br> `MetadataHistoryReplay` · replayHistory <br> `PhotoCopyMetadata` · init <br> `PhotoLibrary` · followingGrouping, publishingSidecar, requireReviewSidecar, sidecarIsCurrent <br> `PhotoToolTip` · init <br> `Workspace` · followRegroupedPhotos <br> `WorkspaceEmbeddedMetadata` · canEmbedMetadata, retryableInspectorWrite <br> `WorkspaceHandoff` · executionHandoffBlock <br> `WorkspaceMetadata` · sidecarWriteProblem <br> `WorkspaceUndo` · finishMetadataReviewAction, publishUndoMetadata, runReviewHistory <br> `XMPStore` · captureWritePlan, checkSavedEmbedding, embedSavedMetadata, init, planPairedJPEGMetadataImport, writeProjection |
| `PhotoLibrary.identifierComponent` | `FileOperationHistory` · checkCaptureOneReferences <br> `FileOperationPlanning` · checkIngestSourceOverlap, conflict, existingSuffixNumbers, folded, ingestSourceRoots, makePlan, reservedIngestFolders, resolve <br> `FileOperationStorage` · captureStem, normalizedName <br> `FileOperations` · captureOnePaths, checkCaptureOneSource <br> `PhotoLibrary` · captureID, firstCaptureIndex, flatCapturePrefix, forEachMatchingCapture, path, publishFlatScan, readCaptureMembers, refresh, relocatedPhotos <br> `ReviewFolderDrop` · previewFolderDrop <br> `Transfers` · metadataTransferReservations <br> `Workspace` · relocateReviewFolder <br> `WorkspaceHandoff` · matchingMembers |
| `PhotoLibrary.isLocalAPFS` | `ReviewTab` · init, relocateLease |
| `PhotoLibrary.matchesMembers` | `PhotoLibrary` · matchesEditTarget, matchingCapture |
| `PhotoLibrary.matchesEditTarget` | `BatchMetadataEdit` · plan <br> `MetadataDraft` · matches <br> `MetadataInspector` · keywordBinding <br> `WorkspaceBatchTemplate` · batchScopeIssue <br> `WorkspaceFolderBrowser` · matches <br> `WorkspaceMetadata` · checkInterruptedSidecar, recheckMetadataVersion <br> `WorkspaceMetadataAutosave` · editableInspectorCapture, matches <br> `WorkspaceSelectionMetadata` · followRegroupedPhotos |
| `PhotoLibrary.matchingCapture` | `PhotoLibrary` · captureGroupHasChanged, forEachMatchingCapture |
| `PhotoLibrary.followingGrouping` | `MetadataDraftStore` · followPhoto <br> `ReviewUndoHistory` · followRegroupedPhotos <br> `Workspace` · followRegroupedPhotos <br> `WorkspaceFolderBrowser` · matches <br> `WorkspaceSelectionMetadata` · followRegroupedPhotos |
| `PhotoLibrary.captureGroupHasChanged` | `PhotoLibrary` · captureGroupHasChanged <br> `XMPStore` · checkSavedEmbedding, checkSidecarSources, embedImageXMP, readEditorialMetadataSnapshot, restoreHistoryChange, verifyInterruptedSidecar |
| `PhotoLibrary.changedCaptureGroups` | `CaptureOneSelectionValidation` · changedCapture |
| `PhotoLibrary.currentCompanions` | `ExportNaming` · groups <br> `FileOperationHistory` · movePhotosToTrash <br> `FileOperationPlanning` · previewPhotoTransfer, previewRename, refreshSidecars, resolvePhotoCopyInputs <br> `PhotoClipboard` · currentPhotosForPasteboard |
| `PhotoLibrary.firstChangedReviewedCapture` | `CaptureOneSelectionValidation` · changedCapture <br> `ExportJobStaging` · validateSources <br> `FileOperationPlanning` · materializePhotoCopy, previewPhotoMove, resolvePhotoCopyInputs <br> `Ingest` · checkIngestSources |
| `PhotoLibrary.firstChangedHistoryCapture` | `MetadataHistoryReplay` · replayHistory |
| `PhotoLibrary.relocatedPhotos` | `ReviewUndoHistory` · resolveFileTargets |
| `PhotoLibrary.matchReviewPhotos` | `ReviewTab` · reviewMatches <br> `WorkspaceSelectionMetadata` · loadSelectionMetadata |
| `FileOperationPlanning.keepsSeparate` | `ExportSubfolder` · checkPhotoNames <br> `FileOperationPlanning` · checkGroup, conflict, keepsSeparate |
| `FileOperationPlanning.checkGroup` | `FileOperationPlanning` · check, checkPlan |
| `FileOperationPlanning.checkPlan` | `FileOperationHistory` · planFileHistoryReplay <br> `FileOperationPlanning` · checkPhotoCopyTargets, confirmRename, makePlan |
| `FileOperationPlanning.checkReviewedSourceVersions` | `FileOperationPlanning` · confirmIngest, materializePhotoCopy |
| `FileOperationStorage.conflictingCompanion` | `FileOperationExecution` · checkPhotoSource <br> `FileOperationPlanning` · check |
| `FileOperationStorage.checkPathIdentity` | `FileJob` · completedCopyProof <br> `FileLocationReceipt` · moveToTrash <br> `FileOperationExecution` · validatedCopyDirectory <br> `FileOperationHistory` · checkTrashSource, planFileHistoryReplay, trashFolder <br> `FileOperationPlanning` · checkPhotoCopyTargets, confirmRename, previewPhotoMove <br> `FileOperationRecovery` · sealInterruptedBatch <br> `FileOperationStorage` · createSubfolder, exchange, move, openSubfolderIfPresent, removePrivateFile, restore <br> `FileOperationVerification` · verifyReviewedCopy <br> `FolderSnapshot` · copyMembers, enumerate |
| `FileOperationStorage.checkWritableMount` | `FileOperationExecution` · validatedCopyDirectory <br> `FileOperationHistory` · trashFolder |
| `FileOperations.captureOnePaths` | `FileOperations` · init, setCaptureOneProtectedSources |
| `FileOperations.checkCaptureOneSource` | `FileLocationReceipt` · reverseLocations <br> `FileOperationExecution` · publishCopy, runRenames <br> `FileOperationHistory` · movePhotosToTrash, planFileHistoryReplay, trashVerifiedCopySources <br> `FileOperationPlanning` · confirmRename, makePlan, materializePhotoTransfer, previewPhotoMove |
| `FileOperations.ingestSourceHistory` | `Ingest` · checkIngestHistory, planIngest, planIngestWithLocations |
| `PhotoDropPlan.prepare` | `ReviewPhotoDrag` · transferDroppedPhotos |
| `PhotoDropPlan.filesToRemove` | `ReviewPhotoDrag` · reserveDrop |
| `PhotoClipboard.currentPhotosForPasteboard` | `PhotoClipboard` · copyToClipboard <br> `ReviewPhotoDrag` · begin |
| `PhotoClipboard.copyToClipboard` | `ReviewCommandActions` · resolveReviewCommand |
| `FolderAccess.standardized` | `FolderBrowserState` · init <br> `SidebarRootStore` · add, init, replaceReference |
| `FolderAccess.folderPath` | `FolderAccess` · relocateReferences <br> `FolderBrowserState` · relocate, relocated, remapReviews <br> `ReviewSessionStore` · relocate <br> `SidebarRootStore` · relocate, relocateDisclosure <br> `Workspace` · relocateReviewFolder <br> `WorkspaceFolderBrowser` · contains, relocatedURL |
| `FolderAccess.imagePath` | `FolderBrowserState` · relocated <br> `Workspace` · relocateReviewFolder |
| `FolderAccess.relocateReferences` | `Workspace` · relocateReviewFolder |
| `FolderAccess.remember` | `CopyPhotos` · finishCopyPhotos <br> `FolderAccess` · authorize <br> `Ingest` · openIngestFolder <br> `IngestDestinations` · rememberIngestDestination <br> `IngestGridTransfer` · registerVerifiedIngestGridTab <br> `ReviewFolderNavigation` · chooseSidebarFavorite, completeSidebarFolderReconnect <br> `TransferRecovery` · reconnectTransferGrant <br> `Workspace` · openReviewFolders, relocateReviewFolder <br> `WorkspaceFolderBrowser` · commitFolderNavigation, navigateFolderAncestor, reconnectCurrentBrowserFolder, reconnectSidebarRoot, requestSidebarFavoriteAccess |
| `FolderAccess.authorization` | `FolderAccess` · open, restoredDestination <br> `Ingest` · authorizedIngestVolume, openIngestFolder <br> `ReviewFolderDrop` · previewFolderDrop <br> `ReviewPhotoDrag` · init <br> `WorkspaceFolderActions` · authorizeFolderMutation <br> `WorkspaceFolderJobs` · updateFolderViews |
| `FolderAccess.authorizations` | `FolderAccess` · authorization <br> `ReviewPhotoDrag` · transferDroppedPhotos <br> `Transfers` · continueIngest <br> `WorkspaceFolderJobs` · recoverFolderJobs |
| `FolderAccess.reconnectSelection` | `WorkspaceFolderBrowser` · reconnectCurrentBrowserFolder, reconnectSidebarRoot, requestSidebarFavoriteAccess |
| `FolderAccess.originalBookmarkMatches` | `FolderAccess` · openBrowserFolder, reconnectSelection |
| `SidebarRootStore.relocate` | `Workspace` · relocateReviewFolder |
| `FolderBrowserState.snapshot` | `Workspace` · addTab |
| `FolderBrowserState.remapReviews` | `FolderBrowserState` · relocate <br> `Workspace` · followRegroupedPhotos |
| `FolderBrowserState.trimSnapshots` | `WorkspaceFolderBrowser` · trimFolderBrowserContexts |
| `FolderBrowserState.relocate` | `Workspace` · relocateReviewFolder |
| `WorkspaceFolderBrowser.requestFolderNavigation` | `ReviewFolderNavigation` · openContactSheetShelfFolder, openRecentFolder <br> `WorkspaceFolderBrowser` · navigateFolderAncestor, navigateFolderBack, navigateFolderForward, openSidebarFavorite, openSidebarRoot, reconnectCurrentBrowserFolder, reconnectMovedBrowserFolder, reconnectSidebarRoot, requestFolderNavigation, requestSidebarFavoriteAccess, restoreFolderBrowserIfNeeded |
| `WorkspaceFolderBrowser.commitFolderNavigation` | `WorkspaceFolderBrowser` · requestFolderNavigation |

## Intent, routing and attention · interaction, F4–F10

| Source of decision | Direct consumers |
|---|---|
| `ShortcutCatalog.matching` | `ReviewKeyRouter` · route |
| `ShortcutCatalog.shortcutScope` | `ReviewCommandActions` · shortcutHelp <br> `ShortcutCatalog` · matching <br> `ShortcutLibrary` · conflicts <br> `ShortcutSettingsView` · shortcutScopeTitle |
| `ReviewPreferences.canToggleDestination` | `WorkspaceView` · metadataSettings |
| `ReviewPreferences.setDestinations` | `ReviewPreferences` · embedInDevelopedImages, embedInRAWs, writeXMPSidecars |
| `ReviewFocusCoordinator.actualTarget` | `FrameReviewApp` · photoCopy <br> `PreviewCommands` · handle <br> `PreviewFocusScope` · body <br> `ReviewCommandActions` · routeMetadataTextShortcut <br> `ReviewFocusCoordinator` · advanceField, returnToPhoto <br> `ReviewKeyExecution` · prepareFocusForHiding <br> `Workspace` · handleReviewShortcut <br> `WorkspaceUndo` · metadataHistoryEditor |
| `ReviewFocusCoordinator.routeTab` | `IngestTabNavigation` · handleTab <br> `ReviewFocusCoordinator` · handleTab |
| `ReviewFocusCoordinator.returnToPhoto` | `ReviewFocusCoordinator` · handleMetadataEscape <br> `ReviewKeyExecution` · executeReviewKey <br> `WorkspaceEditorialClipboard` · stageEditorialPaste |
| `WorkspaceView.setContactSheetDetails` | `WorkspaceView` · resetLayout, showsContactSheetDetails |
| `Workspace.pendingTrashCaptureIDs` | `ReviewFolderDrop` · folderMutationBlock <br> `Workspace` · startFolderRefresh <br> `WorkspaceMetadata` · metadataWriteProblem <br> `WorkspaceUndo` · reviewHistoryAdmissionProblem, runReviewHistory |
| `Workspace.trashingPhotoIDs` | `Transfers` · transferBlock |
| `Workspace.relocateReviewFolder` | `WorkspaceFolderBrowser` · applyBrowserFolderMove <br> `WorkspaceFolderJobs` · updateFolderViews |
| `Workspace.showComparison` | `ReviewCommandActions` · comparisonAction <br> `Workspace` · showComparison |
| `Workspace.resetReviewFilters` | `FinderDocuments` · finishFinderSelection <br> `Workspace` · clearReviewFilters |
| `Workspace.followRegroupedPhotos` | `Transfers` · followFileHistory <br> `Workspace` · startFolderRefresh |
| `Workspace.selectAll` | `ReviewCommandActions` · resolveReviewCommand <br> `Workspace` · selectAll |
| `Workspace.clearSelection` | `ReviewCommandActions` · resolveReviewCommand <br> `ReviewGridSurface` · mouseDown <br> `Workspace` · applySheetSelection, clearSelection |
| `MediaPipeline.handleMemoryPressure` | `ReviewMemoryPressureObserver` · init |
| `MediaPipeline.image` | `EyeFocusPreparation` · init, locate <br> `InspectorHistogram` · compute, load <br> `MediaPipeline` · cost, decode, finish, gridThumbnail, init, peekCachedImage, persist, pixelHeight, pixelWidth, thumbnail, writeImpl <br> `PreviewFilmstrip` · body <br> `PreviewLoader` · load, loadFallback <br> `PreviewLookahead` · drain <br> `PreviewPresentation` · showCachedFit <br> `PreviewView` · prefetch <br> `PreviewViewport` · image <br> `PrintLayoutPreview` · body <br> `PrintPhotoPDF` · inspect, render <br> `ReviewGrid` · prefetchThumbnails <br> `ReviewPhotoTile` · display, show <br> `SurveyCanvas` · body, thumbnail <br> `main` · decodeViewport, stepThrough |
| `MediaPipeline.inspectionRequest` | `PreviewView` · viewport |
| `CameraPreview.decode` | `CameraPreview` · image |
| `ReviewArrangementStore.save` | `ReviewArrangementStore` · restore <br> `WorkspaceArrangement` · saveArrangement |
| `ReviewArrangementStore.restore` | `WorkspaceArrangement` · replayHistoryArrangement |
| `ReviewKeyRouter.route` | `ReviewFocusCoordinator` · handleMetadataEscape <br> `ReviewKeyExecution` · executeReviewKey |
| `ReviewKeyExecution.executeReviewKey` | `ReviewKeyExecution` · routeReviewKey |
| `ReviewCommandActions.markCommands` | `PhotoContextMenu` · entries <br> `ReviewCommandActions` · markButtonAction, markCommand |
| `ReviewCommandActions.permitsPreviewMark` | `ReviewCommandActions` · availableMark, markCommands <br> `ReviewPhotoDrag` · fileTargets |
| `ReviewCommandActions.reviewCommandAction` | `CommandOption` · optionAction <br> `CommandSuggestionContext` · commandSuggestions <br> `FrameReviewApp` · photoCopy <br> `PhotoContextMenu` · command <br> `PreviewView` · body <br> `ReviewCommandActions` · paletteAction <br> `ReviewCommandPalette` · currentMatches <br> `ReviewCommands` · commandAction <br> `ReviewGridSurface` · photoCopy, selectAll <br> `ReviewKeyExecution` · executeReviewKey <br> `ReviewToolbar` · body, isEnabled <br> `ReviewToolbarSortMenu` · sortChoice <br> `Workspace` · selectAll <br> `WorkspaceSurvey` · untagAll |
| `ReviewCommandActions.resolveReviewCommand` | `ReviewCommandActions` · reviewCommandAction |
| `ReviewCommandActions.paletteAction` | `ReviewCommandPalette` · invoke, row, search <br> `ReviewCommands` · body |
| `ReviewCommandActions.markButtonAction` | `InspectorSections` · markAction <br> `PreviewView` · markAction |
| `ReviewCommandActions.availableMark` | `ReviewCommandActions` · markCommands |
| `ReviewCommandActions.comparisonAction` | `ReviewCommandActions` · resolveReviewCommand <br> `ReviewToolbar` · choice <br> `Workspace` · setPreviewLayout |
| `ReviewTab.projectTrash` | `ReviewTab` · replaceCaptures <br> `WorkspacePhotoTrash` · updateTrashPresentation |
| `ReviewTab.markingTargets` | `ReviewCommandActions` · markButtonAction, resolveReviewCommand <br> `ReviewPhotoDrag` · fileTargets <br> `WorkspaceEditorialClipboard` · editorialPasteTargets |
| `ReviewTab.selectedCaptures` | `ReviewCommandActions` · init, matches, resolveReviewCommand <br> `ReviewPhotoDrag` · fileTargets <br> `ReviewTab` · markingTargets <br> `Workspace` · selection <br> `WorkspaceBatchTemplate` · init <br> `WorkspaceEditorialClipboard` · editorialPasteTargets <br> `WorkspaceEmbeddedMetadata` · embeddingRequest <br> `WorkspaceSelectionMetadata` · selectionMetadataWriteProblem |
| `ReviewTab.focused` | `CaptionNeighborReads` · prepareMetadataNeighbors <br> `CommandOption` · optionAction <br> `ContactSheetInspectorPresentation` · init <br> `MetadataInspector` · displayedCapture, metadataAdvanceAction, permitsEditing, permitsSectionMove, readyFocusRestoration <br> `MetadataSavePresentation` · focusedMetadataActivity <br> `PhotoContextMenu` · isStillFocused <br> `ReviewCommandActions` · init, matches, metadataSaveAction, resolveReviewCommand <br> `ReviewFolderMonitor` · check, visiblePreviewCaptures <br> `ReviewTab` · comparisonFrames, didSet:_focus, focused, markingTargets, previewFocused, selectionChoice, thumbnailFocus <br> `Workspace` · browsePhoto, finishPreviewClose, focusedCapture, revealRetainedFindSelection, setPreviewLayout, showOneUp <br> `WorkspaceEditorialClipboard` · awaitingPasteFocus, editorialPasteTargets, stageEditorialPaste <br> `WorkspaceMetadata` · saveMetadata <br> `WorkspaceMetadataAutosave` · editableInspectorCapture <br> `WorkspaceSelectionMetadata` · departureApplyAction, selectionMetadataScopeChanges |
| `ReviewTab.positions` | `PhotoContextMenu` · canSelect, init, targetsAreCurrent <br> `ReviewPhotoDrag` · fileTargets <br> `ReviewTab` · captionDestination, hasAnchor, hasCaptionShortlist, hasSelection, inspect, previewPosition, selectedCaptures, selectedIDs, selectionChoice <br> `Workspace` · selectAll |
| `ReviewTab.comparisonFrames` | `ReviewCommandActions` · comparisonAction |
| `ReviewTab.selectionChoice` | `ReviewTab` · applySelectionChoice, selectionAfterChoosing |
| `ReviewTab.navigationTarget` | `CaptionNeighborReads` · prepareMetadataNeighbors <br> `PreviewView` · fitPrefetch, neighborWork <br> `ReviewCommandActions` · resolveReviewCommand <br> `ReviewTab` · advance <br> `Workspace` · moveFocus, updateAfterMark <br> `WorkspaceMetadata` · registerReviewMark |
| `ReviewTab.updateVisible` | `ReviewTab` · replaceCaptures <br> `Workspace` · activeFolderDidChange, changeFilters, clearSelection, loadCaptureDates, select, setFilenameQuery, startFolderRefresh, toggleFocusedSelection, updateAfterMark <br> `WorkspaceArrangement` · installArrangement, replayHistoryArrangement <br> `WorkspaceCustomSort` · synchronizeCustomSort <br> `WorkspaceMetadata` · displayInspectorWrite, finishBatchTemplateMetadata, loadAllReviewMarks, publishReviewMarks <br> `WorkspacePhotoTrash` · updateTrashPresentation <br> `WorkspaceUndo` · refreshReviewHistoryViews |
| `ReviewTab.reviewMatches` | `Workspace` · startFolderRefresh |
| `ReviewTab.replaceCaptures` | `Workspace` · startFolderRefresh |
| `ReviewPhotoDrag.startPhotoDrop` | `ReviewPhotoDrag` · receivePhotoDrop |
| `ReviewPhotoDrag.transferDroppedPhotos` | `ReviewPhotoDrag` · startPhotoDrop |
| `ReviewPhotoDrag.reserveDrop` | `ReviewPhotoDrag` · transferDroppedPhotos |
| `ReviewPhotoDrag.fileTargets` | `PhotoContextMenu` · init <br> `PrintLayoutModel` · printPhotosAction <br> `ReviewCommandActions` · resolveReviewCommand <br> `ReviewPhotoDrag` · capturesForDragging <br> `ReviewToolbar` · displayedCapture <br> `Transfers` · beginRename <br> `WorkspaceHandoff` · deliverySelection, renameSelectionProblem |
| `ReviewPhotoDrag.freezePhotoDrag` | `ReviewPhotoDrag` · begin |
| `ReviewPhotoDrag.capturesForDragging` | `PhotoContextMenu` · init <br> `PreviewFileDrag` · begin <br> `ReviewGridSurface` · beginPhotoDrag <br> `SurveyCanvas` · mouseDragged |
| `ReviewPhotoDrag.receivePhotoDrop` | `ReviewPhotoDrag` · duplicatePhotosAction, receiveNativePhotoDrop, receivePhotoDrop |
| `WorkspaceSelectionMetadata.deferPhotoCommand` | `PhotoContextMenu` · choosePreviewFrame, withEditorSelection <br> `ReviewCommandActions` · arrivalAction <br> `Workspace` · applySheetSelection, browsePhoto, clearSelection, presentOnePhoto, select, selectAll, showComparison, toggleFocusedSelection <br> `WorkspaceMetadata` · registerReviewMark <br> `WorkspacePhotoTrash` · requestPhotoTrash <br> `WorkspaceSurvey` · chooseSurvey, inspectSurvey |
| `WorkspaceSelectionMetadata.deferDeparture` | `WorkspaceSelectionMetadata` · deferPhotoCommand, deferSelectionMetadataDeparture |
| `WorkspaceSelectionMetadata.deferSelectionMetadataDeparture` | `BatchTemplateSession` · showBatchTemplate <br> `FrameReviewApp` · applicationShouldTerminate, windowShouldClose <br> `IngestGridTransfer` · activateFirstIngestGridTab <br> `PreviewView` · panelBinding, resetLayout, togglePanels <br> `ReviewFolderNavigation` · setFolderIncludesSubfolders <br> `ReviewKeyExecution` · focusCoordinator <br> `Workspace` · activate, addTab, applyReviewFilters, clearReviewFilters, close, closeFilenameFind, closePreview, findFilename, openFolder, openReviewFolders, reviewWindowDidBecomeKey, setFilenameQuery, setPreviewLayout, showGrid, showPreview <br> `WorkspaceFolderActions` · authorizeFolderMutation <br> `WorkspaceFolderBrowser` · commitFolderNavigation, requestFolderNavigation <br> `WorkspaceSelectionMetadata` · synchronizeSelectionMetadataScope <br> `WorkspaceSurvey` · restoreSurvey, showSurvey <br> `WorkspaceView` · setContactSheetDetails |
| `WorkspaceSelectionMetadata.resolveSelectionMetadataDeparture` | `FrameReviewApp` · unregisterScene <br> `MetadataDeparturePrompt` · finish |
| `WorkspaceHandoff.advanceHandoffPhoto` | `Workspace` · followRegroupedPhotos <br> `WorkspaceMetadata` · publishMetadataImageRevision |
| `WorkspaceHandoff.advanceHandoffMetadataCapture` | `WorkspaceEmbeddedMetadata` · receiveMetadataWrite <br> `WorkspaceHandoff` · advanceHandoffPhoto <br> `WorkspaceMetadata` · checkInterruptedSidecar |

## Metadata, field and file ownership · M01–M27, H5

| Source of decision | Direct consumers |
|---|---|
| `MetadataReadOrder.sources` | `CaptureGPSReport` · read <br> `FileOperationPlanning` · prepareCopyCapture <br> `MetadataReadOrder` · title <br> `WorkspaceMetadata` · saveMetadata <br> `XMPStore` · captureWritePlan, layers, needsOrderedRead, planCaptureWrite, readCrop, readEditorialMetadataSnapshot, readSelectionEditorialMetadata, validatePriority |
| `MetadataReadOrder.resolved` | `CaptureGPSReport` · read <br> `FileOperationPlanning` · prepareCopyCapture <br> `XMPStore` · planCaptureWrite, readCrop, readEditorialMetadataSnapshot, readReviewMarks, readReviewMetadata |
| `MetadataWritePolicy.requestsProjection` | `CaptureProjectionTargets` · requestsProjection <br> `FileOperationPlanning` · prepareCopyCapture |
| `MetadataWritePolicy.writesSidecar` | `CaptureProjectionTargets` · writesSidecar <br> `FileOperationPlanning` · prepareCopyCapture <br> `MetadataWritePolicy` · init, requestsProjection <br> `ReviewPreferences` · writeXMPSidecars <br> `XMPStore` · captureWritePlan, planCaptureWrite, planPairedJPEGMetadataImport |
| `MetadataWritePolicy.embedsDevelopedImage` | `CaptureProjectionTargets` · resolved <br> `CopyPhotos` · copyPhotoGroups <br> `ExportWindow` · addMenu <br> `ExportWorkflow` · beginExport <br> `MetadataWritePolicy` · init, requestsProjection <br> `ReviewPreferences` · embedInDevelopedImages |
| `MetadataWritePolicy.embedsRAW` | `MetadataWritePolicy` · init, requestsProjection <br> `ReviewPreferences` · embedInRAWs |
| `CaptureProjectionTargets.resolved` | `CaptureProjectionTargets` · writesSidecar <br> `FileOperationPlanning` · prepareCopyCapture <br> `XMPStore` · planCaptureWrite |
| `CaptureProjectionTargets.writesSidecar` | `CaptureProjectionTargets` · destinationURLs <br> `WorkspaceMetadata` · registerReviewMark, saveMetadata |
| `CaptureProjectionTargets.requestsProjection` | `CaptureProjectionTargets` · projectionTargets <br> `FileOperationPlanning` · prepareCopyCapture <br> `MetadataSaveCoordinator` · writes <br> `WorkspaceHandoff` · acceptFileCommand <br> `XMPStore` · captureWritePlan |
| `CaptureProjectionTargets.projectionTargets` | `CaptureProjectionTargets` · destinationURLs <br> `WorkspaceMetadata` · registerReviewMark <br> `XMPStore` · planCaptureWrite, planPairedJPEGMetadataImport |
| `CaptureProjectionTargets.destinationURLs` | `MetadataBatch` · rejected <br> `ReviewMarksStore` · recordRejectedEdit |
| `CaptureProjectionTargets.member` | `MetadataSaveCoordinator` · writes <br> `SavedMetadataEmbedding` · embedSavedMetadata <br> `WorkspaceEmbeddedMetadata` · embeddingRequest, metadataEmbeddingIssue |
| `CaptureMetadataWriter.commit` | `MetadataBatch` · run |
| `CaptureMetadataWriter.exchange` | `CaptureMetadataWriter` · embed <br> `SavedMetadataEmbedding` · embedSavedMetadata |
| `CaptureMetadataWriter.embed` | `CaptureMetadataWriter` · commit <br> `MetadataBatch` · run <br> `SavedMetadataEmbedding` · retry |
| `MetadataRules.captureClears` | `XMPStore` · planCaptureWrite, readEditorialMetadataSnapshot, renderCopyMetadata |
| `MetadataRules.ownsEditedFields` | `MetadataRules` · validateEmbeddedAuthority <br> `XMPStore` · validatePriority |
| `MetadataRules.matchesEditedFields` | `XMPStore` · planSidecarWrite |
| `MetadataRules.resolvedProjection` | `XMPStore` · prepareSidecarWrite, renderCopyMetadata |
| `MetadataRules.validateEmbeddedAuthority` | `XMPStore` · renderCopyMetadata, validatePriority |
| `MetadataRules.verifyEffectiveEmbedding` | `XMPStore` · embedImageXMP, renderMetadataProjection |
| `XMPStore.readOrderedValues` | `XMPStore` · readReviewMetadata, readSelectionEditorialMetadata, resolvingTemplateActions |
| `XMPStore.readReviewMarks` | `WorkspaceCustomSort` · resolveCustomSort <br> `WorkspaceMetadata` · readReviewMarkBatch <br> `XMPStore` · readRating, readReviewMarks |
| `XMPStore.readReviewMetadata` | `CaptionNeighborReads` · init <br> `ExportMetadata` · photoValues <br> `WorkspaceCustomSort` · resolveCustomSort <br> `WorkspaceMetadata` · loadFocusedMetadata, recheckMetadataVersion <br> `WorkspaceUndo` · reloadHistoryMetadata <br> `XMPStore` · readReviewMarks, readReviewMetadata, readSelectionEditorialMetadata, verifyInterruptedSidecar |
| `XMPStore.readEditorialMetadataSnapshot` | `WorkspaceEditorialClipboard` · copyEditorialMetadata |
| `XMPStore.readSelectionEditorialMetadata` | `WorkspaceSelectionMetadata` · read |
| `XMPStore.planCaptureWrite` | `BatchMetadataEdit` · plan <br> `MetadataBatch` · planEdits <br> `WorkspaceMetadata` · saveMetadata <br> `XMPStore` · planCaptureEditorialPaste, planCaptureWrite |
| `XMPStore.planCaptureEditorialPaste` | `BatchMetadataEdit` · plan <br> `WorkspaceMetadata` · saveMetadata |
| `XMPStore.planPairedJPEGMetadataImport` | `BatchMetadataEdit` · plan |
| `XMPStore.captureWritePlan` | `XMPStore` · planCaptureWrite, planPairedJPEGMetadataImport |
| `XMPStore.checkSidecarSources` | `XMPStore` · applySidecar, validate |
| `XMPStore.applyCaptureSidecar` | `CaptureMetadataWriter` · commit |
| `XMPStore.verifyInterruptedSidecar` | `WorkspaceMetadata` · checkInterruptedSidecar |
| `XMPStore.embedSavedMetadata` | `SavedMetadataEmbedding` · embedSavedMetadata <br> `XMPStore` · embedSavedMetadata |
| `XMPStore.restoreHistoryChange` | `MetadataHistoryReplay` · replayHistory |
| `WorkspaceMetadataAutosave.finishMetadataAutosave` | `MetadataInspector` · body, trackingFieldFocus <br> `WorkspaceHandoff` · acceptFileCommand <br> `WorkspaceMetadata` · registerReviewMark <br> `WorkspaceMetadataAutosave` · drainMetadataAutosaves, finishMetadataAutosaves, finishMetadataAutosavesLeavingFocus, scheduleMetadataAutosave <br> `WorkspaceUndo` · runReviewHistory |
| `WorkspaceMetadataAutosave.drainMetadataAutosaves` | `Workspace` · prepareToQuit |
| `WorkspaceMetadata.metadataWriteProblem` | `ContactSheetInspectorPresentation` · init <br> `ReviewCommandActions` · metadataSaveAction <br> `WorkspaceBatchTemplate` · batchScopeIssue <br> `WorkspaceEditorialClipboard` · pasteMetadataAction <br> `WorkspaceMetadata` · canWriteMetadata, markWriteProblem <br> `WorkspaceMetadataAutosave` · finishMetadataAutosave |
| `WorkspaceMetadata.registerReviewMark` | `ReviewCommandActions` · availableMark <br> `Workspace` · setPicked <br> `WorkspaceMetadata` · registerReviewMark |
| `WorkspaceMetadata.saveMetadata` | `MetadataInspector` · saveAndNext <br> `ReviewCommandActions` · metadataSaveAction <br> `WorkspaceMetadata` · saveMetadata <br> `WorkspaceMetadataAutosave` · finishMetadataAutosave |
| `WorkspaceMetadata.setMetadataReadOrder` | `WorkspaceView` · metadataSettings |
| `WorkspaceMetadata.publishMetadataImageRevision` | `WorkspaceEmbeddedMetadata` · receiveMetadataWrite <br> `WorkspaceUndo` · publishUndoMetadata |
| `BatchTemplateSession.applyAction` | `BatchTemplateSession` · apply <br> `TemplateEditor` · editor |
| `WorkspaceEmbeddedMetadata.receiveMetadataWrite` | `WorkspaceEmbeddedMetadata` · metadataWriter |
| `WorkspaceEmbeddedMetadata.retryInspectorWrite` | `WorkspaceMetadata` · saveMetadata |
| `WorkspaceEmbeddedMetadata.embedMetadata` | `ReviewCommandActions` · resolveReviewCommand |
| `WorkspaceBatchTemplate.batchScopeIssue` | `WorkspaceBatchTemplate` · applyBatchTemplate, prepareBatchMetadata, templateInput <br> `WorkspacePairedJPEGImport` · canBeginPairedJPEGMetadataImport <br> `WorkspaceSelectionMetadata` · performSelectionMetadataSave, selectionMetadataWriteProblem |
| `WorkspaceBatchTemplate.templateInput` | `WorkspaceBatchTemplate` · batchTemplateConflict, startBatchTemplate |
| `WorkspaceBatchTemplate.enqueueMetadataBatch` | `WorkspaceBatchTemplate` · applyBatchTemplate, startBatchTemplate <br> `WorkspaceSelectionMetadata` · performSelectionMetadataSave |
| `WorkspaceBatchTemplate.receiveMetadataFailure` | `WorkspaceBatchTemplate` · receiveBatchProgress <br> `WorkspaceMetadata` · receiveMarkProgress, saveMetadata |
| `WorkspaceEditorialClipboard.copyEditorialMetadata` | `ReviewCommandActions` · copyMetadataAction |
| `WorkspaceEditorialClipboard.stageEditorialPaste` | `WorkspaceEditorialClipboard` · pasteMetadataAction |
| `WorkspaceEditorialClipboard.pasteMetadataAction` | `PhotoContextMenu` · command, pasteMetadata <br> `ReviewCommandActions` · resolveReviewCommand <br> `WorkspaceEditorialClipboard` · canPasteEditorialMetadata, pasteEditorialMetadata |
| `WorkspaceSelectionMetadata.selectionMetadataWrites` | `WorkspaceHandoff` · acceptFileCommand |
| `WorkspaceSelectionMetadata.saveSelectionMetadata` | `ReviewCommandActions` · metadataSaveAction |
| `WorkspaceSelectionMetadata.pendingMetadataEdit` | `ReviewFolderDrop` · folderMetadataBlock <br> `Workspace` · prepareToQuit <br> `WorkspaceBatchTemplate` · batchScopeIssue <br> `WorkspaceFolderBrowser` · canApplyBrowserFolderMove, trimFolderBrowserContexts <br> `WorkspaceSelectionMetadata` · deferDeparture, hasUnfinishedMetadataEdit, pendingMetadataEdit <br> `WorkspaceUndo` · reviewHistoryAdmissionProblem |
| `WorkspaceSelectionMetadata.selectionMetadataScope` | `CommandOption` · optionAction <br> `MetadataInspector` · body, captionFocusReady, editorLocation, editorialInspector <br> `ReviewCommandActions` · metadataSaveAction <br> `ReviewCommandPalette` · body <br> `WorkspaceEditorialClipboard` · awaitingPasteFocus, dismissEmptyPastesLeavingFocus, pasteMetadataAction, stageEditorialPaste <br> `WorkspaceMetadata` · setMetadataReadOrder <br> `WorkspaceSelectionMetadata` · activeSelectionMetadataSession, departureApplyAction, isCurrentSelectionMetadataSession, loadSelectionMetadata, performSelectionMetadataSave, refreshSelectionMetadata, selectionMetadataScope, selectionMetadataSession, synchronizeSelectionMetadataScope <br> `WorkspaceUndo` · metadataHistoryEditor |
| `WorkspaceSelectionMetadata.hasUnfinishedMetadataEdit` | `ReviewPhotoDrag` · reserveDrop |
| `MetadataDraftStore.followRename` | `Workspace` · followRegroupedPhotos |
| `MetadataDraftStore.followPhoto` | `Workspace` · followRegroupedPhotos |
| `MetadataSaveCoordinator.fileCommands` | `MetadataSaveCoordinator` · L101, enqueue, fileCommands, followRename <br> `ReviewPhotoDrag` · startPhotoDrop <br> `Transfers` · commitRename, finishTransferInputs, followFileHistory, newTransferPlanBlock <br> `WorkspaceHandoff` · acceptFileCommand, advanceHandoffMetadataCapture, allowsExportAlongsideTransfer, awaitEarlierMetadata, finishFileCommand, orderedTransferIDs <br> `WorkspaceMetadata` · metadataWriteProblem <br> `WorkspaceUndo` · reviewHistoryAdmissionProblem |
| `MetadataSaveCoordinator.drainWrites` | `Workspace` · flushPendingSaves |
| `MetadataSaveCoordinator.overlaps` | `MetadataSaveCoordinator` · enqueue, init |
| `MetadataSaveCoordinator.includes` | `MetadataSaveCoordinator` · overlaps <br> `WorkspaceHandoff` · acceptFileCommand, awaitEarlierMetadata <br> `WorkspaceMetadata` · metadataWriteProblem <br> `WorkspaceUndo` · reviewHistoryAdmissionProblem |
| `MetadataSaveCoordinator.hasAdmission` | `WorkspaceHandoff` · hasUnorderedWrite <br> `WorkspaceMetadata` · saveMetadata |
| `MetadataSaveCoordinator.runNext` | `MetadataSaveCoordinator` · enqueue |
| `MetadataSaveCoordinator.followRename` | `MetadataSaveCoordinator` · followRename <br> `Workspace` · followRegroupedPhotos |
| `MetadataSaveCoordinator.enqueue` | `MetadataSaveCoordinator` · enqueueMetadata |
| `MetadataSaveCoordinator.enqueueMetadata` | `WorkspaceBatchTemplate` · enqueueMetadataBatch <br> `WorkspaceEmbeddedMetadata` · embedMetadata, retryInspectorWrite <br> `WorkspaceMetadata` · registerReviewMark, saveMetadata |
| `MetadataSaveCoordinator.drainAutosaves` | `WorkspaceMetadataAutosave` · drainMetadataAutosaves |
| `MetadataSaveCoordinator.reconcileRetries` | `MetadataSaveCoordinator` · settleWrites <br> `WorkspaceUndo` · receiveHistoryEvent |
| `ReviewMarksStore.followQueuedEdits` | `MetadataSaveCoordinator` · followRename |
| `ReviewMarksStore.removePortableMarks` | `Transfers` · takePortableMarks |
| `ReviewMarksStore.recordWrite` | `MetadataSaveCoordinator` · settleWrites <br> `ReviewMarksStore` · recordRejectedEdit, recordWrite <br> `WorkspaceMetadata` · checkInterruptedSidecar |
| `ReviewMarksStore.hasFailedWrite` | `MetadataSaveCoordinator` · settleWrites <br> `Transfers` · invalidateReviewRead <br> `Workspace` · followRegroupedPhotos <br> `WorkspaceHandoff` · executionHandoffBlock <br> `WorkspaceUndo` · recordMetadataIssueChanges |
| `MetadataBatch.planEdits` | `WorkspaceMetadata` · registerReviewMark |
| `MetadataBatch.run` | `WorkspaceBatchTemplate` · enqueueMetadataBatch <br> `WorkspaceMetadata` · registerReviewMark, saveMetadata |

## Admission, file delivery and receipts · F4–F13, B7–B9, I, C, E, P

| Source of decision | Direct consumers |
|---|---|
| `WorkspaceHandoff.matchingMembers` | `WorkspaceHandoff` · reviewedSources <br> `WorkspaceSelectionMetadata` · hasUnfinishedMetadataEdit |
| `WorkspaceHandoff.reviewedSources` | `ReviewPhotoDrag` · startPhotoDrop <br> `Transfers` · continueIngest |
| `WorkspaceHandoff.orderedTransferIDs` | `Transfers` · transferBlock <br> `WorkspaceHandoff` · renameProblem |
| `WorkspaceHandoff.canUseFileWorker` | `ReviewPhotoDrag` · canAcceptPhotoDrop, choosePhotoTransferConflicts <br> `Transfers` · canBeginIngest, commitTransfer <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspaceHandoff` · canOpenHandoff |
| `WorkspaceHandoff.allowsExportAlongsideTransfer` | `ExportWorkflow` · exportPrerequisitesMet <br> `WorkspaceHandoff` · canUseFileWorker |
| `WorkspaceHandoff.deliverySelection` | `CopyPhotos` · copyPhotosAction |
| `WorkspaceHandoff.hasUnsubmittedDraft` | `ReviewFolderDrop` · folderMetadataBlock <br> `WorkspaceHandoff` · unsubmittedProblem |
| `WorkspaceHandoff.unsubmittedProblem` | `WorkspaceHandoff` · acceptFileCommand, deliveryHandoffBlock |
| `WorkspaceHandoff.hasUnorderedWrite` | `WorkspaceBatchTemplate` · batchScopeIssue <br> `WorkspaceEditorialClipboard` · editorialCopyInput <br> `WorkspaceHandoff` · acceptFileCommand, executionHandoffBlock |
| `WorkspaceHandoff.acceptFileCommand` | `ExportWorkflow` · beginExportRead <br> `Ingest` · acceptIngestSources <br> `NativeExportPlugins` · sendToApplication <br> `PhotoClipboard` · copyToClipboard <br> `PreviewFileDrag` · openPhotosInPreview <br> `PrintLayoutModel` · withPrintSources <br> `ReviewPhotoDrag` · begin, startPhotoDrop <br> `Transfers` · acceptTransferInputs, continueIngest, preparePhotoPreview, renamePhotoInline <br> `WorkspaceEditorialClipboard` · copyEditorialMetadata <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `WorkspaceHandoff.awaitEarlierMetadata` | `CopyPhotos` · commitCopyPhotos <br> `ExportWorkflow` · startExport <br> `Ingest` · commitIngest, previewIngest <br> `NativeExportPlugins` · sendToApplication <br> `PhotoClipboard` · currentPhotosForPasteboard <br> `PreviewFileDrag` · openPhotosInPreview <br> `PrintLayoutModel` · withPrintSources <br> `ReviewPhotoDrag` · transferDroppedPhotos <br> `Transfers` · commitRename, continueIngest, preparePhotoPreview, renamePhotoInline <br> `WorkspaceEditorialClipboard` · copyEditorialMetadata <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `WorkspaceHandoff.finishFileCommand` | `ExportWorkflow` · beginExportRead <br> `Ingest` · previewIngest <br> `NativeExportPlugins` · sendToApplication <br> `PhotoClipboard` · copyToClipboard <br> `PreviewFileDrag` · openPhotosInPreview <br> `PrintLayoutModel` · withPrintSources <br> `ReviewPhotoDrag` · begin, startPhotoDrop <br> `Transfers` · continueIngest, finishTransferInputs, preparePhotoPreview <br> `WorkspaceEditorialClipboard` · copyEditorialMetadata <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `WorkspaceHandoff.executionHandoffBlock` | `CopyPhotos` · copyDeliveryBlock <br> `ExportWorkflow` · startExport <br> `PhotoClipboard` · currentPhotosForPasteboard <br> `ReviewPhotoDrag` · transferDroppedPhotos <br> `Transfers` · renamePhotoInline <br> `WorkspaceHandoff` · checkOriginalsHandoff, deliveryHandoffBlock, renameDraftBlock <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `WorkspaceHandoff.canOpenHandoff` | `WorkspaceHandoff` · deliverySelection, renameProblem |
| `WorkspaceHandoff.renameProblem` | `PreviewFilmstrip` · filename <br> `PreviewView` · body <br> `ReviewCommandActions` · renameAction <br> `ReviewGrid` · beginFilenameEditing <br> `Transfers` · beginRename, renamePhotoInline <br> `WorkspaceHandoff` · renameSelectionProblem |
| `WorkspaceHandoff.deliveryHandoffBlock` | `WorkspaceHandoff` · checkOriginalsHandoff, renameDraftBlock |
| `WorkspaceHandoff.checkOriginalsHandoff` | `NativeExportPlugins` · sendToApplication <br> `WorkspaceHandoff` · admitHandoff |
| `WorkspaceHandoff.admitHandoff` | `ApplicationExportMove` · moveForApplication <br> `WorkspaceCaptureOneCatalog` · runCaptureOneHandoff |
| `WorkspacePhotoTrash.canMovePhotosToTrash` | `ReviewCommandActions` · photoTrashAction <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `WorkspacePhotoTrash.requestPhotoTrash` | `ReviewCommandActions` · photoTrashAction <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `TransferCoordinator.fileJobs` | `JobStatus` · activeJobStatuses, stopJob <br> `ReviewPhotoDrag` · startPhotoDrop <br> `TransferCoordinator` · L89, enqueueFileJob, fileJobs, pendingTrash <br> `Workspace` · dropJobStatus, dropTransferTask, prepareToQuit, trashingPhotoIDs |
| `TransferCoordinator.inlinePreparations` | `JobStatus` · activeJobStatuses <br> `TransferCoordinator` · L89, inlinePreparations <br> `Transfers` · renamePhotoInline, stopTransfer <br> `Workspace` · prepareToQuit, transferCommitTask |
| `TransferCoordinator.pendingDrop` | `ReviewPhotoDrag` · freezePhotoDrag <br> `Workspace` · followRegroupedPhotos <br> `WorkspaceHandoff` · advanceHandoffPhoto |
| `TransferCoordinator.pendingClipboard` | `PhotoClipboard` · copyToClipboard |
| `TransferCoordinator.pendingTrash` | `Workspace` · pendingTrashCaptureIDs, startFolderRefresh |
| `TransferCoordinator.enqueueFileJob` | `ReviewPhotoDrag` · startPhotoDrop <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `TransferCoordinator.position` | `TransferCoordinator` · contains, filename |
| `TransferCoordinator.contains` | `TransferCoordinator` · followRename <br> `WorkspaceHandoff` · orderedTransferIDs |
| `TransferCoordinator.presentRename` | `Transfers` · acceptTransferInputs, renamePhotoInline |
| `TransferCoordinator.displayFilename` | `PhotoToolTip` · photoToolTip <br> `PreviewFilmstrip` · body, filename <br> `PreviewView` · body, viewerDescription <br> `ReviewGrid` · beginFilenameEditing <br> `ReviewPhotoTile` · show <br> `SurveyCanvas` · body <br> `TransferCoordinator` · displayStem <br> `Transfers` · renamePhotoInline |
| `TransferCoordinator.displayStem` | `PreviewView` · previewTitle <br> `Transfers` · renamePhotoInline |
| `TransferCoordinator.presentedRenameDraft` | `FrameReviewApp` · renameDraft <br> `Workspace` · followRegroupedPhotos, hasReviewModal <br> `WorkspaceHandoff` · advanceHandoffPhoto |
| `TransferCoordinator.confirmed` | `Transfers` · finishTransferInputs |
| `TransferCoordinator.followRename` | `ExportWorkflow` · followRename <br> `MetadataSaveCoordinator` · followRename <br> `Workspace` · followRegroupedPhotos |
| `TransferCoordinator.advance` | `ExportWorkflow` · advanceMetadataCapture <br> `WorkspaceHandoff` · advanceHandoffMetadataCapture, advanceHandoffPhoto |
| `TransferReview.blockingIssue` | `TransferReview` · canCommit <br> `Transfers` · submitPhotoTransfer |
| `TransferPresentation.cancelTransferDraft` | `FrameReviewApp` · body, renameDraft <br> `Ingest` · previewIngest <br> `TransferViews` · cancel <br> `Transfers` · submitPhotoTransfer <br> `Workspace` · prepareToQuit |
| `TransferPresentation.canEditTransferDraft` | `CaptionTemplatePreset` · apply <br> `CopyPhotos` · chooseCopyPhotoFolder, setCopyParent <br> `CreatorDefaultsSettings` · saveIngestCreatorDefaults <br> `Ingest` · allowAccessToAllCards, chooseIngestFolders, deleteIngestTemplate, finishIngestCardAccess, registerTemplateDeletion, rememberIngestSetting, removeIngestSource, saveIngestTemplate, selectIngestFolder, setCreatorDetails, setIngestTemplateState, startIngest, updateIngestCardAccess <br> `IngestDestinations` · addIngestDestination, moveIngestDestinations, reconnectIngestDestination, removeIngestDestination, toggleIngestDestination <br> `IngestLocation` · editIngestLocation, setIngestLocationOverrides <br> `TransferTemplates` · saveDestinationTemplate, saveRenameTemplate <br> `TransferViews` · ingestActions, submit <br> `Transfers` · submitPhotoTransfer <br> `WorkspaceFolderPicker` · finishFolderPicker, registerTransferPicker <br> `WorkspaceMetadata` · setMetadataReadOrder |
| `WorkspaceFolderPicker.finishFolderPicker` | `WorkspaceFolderPicker` · pickFolders |
| `WorkspaceFolderPicker.pickFolder` | `IngestDestinationSection` · chooseFolder |
| `WorkspaceFolderPicker.pickFolders` | `CopyPhotos` · chooseCopyPhotoFolder <br> `FinderDocuments` · requestEnclosingFolder <br> `Ingest` · allowAccessToAllCards, chooseIngestFolders <br> `IngestDestinations` · reconnectIngestDestination <br> `ReviewFolderNavigation` · chooseSidebarFavorite, reconnectSidebarFolder <br> `Workspace` · openFolder <br> `WorkspaceFolderActions` · authorizeFolderMutation <br> `WorkspaceFolderBrowser` · navigateFolderAncestor, reconnectCurrentBrowserFolder, reconnectSidebarRoot, requestSidebarFavoriteAccess <br> `WorkspaceFolderPicker` · pickFolder |
| `ReviewFolderDrop.folderMutationBlock` | `WorkspaceFolderJobs` · startFolderJob <br> `WorkspaceUndo` · reviewHistoryAdmissionProblem |
| `ReviewFolderDrop.folderMetadataBlock` | `ReviewFolderDrop` · folderMutationBlock <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspaceHandoff` · acceptFileCommand |
| `ReviewFolderDrop.folderCaptures` | `ReviewFolderDrop` · folderMutationBlock <br> `WorkspaceFolderJobs` · startFolderJob |
| `WorkspaceFolderJobs.startFolderJob` | `WorkspaceFolderActions` · performFolderMutation <br> `WorkspaceFolderJobs` · transferDroppedFolders |
| `WorkspaceFolderJobs.runFolderWorker` | `WorkspaceFolderJobs` · startFolderJob <br> `WorkspaceUndo` · applyReviewHistory |
| `WorkspaceFolderJobs.updateFolderViews` | `WorkspaceFolderJobs` · recoverFolderJobs, runFolderWorker |
| `Transfers.preparePhotoPreview` | `CopyPhotos` · previewCopyPhotos <br> `Transfers` · previewRename |
| `Transfers.holdReviewForChanges` | `ApplicationExportMove` · performApplicationMove <br> `ReviewPhotoDrag` · transferDroppedPhotos <br> `Transfers` · commitRename, holdReviewForChanges, start <br> `WorkspacePhotoTrash` · requestPhotoTrash <br> `WorkspaceUndo` · applyReviewHistory, replayHistoryFiles |
| `Transfers.resumeReview` | `ApplicationExportMove` · performApplicationMove <br> `ReviewPhotoDrag` · transferDroppedPhotos <br> `Transfers` · commitRename, start <br> `WorkspacePhotoTrash` · requestPhotoTrash <br> `WorkspaceUndo` · applyReviewHistory, replayHistoryFiles |
| `Transfers.acceptTransferInputs` | `CopyPhotos` · commitCopyPhotos <br> `Transfers` · commitRename, submitPhotoTransfer |
| `Transfers.finishTransferInputs` | `Transfers` · releaseUnstartedInputs, renamePhotoInline, start |
| `Transfers.releaseUnstartedInputs` | `CopyPhotos` · commitCopyPhotos <br> `Ingest` · commitIngest <br> `Transfers` · commitRename, submitPhotoTransfer |
| `Transfers.transferBlock` | `Transfers` · newTransferPlanBlock, transferBlock <br> `WorkspaceHandoff` · deliverySelection, executionHandoffBlock, renameProblem <br> `WorkspaceMetadata` · metadataWriteProblem <br> `WorkspacePhotoTrash` · canMovePhotosToTrash <br> `WorkspaceUndo` · reviewHistoryAdmissionProblem |
| `Transfers.newTransferPlanBlock` | `ApplicationExportMove` · moveForApplication <br> `Ingest` · commitIngest <br> `ReviewPhotoDrag` · reserveDrop <br> `Transfers` · continueIngest, copyPlanBlock, transferPlanBlock <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `Transfers.transferPlanBlock` | `Transfers` · commitRename, launchConfirmedIngest, renamePhotoInline, startConfirmedTransfer |
| `Transfers.reconcileTransferReservation` | `Transfers` · start |
| `Transfers.submitPhotoTransfer` | `TransferViews` · submit |
| `Transfers.startConfirmedTransfer` | `CopyPhotos` · commitCopyPhotos <br> `Transfers` · commitRename |
| `Transfers.continueIngest` | `ReviewActivityControls` · jobRow |
| `Ingest.acceptIngestSources` | `Ingest` · commitIngest, previewIngest |
| `Ingest.incoming` | `Ingest` · planIngestWithLocations, prepareIngestSources <br> `TransferDraft` · incoming |
| `Ingest.ingestInputFeedback` | `Ingest` · ingestStartFeedback <br> `TransferDraft` · qualifies |
| `Ingest.ingestMetadataError` | `Ingest` · ingestStartFeedback, previewIngest <br> `TransferDraft` · qualifies |
| `Ingest.acceptIngestStart` | `Ingest` · previewIngest, startIngest |
| `PhotoCopyMetadata.init` | `CopyPhotos` · copyPhotoGroups <br> `FileOperationPlanning` · resolvePhotoCopyInputs <br> `Ingest` · makeIngestGroups |
| `FileOperationPlanning.previewRename` | `FileOperations` · planRename <br> `Transfers` · previewRename, renamePhotoInline |
| `FileOperationPlanning.previewPhotoTransfer` | `FileOperationPlanning` · planDuplicates <br> `ReviewPhotoDrag` · transferDroppedPhotos |
| `FileOperationPlanning.previewPhotoCopy` | `CopyPhotos` · previewCopyPhotos <br> `main` · measureCopy |
| `FileOperationPlanning.previewIngest` | `FileOperationPlanning` · previewIngestSample <br> `Ingest` · planIngestWithLocations |
| `FileOperationPlanning.prepareIngestContinuation` | `Transfers` · continueIngest |
| `FileOperationPlanning.confirmIngest` | `Ingest` · commitIngest <br> `Transfers` · continueIngest |
| `FileOperationExecution.runCopies` | `FileOperations` · execute |
| `FileOperationExecution.runRenames` | `FileOperations` · execute |
| `FileOperationExecution.publishCopy` | `FileOperationExecution` · runCopies <br> `FileOperations` · execute |
| `FileOperationExecution.checkPhotoSource` | `FileOperationExecution` · runRenames <br> `FileOperationHistory` · trashVerifiedCopySources |
| `FileOperationExecution.recordFailure` | `FileOperationExecution` · runCopies, runRenames <br> `FileOperations` · execute |
| `FileOperationExecution.markComplete` | `FileOperationExecution` · runCopies, runRenames <br> `FileOperations` · execute |
| `FileLocationReceipt.prepareForReplay` | `FileLocationReceipt` · reverseLocations |
| `FileLocationReceipt.checkRestorations` | `FileLocationReceipt` · reverseLocations |
| `FileLocationReceipt.copyLocations` | `ApplicationExportMove` · finishPhotoMove <br> `FileLocationReceipt` · copyLocations <br> `PhotoLibrary` · relocatedPhotos <br> `WorkspaceUndo` · applyReviewHistory |
| `FileLocationReceipt.reverseLocations` | `WorkspaceUndo` · replayLocations |
| `ExternalEditorPreferences.files` | `ExportDestinationSetup` · applicationOptions <br> `ExportDestinations` · initial, load <br> `ExportWorkflow` · excludes <br> `ExternalEditorPreferences` · files, setFiles <br> `NativeExportPlugins` · originals, preset <br> `WorkspaceHandoff` · checkOriginalsHandoff |
| `ExportWorkflow.followRename` | `ExportWorkflow` · followRename <br> `Workspace` · followRegroupedPhotos |
| `ExportWorkflow.refreshSources` | `ExportWorkflow` · followRename |
| `ExportWorkflow.blocksMetadata` | `WorkspaceMetadata` · metadataWriteProblem <br> `WorkspacePhotoTrash` · canMovePhotosToTrash |
| `ExportWorkflow.beginExportRead` | `ExportWorkflow` · startExport <br> `NativeExportPlugins` · sendToApplication |
| `ExportWorkflow.conflicts` | `ExportWorkflow` · blocksMetadata, startExport <br> `Transfers` · newTransferPlanBlock |
| `ExportWorkflow.reserve` | `ExportWorkflow` · start <br> `NativeExportPlugins` · sendToApplication |
| `ExportWorkflow.startExport` | `ExportWindow` · send |
| `ExportWorkflow.finishExportJob` | `ExportWorkflow` · startExport |
| `ExportWorkflow.stopForQuit` | `Workspace` · prepareToQuit |
| `ExportJobStaging.offersSavedJPEGEmbedding` | `ExportDestinationSetup` · pluginOptions <br> `ExportJobStaging` · sidecarToEmbed |
| `ExportJobStaging.sidecarToEmbed` | `ExportJobStaging` · prepare, stage, validateSources <br> `ExportWorkflow` · startExport |
| `ExportJobStaging.prepare` | `ExportBatch` · run |
| `ExportJobStaging.revalidate` | `ExportBatch` · send |
| `ExportJobStore.recordBatchDecision` | `ExportWorkflow` · start |
| `ExportJobStore.finishBatchReport` | `ExportWorkflow` · finishReport |
| `ExportJobStore.hasHandoffEvidence` | `ExportJobStore` · pendingReports |
| `ExportJobStore.requestStop` | `ExportWorkflow` · requestStop |
| `WorkspaceCaptureOneCatalog.runCaptureOneHandoff` | `WorkspaceCaptureOneCatalog` · addToCaptureOneCatalog, createCaptureOneCatalog |
| `WorkspaceCaptureOneCatalog.checkCaptureOneResult` | `JobLogView` · jobActions |
| `WorkspaceCaptureOneCatalog.endCaptureOneWaitForQuit` | `Workspace` · prepareToQuit |
| `ExportLinkActions.save` | `ExportLinkActions` · body |
| `PrintLayoutModel.printPhotosAction` | `ReviewCommandActions` · resolveReviewCommand |
| `PrintLayoutModel.submitPrintJob` | `PrintLayoutView` · submit |
| `PrintLayoutModel.printPhotos` | `PrintLayoutModel` · submitPrintJob |
| `PrintLayoutModel.withPrintSources` | `PrintLayoutModel` · printPhotos |
| `PhotoPrintLayout.blockingIssue` | `PhotoPrintLayout` · canPrint <br> `PrintLayoutView` · blockingIssue |
| `PhotoPrintLayout.resolve` | `PrintLayoutModel` · makePlan |
| `PrintNative.deliver` | `PrintLayoutModel` · printPhotos |

## Publication, reporting, recovery and replay · J, H

| Source of decision | Direct consumers |
|---|---|
| `Transfers.stopTransfer` | `JobStatus` · stopJob <br> `Workspace` · prepareToQuit |
| `Transfers.followFileHistory` | `ApplicationExportMove` · finishPhotoMove <br> `Transfers` · verifiedCopyHistory <br> `WorkspacePhotoTrash` · requestPhotoTrash <br> `WorkspaceUndo` · publishReplayedLocations, registerFileHistory, replayHistoryFiles |
| `Transfers.moveReviewValues` | `Workspace` · followRegroupedPhotos, relocateReviewFolder |
| `Transfers.invalidateReviewRead` | `Transfers` · moveReviewValues, takePortableMarks |
| `Transfers.reportRecoveredIngest` | `Transfers` · refreshHistory |
| `FileJob.workflow` | `ExportWorkflow` · startExport <br> `FileJob` · workflow <br> `JobLogView` · transfer <br> `JobStatus` · transfer <br> `Transfers` · refreshHistory, start, stopTransfer |
| `FileJob.movedFileCount` | `FileJob` · outcome <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `FileJob.isIngest` | `ExportWorkflow` · startExport <br> `FileJob` · canContinueIngest, isIngest <br> `FileOperationExecution` · runCopies <br> `FileOperationPlanning` · init <br> `FileOperationRecovery` · recoverPhotoBatches, resolveIngestInspections, sealInterruptedBatch <br> `FileOperations` · execute <br> `JobLogTransferActions` · body, freshStartMessage <br> `OperationJournal` · ingestJobs, init <br> `TransferRecovery` · reconnectFolders <br> `Transfers` · init, reconcileTransferReservation, start <br> `WorkspaceHandoff` · allowsExportAlongsideTransfer |
| `FileJob.isPhotoCopy` | `FileOperationExecution` · publishCopy <br> `FileOperations` · run <br> `JobLogTransferActions` · freshStartMessage <br> `Transfers` · start |
| `FileJob.canContinueIngest` | `JobLogTransferActions` · init <br> `OperationJournal` · stoppedIngestSummary <br> `Transfers` · start |
| `FileJob.unfinishedRenameItems` | `FileJob` · renameReservations <br> `JobLogTransferActions` · init <br> `Transfers` · transferPlanBlock |
| `FileJob.outcome` | `FileOperationHistory` · fileHistoryReceipt, replayFileHistory <br> `FileOperationRecovery` · sealInterruptedBatch <br> `JobLogTransferActions` · fileRow, include, init, resultCounts <br> `TransferCoordinator` · confirmed <br> `Transfers` · finishTransferInputs, start <br> `WorkspacePhotoTrash` · requestPhotoTrash <br> `WorkspaceUndo` · replayHistoryFiles, runReviewHistory |
| `OperationJournal.ingestPredicate` | `OperationJournal` · ingestJobs, legacyIngestSourceGroups, stoppedIngestSummary, unfinished |
| `OperationJournal.stoppedIngestSummary` | `FileOperationPlanning` · stoppedIngest <br> `OperationJournal` · insert |
| `OperationJournal.ingestJobs` | `FileOperations` · verifiedIngestOutputs |
| `FileOperationRecovery.sealInterruptedBatch` | `FileOperationRecovery` · recoverPhotoBatches <br> `FileOperations` · run |
| `FileOperationRecovery.finishIngestReport` | `Transfers` · finishIngestReport |
| `FileOperationRecovery.recoverPhotoBatches` | `Transfers` · refreshHistory |
| `JobStatus.transfer` | `JobStatus` · activeTransferStatus <br> `Transfers` · refreshHistory, reportRecoveredIngest, start |
| `JobStatus.activeTransferStatus` | `JobLogTransferActions` · active, readTransferRecovery <br> `JobStatus` · activeJobStatuses |
| `JobStatus.stopJob` | `JobLogTransferActions` · body <br> `ReviewActivityControls` · jobRow |
| `JobStatus.showJobOutcome` | `CatalogExport` · finishCatalogHandoff <br> `NativeExportPlugins` · sendToApplication <br> `PreviewFileDrag` · openPhotosInPreview <br> `PrintLayoutModel` · submitPrintJob <br> `ReviewPhotoDrag` · reportDropFailure, transferDroppedPhotos <br> `Transfers` · refreshHistory, renamePhotoInline, reportRecoveredIngest, start, submitPhotoTransfer <br> `WorkspaceBatchTemplate` · finishMetadataBatch, reportMetadataPreparationFailure <br> `WorkspaceCaptureOneCatalog` · checkCaptureOneResult <br> `WorkspaceEmbeddedMetadata` · reportMetadataSaveIssue <br> `WorkspaceFolderActions` · reportFolderMutationFailure <br> `WorkspaceFolderJobs` · presentFolderJob, startFolderJob <br> `WorkspaceMetadata` · checkInterruptedSidecar, registerReviewMark <br> `WorkspacePhotoTrash` · requestPhotoTrash <br> `WorkspaceUndo` · runReviewHistory |
| `JobStatus.exportPhase` | `ExportWorkflow` · exportReport <br> `JobStatus` · exportOutcome |
| `TransferRecovery.reconnectFolders` | `JobLogTransferActions` · folderActions <br> `TransferRecovery` · beginTransferReconnect, recordTransferReconnectSelection |
| `JobLog.recorded` | `Transfers` · finishIngestReport <br> `WorkspaceFolderJobs` · finishFolderJob |
| `JobLog.groupIssues` | `JobLog` · currentErrors, errors <br> `ReviewActivityState` · refreshIssues |
| `JobLog.setAcknowledgedIssues` | `ReviewActivityState` · acknowledge, monitor |
| `JobLog.recordReport` | `CatalogExport` · finishCatalogHandoff, inspectInterruptedCatalogs <br> `ExportWorkflow` · finishReport, inspectInterruptedExports <br> `JobLog` · recordReport <br> `WorkspaceBatchTemplate` · finishMetadataBatch, reportMetadataPreparationFailure <br> `WorkspaceUndo` · replayHistoryFiles, replayMetadataHistory |
| `ReviewActivityState.acknowledge` | `ReviewIssuesPopover` · body |
| `WorkspaceUndo.beginReviewAction` | `ApplicationExportMove` · performApplicationMove <br> `BatchTemplateSession` · loadBatchTemplate <br> `ReviewPhotoDrag` · startPhotoDrop <br> `Transfers` · renamePhotoInline, start, submitPhotoTransfer <br> `WorkspaceArrangement` · changeSurveyRows, recordArrangementAction <br> `WorkspaceBatchTemplate` · enqueueMetadataBatch <br> `WorkspaceEmbeddedMetadata` · embedMetadata, retryInspectorWrite <br> `WorkspaceFolderJobs` · startFolderJob <br> `WorkspaceMetadata` · deleteNamedCaptionTemplate, registerReviewMark, saveMetadata <br> `WorkspaceMetadataAutosave` · scheduleMetadataAutosave <br> `WorkspacePhotoTrash` · requestPhotoTrash |
| `WorkspaceUndo.runReviewHistory` | `ReviewCommandActions` · resolveReviewCommand <br> `WorkspaceUndo` · handleReviewHistoryShortcut |
| `WorkspaceUndo.reviewHistoryAdmissionProblem` | `WorkspaceUndo` · runReviewHistory |
| `WorkspaceUndo.applyReviewHistory` | `WorkspaceUndo` · runReviewHistory |
| `WorkspaceUndo.replayLocations` | `WorkspaceUndo` · applyReviewHistory |
| `WorkspaceUndo.replayMetadataHistory` | `WorkspaceUndo` · applyReviewHistory |
| `WorkspaceUndo.replayHistoryFiles` | `WorkspaceUndo` · applyReviewHistory |
| `ReviewUndoHistory.next` | `ReviewCommandActions` · resolveReviewCommand <br> `ReviewCommands` · historyItem <br> `WorkspaceUndo` · runReviewHistory |
| `ReviewUndoHistory.complete` | `WorkspaceUndo` · runReviewHistory |
| `ReviewUndoHistory.followRegroupedPhotos` | `Workspace` · followRegroupedPhotos |
| `ReviewUndoHistory.rebind` | `WorkspaceUndo` · publishReplayedLocations, receiveHistoryEvent, replayHistoryFiles |
| `FileOperationHistory.replayFileHistory` | `WorkspaceUndo` · replayHistoryFiles |
| `FileOperationHistory.planFileHistoryReplay` | `FileOperationHistory` · replayFileHistory |
| `MetadataHistoryReplay.replayHistory` | `WorkspaceUndo` · replayMetadataHistory |
| `ReviewSessionStore.remember` | `ReviewSessionStore` · flush, saveBeforeClosing |
| `ReviewSessionStore.relocate` | `Workspace` · followRegroupedPhotos, relocateReviewFolder |
| `ReviewSessionStore.flush` | `ReviewSessionStore` · scheduleSave <br> `Workspace` · flushReviewSessions |
| `Workspace.prepareToQuit` | `FrameReviewApp` · applicationShouldTerminate |
| `Workspace.flushPendingSaves` | `Workspace` · prepareToQuit |
| `Workspace.queueWorkspaceSave` | `Workspace` · retryTagSave, saveWorkspace |

## ShortcutCommand references

The [interaction matrix](review-interaction.md) explains command families and indirect routes. This table groups cases only when exactly the same source files refer to them. This includes teaching, default bindings, restoration and dispatch. A reference in a file does not by itself mean that a menu or shortcut is installed.

| Cases | Files naming these cases |
|---|---|
| openFolder | CommandPalettePrompt, CommandSearch, CommandSuggestionContext, CommandVocabulary, FolderSidebarView, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| closeFolder, reconnectFolder, favoriteFolder, makeArrangement, reverseSort | CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog |
| recheckFolder, lightTableColumns | CommandPalettePrompt, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| includeSubfolders | CommandPalettePrompt, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog |
| folderBack, folderForward, duplicatePhotos, openParentFolder, importPairedJPEG, lightTableRows, surveyOnSecondDisplay | CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| jumpToNewest | CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary, WorkspaceView |
| openFolderInFinder, folderInfo, duplicateFolder, renameFolder, trashFolder | CommandVocabulary, FolderContextMenu, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary |
| copyFolderPath | CommandVocabulary, FolderBrowserNavigationBar, FolderSidebarView, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary |
| reviewSettings, metadataSettings, locationSettings, shortcutSettings | CommandOption, CommandVocabulary, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary |
| ingest | CommandOption, CommandSuggestionContext, CommandVocabulary, IngestNamingSection, IngestOptionsView, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| rename | CommandOption, CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| copyPhotos | CommandOption, CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| exportPhotos | CommandOption, CommandSearch, CommandSuggestionContext, CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommandPalette, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| exportPrimaryDestination | CommandVocabulary, ExportDestinations, ReviewCommandActions, ReviewKeyRouter, ShortcutCatalog, ShortcutLibrary |
| exportSecondaryDestination | CommandPalettePrompt, CommandVocabulary, ExportDestinations, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary |
| exportThirdDestination, exportFourthDestination | CommandVocabulary, ExportDestinations, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary |
| printPhotos | CommandOption, CommandVocabulary, PrintLayoutView, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| revealInFinder | CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ShortcutCatalog |
| moveToTrash, systemPreview, resetLightTable | CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| copyToClipboard | CommandVocabulary, FrameReviewApp, ReviewCommandActions, ReviewGridSurface, ReviewKeyRouter, ShortcutCatalog, ShortcutLibrary |
| selectAllPhotos | CommandVocabulary, ReviewCommandActions, ReviewGridSurface, ReviewKeyRouter, ShortcutCatalog, ShortcutLibrary, Workspace |
| toggleFocusedSelection | CommandVocabulary, ReviewCommandActions, ReviewCommands, ReviewKeyRouter, ShortcutCatalog, ShortcutLibrary |
| deselectPhotos | CommandSearch, CommandVocabulary, ReviewCommandActions, ReviewCommands, ReviewKeyRouter, ShortcutCatalog, ShortcutLibrary |
| findByFilename, compareHorizontally | CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| findCommands | CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommandPalette, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| undoReview, redoReview, editFieldLayout, tag | CommandVocabulary, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary |
| singlePhoto | CommandPalettePrompt, CommandSuggestionContext, CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| compareVertically | CommandPalettePrompt, CommandVocabulary, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| zoomIn, zoomOut | CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| toggleFit | CommandSuggestionContext, CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| zoomToEye | CommandPalettePrompt, CommandSuggestionContext, CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| fit, actualSize | CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| linkZoom | CommandPalettePrompt, CommandSuggestionContext, CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| pinReference | CommandSuggestionContext, CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| showAll | ShortcutCatalog, ShortcutGuidePDF, WorkspaceView |
| showSelected | ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| showTagged | CommandSuggestionContext, ShortcutCatalog, ShortcutGuidePDF, WorkspaceView |
| showUntagged | ShortcutCatalog, ShortcutGuidePDF |
| filterAllRatings, filterUnrated, filterRating1, filterRating2, filterRating3, filterRating4, filterRating5, filterAllColors, filterRed, filterOrange, filterYellow, filterGreen, filterBlue, filterPink, filterPurple, filterTrash, sortFilename, sortCaptureTime, sortModifiedTime, sortColor, sortRating, sortArrangement, rate1, rate2, rate3, rate4, rate5, colorNone, colorOrange, colorPink, colorPurple, colorTrash, embedJPEG, embedDNG, embedARW, embedCR3, embedNEF | ShortcutCatalog |
| filterNoColor, colorRed, colorYellow, colorGreen, colorBlue, embedTIFF | ShortcutCatalog, ShortcutLibrary |
| clearFilters | CommandPalettePrompt, CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF |
| editCustomSorts | CommandSearch, CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog, WorkspaceView |
| toggleFolders | CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, WorkspaceView |
| toggleDetails | CommandOption, CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, WorkspaceView |
| toggleFilmstrip | CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ShortcutCatalog |
| filmstripBottom | CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog |
| filmstripLeft | CommandPalettePrompt, CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog |
| togglePanels | CommandPalettePrompt, CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| resetLayout | CommandVocabulary, PreviewView, ReviewCommands, ShortcutCatalog, WorkspaceView |
| previousFrame, nextFrame | CommandVocabulary, ReviewCommandActions, ReviewCommands, ReviewKeyExecution, ReviewKeyRouter, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| toggleTag | CommandVocabulary, InspectorControls, InspectorSections, PhotoContextMenu, PreviewView, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, SurveyCanvas |
| untag | CommandVocabulary, ReviewCommandActions, ShortcutCatalog, ShortcutLibrary, WorkspaceSurvey |
| survey | CommandPalettePrompt, CommandSuggestionContext, CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, WorkspaceArrangement |
| removeFromSurvey | CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary, SurveyCanvas |
| untagAll | CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary, WorkspaceSurvey |
| rate0 | InspectorControls, ReviewCommandActions, ShortcutCatalog |
| focusCaption | CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| saveMetadata | CommandVocabulary, MetadataInspector, ReviewCommandActions, ReviewCommands, ReviewKeyRouter, SelectionMetadataInspector, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, TemplateEditor |
| saveAndNext | CommandPalettePrompt, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, TemplateEditor |
| saveAndPrevious | CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary, TemplateEditor |
| copyMetadata | CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| pasteMetadata | CommandPalettePrompt, CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| batchTemplate | CommandPalettePrompt, CommandSuggestionContext, CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF |
| setCreatorDetails | CommandOption, CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| showContactSheet | CommandSuggestionContext, CommandVocabulary, PreviewView, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| showPreview | CommandSuggestionContext, CommandVocabulary, PhotoContextMenu, ReviewCommandActions, ReviewCommands, ReviewToolbar, ShortcutCatalog, ShortcutGuidePDF, ShortcutLibrary |
| showLog | CommandOption, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| showShortcutHelp | CommandSearch, CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommands, ShortcutCatalog |
| printKeyboardShortcuts | CommandSuggestionContext, CommandVocabulary, ReviewCommandActions, ReviewCommandPalette, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
| customizeExportPlugins | CommandPalettePrompt, CommandVocabulary, ExportWindow, ReviewCommandActions, ReviewCommandPalette, ReviewCommands, ShortcutCatalog, ShortcutLibrary |
