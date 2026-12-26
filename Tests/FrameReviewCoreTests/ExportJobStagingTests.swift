import Darwin
import Foundation
import Synchronization
import Testing
@testable import FrameReviewCore

struct ExportJobStagingTests {
    @Test(arguments: ["xmp", "acr"])
    func plainExportRejectsACompanionThatNowBelongsToAnotherPhoto(_ suffix: String) async throws {
        try await withFolders { source, jobs in
            try Data([1]).write(to: source.appending(path: "Frame.tif"))
            try Data([2]).write(to: source.appending(path: "Frame." + suffix))
            let captures = try await readCaptures(source)
            try #require(captures.count == 1 && captures.first?.files.count == 2)
            try Data([3]).write(to: source.appending(path: "Frame.ARW"))
            let descriptor = ExportPluginDescriptor(identifier: "org.example.files", displayName: "Files",
                destinationLabel: "Folder", acceptedFileKinds: [.raster, .xmp, .adjustment])
            let id = UUID()
            await #expect(throws: ExportJobStagingError.changedCapture("Frame.tif")) {
                try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Output",
                    options: [:], jobID: id, jobsRoot: jobs)
            }
            #expect(!FileManager.default.fileExists(atPath: jobs.appending(path: id.uuidString).path))
            let imageOnly = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor,
                destination: "Output", options: [:], jobID: UUID(), jobsRoot: jobs, fileTypes: [.otherRaster])
            #expect(imageOnly.manifest.captures.first?.files.map(\.kind) == [.raster])
        }
    }

    @Test func stagedCompanionOwnershipIgnoresEditsToAnOmittedImage() async throws {
        try await withFolders { source, jobs in
            let jpeg = source.appending(path: "Frame.jpg")
            try Data([1]).write(to: source.appending(path: "Frame.ARW"))
            try Data([2]).write(to: source.appending(path: "Frame.xmp"))
            try Data([3]).write(to: jpeg)
            let captures = try await readCaptures(source)
            try Data([4]).write(to: jpeg, options: .atomic)
            let descriptor = ExportPluginDescriptor(identifier: "org.example.files", displayName: "Files",
                destinationLabel: "Folder", acceptedFileKinds: [.raw, .xmp])
            let staged = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor,
                destination: "Output", options: [:], jobID: UUID(), jobsRoot: jobs)
            #expect(staged.manifest.captures.first?.files.map(\.kind) == [.raw, .xmp])
        }
    }

    @Test func rawOnlyChecksXMPOnlyWhenItDeterminesOutput() async throws {
        try await withFolders { source, jobs in
            let xmp = source.appending(path: "Frame.xmp")
            try Data([1]).write(to: source.appending(path: "Frame.NEF"))
            try Data([2]).write(to: xmp)
            let captures = try await readCaptures(source)
            let descriptor = ExportPluginDescriptor(protocolVersion: 2, identifier: "org.example.raw", displayName: "RAW",
                                                     destinationLabel: "Folder", acceptedFileKinds: [.raw],
                                                     requestedFields: [.caption])
            try Data([3]).write(to: xmp, options: .atomic)
            let job = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Output",
                options: [:], jobID: UUID(), jobsRoot: jobs, fieldsRead: [.original, .folder]) { _, _ in
                #expect(throws: Never.self) { try Data([4]).write(to: xmp, options: .atomic) }
            }
            try job.revalidate()
            #expect(job.manifest.captures.first?.files.map(\.kind) == [.raw])
            for disclosure in [false, true] {
                await #expect(throws: ExportJobStagingError.changedCapture("Frame.NEF")) {
                    try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Output",
                        options: [:], jobID: UUID(), jobsRoot: jobs,
                        disclosure: .init(enabled: disclosure ? [.caption] : []),
                        fieldsRead: disclosure ? [] : [.jobid])
                }
            }
        }
    }

    @Test func jpegOnlyChecksThePairedRawWhenItsMetadataIsUsed() async throws {
        try await withFolders { source, jobs in
            let raw = source.appending(path: "Pair.NEF")
            try Data([1]).write(to: raw)
            try Data([2]).write(to: source.appending(path: "Pair.JPG"))
            let captures = try await readCaptures(source)
            let descriptor = ExportPluginDescriptor(protocolVersion: 2, identifier: "org.example.photo", displayName: "Photo",
                                                    destinationLabel: "Folder", acceptedFileKinds: [.raster])
            try Data([3]).write(to: raw, options: .atomic)
            let job = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Output",
                                                        options: [:], jobID: UUID(), jobsRoot: jobs, fileTypes: [.jpeg])
            try job.revalidate()
            #expect(job.manifest.captures.first?.files.map(\.kind) == [.raster])
            await #expect(throws: ExportJobStagingError.changedCapture("Pair.NEF")) {
                try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Output",
                                                  options: [:], jobID: UUID(), jobsRoot: jobs, fileTypes: [.jpeg],
                                                  fieldsRead: [.capturedate])
            }
        }
    }

    @Test func stagesEachFileCombinationAndDisclosesOnlyChosenOriginalPaths() async throws {
        try await withFolders { source, jobs in
            for ext in ["JPG", "ARW", "xmp"] {
                try Data(ext.utf8).write(to: source.appending(path: "Frame." + ext))
            }
            let captures = try await readCaptures(source)
            try #require(captures.count == 1)
            let capture = try #require(captures.first)
            let descriptor = ExportPluginDescriptor(protocolVersion: 2, identifier: "org.example.types", displayName: "Delivery",
                destinationLabel: "Folder", acceptedFileKinds: [.raster, .raw, .xmp], requestedFields: [.originalPaths],
                fileTypes: [.jpeg, .raw, .xmp], defaultFileTypes: [.jpeg])
            #expect(descriptor.defaultTypes == [.jpeg])
            #expect(throws: ExportProtocolError.self) { try descriptor.validateSelection([]) }
            #expect(throws: ExportProtocolError.self) { try descriptor.validateSelection([.otherRaster]) }
            let choices: [Set<ExportFileType>] = [[.jpeg], [.raw], [.xmp], [.jpeg, .raw], [.jpeg, .xmp],
                                                  [.raw, .xmp], [.jpeg, .raw, .xmp]]
            for selected in choices {
                let paths = try await ExportMetadataField.photoValues([.originalPaths], for: capture,
                    accepted: Set(descriptor.acceptedFileKinds), date: .now, timeZone: .current, reader: XMPStore(), fileTypes: selected)
                let expected = capture.files.filter { selected.contains(ExportFileType($0)) }
                #expect(paths["originalPaths"] == expected.map(\.url.path))
                let disclosure = ExportDisclosure(enabled: [.originalPaths], photos: [capture.id: paths])
                let job = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Shoot",
                    options: [:], jobID: UUID(), jobsRoot: jobs, filenameStem: { _, _ in "Client_0001" },
                    disclosure: disclosure, fileTypes: selected)
                try job.revalidate()
                let staged = try #require(job.manifest.captures.first)
                #expect(staged.files.count == selected.count)
                #expect(staged.metadata == paths)
                #expect(staged.files.map(\.kind) == expected.map { ExportFileKind($0.kind) })
                for (file, original) in zip(staged.files, expected) {
                    #expect(file.path.hasSuffix("/Client_0001." + original.url.pathExtension))
                    #expect(try Data(contentsOf: original.url) == Data(original.url.pathExtension.utf8))
                }
            }
        }
    }

    @Test func contextRequiresBothTheDeclarationAndTheSavedGrant() async throws {
        try await withFolders { source, jobs in
            let image = source.appending(path: "Sample.jpg")
            try Data("photo".utf8).write(to: image)
            try Data("extra".utf8).write(to: source.appending(path: "Sample.xmp"))
            let captures = try await readCaptures(source)
            let capture = try #require(captures.first)
            let descriptor = ExportPluginDescriptor(protocolVersion: 2, identifier: "com.example.delivery", displayName: "Delivery",
                                                    destinationLabel: "Folder", acceptedFileKinds: [.raster],
                                                    requestedFields: [.originalPaths, .folder])
            let invalid: [ExportDisclosure] = [
                .init(context: ["folder": "unapproved"]),
                .init(enabled: [.folder], photos: [capture.id: ["originalPaths": [image.path]]]),
                .init(enabled: [.folderPath], context: ["folderPath": source.path])
            ]
            for disclosure in invalid {
                let id = UUID()
                await #expect(throws: ExportProtocolError.self) {
                    try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Samples",
                                                      options: [:], jobID: id, jobsRoot: jobs, disclosure: disclosure)
                }
                #expect(!FileManager.default.fileExists(atPath: jobs.appending(path: id.uuidString).path))
            }
            let photo = try await ExportMetadataField.photoValues([.originalPaths], for: capture, accepted: [.raster],
                                                                   date: .now, timeZone: .current, reader: XMPStore())
            let approved = ExportDisclosure(enabled: [.originalPaths], photos: [capture.id: photo])
            let job = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Samples",
                                                       options: [:], jobID: UUID(), jobsRoot: jobs, disclosure: approved)
            #expect(job.manifest.context == nil)
            #expect(job.manifest.captures.first?.metadata == ["originalPaths": [capture.primary.url.path]])
            #expect(job.manifest.captures.first?.files.count == 1)
        }
    }

    @Test func renameIncludesCompanionsAndRejectsDuplicateOrUnsafeNamesBeforeStaging() async throws {
        try await withFolders { source, jobs in
            for name in ["One.JPG", "One.XMP", "Two.JPG"] {
                try Data(name.utf8).write(to: source.appending(path: name))
            }
            let captures = try await readCaptures(source)
            let descriptor = ExportPluginDescriptor(identifier: "com.example.delivery", displayName: "Delivery",
                                                    destinationLabel: "Folder", acceptedFileKinds: [.raster, .xmp])
            for invalidName in ["same", "../escape", "unsafe:name"] {
                let id = UUID()
                await #expect(throws: ExportProtocolError.self) {
                    try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Samples",
                                                      options: [:], jobID: id, jobsRoot: jobs, filenameStem: { _, _ in invalidName })
                }
                #expect(!FileManager.default.fileExists(atPath: jobs.appending(path: id.uuidString).path))
            }
            let job = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "Samples",
                                                       options: [:], jobID: UUID(), jobsRoot: jobs,
                                                       filenameStem: { _, index in "Photo_\(index)" })
            try job.revalidate()
            for (index, item) in job.manifest.captures.enumerated() {
                #expect(item.files.allSatisfy { $0.path.contains("/Photo_\(index).") })
            }
            #expect(job.manifest.captures.flatMap(\.files).count == 3)
        }
    }

    @Test func exportRenamingPreservesTheOwnerOfEachXMP() async throws {
        try await withFolders { source, jobs in
            for name in ["Frame.NEF", "Frame.xmp", "Developed.tif", "Developed.tif.xmp"] {
                try Data(name.utf8).write(to: source.appending(path: name))
            }
            let captures = try await readCaptures(source)
            let raw = try #require(captures.first { $0.filename == "Frame.NEF" })
            let developed = try #require(captures.first { $0.filename == "Developed.tif" })
            let descriptor = ExportPluginDescriptor(identifier: "org.example.files", displayName: "Files",
                destinationLabel: "Folder", acceptedFileKinds: [.raw, .raster, .xmp])
            let jobID = UUID()
            await #expect(throws: ExportProtocolError.self) {
                try await ExportJobStager.prepare(captures: [raw], descriptor: descriptor, destination: "Samples",
                    options: [:], jobID: jobID, jobsRoot: jobs, filenameStem: { _, _ in "Proof.jpg" })
            }
            #expect(!FileManager.default.fileExists(atPath: jobs.appending(path: jobID.uuidString).path))
            let staged = try await ExportJobStager.prepare(captures: [developed], descriptor: descriptor,
                destination: "Samples", options: [:], jobID: UUID(), jobsRoot: jobs, filenameStem: { _, _ in "Proof.jpg" })
            let leaves = staged.manifest.captures.flatMap(\.files).map { ($0.path as NSString).lastPathComponent }
            #expect(leaves == ["Proof.jpg.tif", "Proof.jpg.tif.xmp"])
        }
    }

    @Test func localFolderPreservesComponentOnlyExportsAndSeparatePhotos() async throws {
        try await withFolders { source, _ in
            func capture(_ names: [String]) -> ExportPreparedCapture {
                let id = UUID()
                return .init(id: id, files: names.map { name in
                    let kind = PhotoFile.Kind.from(extension: (name as NSString).pathExtension)!
                    return .init(path: "files/\(id)/\(name)", kind: ExportFileKind(kind), byteCount: 1)
                })
            }
            let xmp = capture(["Frame.jpg.xmp"])
            let adjustments = capture(["Frame.xmp", "Frame.acr"])
            let raw = capture(["Frame.NEF"])
            let jpeg = capture(["Frame.jpg"])
            try ExportSubfolder.checkPhotoNames([xmp, adjustments], in: source)
            try ExportSubfolder.checkPhotoNames([raw, xmp], in: source)
            try ExportSubfolder.checkPhotoNames([xmp, raw], in: source)
            try ExportSubfolder.checkPhotoNames([raw, capture(["Frame.jpg", "Frame.jpg.xmp"])], in: source)
            try ExportSubfolder.checkPhotoNames([capture(["Frame.NEF", "Frame.jpg"])], in: source)
            #expect(throws: ExportProtocolError.self) { try ExportSubfolder.checkPhotoNames([raw, jpeg], in: source) }
            #expect(throws: ExportProtocolError.self) { try ExportSubfolder.checkPhotoNames([raw, adjustments], in: source) }
        }
    }

    @Test func publishesOnlyAcceptedMembersWithExactNamesAndIndependentBytes() async throws {
        try await withFolders { source, jobs in
            let rasterName = PhotoLibrary.caseSensitiveNames(at: source) ? "Résumé Frame.JpG" : "RÉSUMÉ frame.JpG"
            let members = [
                "Résumé Frame.ARW": Data(repeating: 0xAB, count: 2_097_163),
                rasterName: Data([0xEF, 0xA3]),
                "Résumé Frame.XMP": Data("<xmp>metadata</xmp>".utf8),
                "Résumé Frame.WAV": Data([0x6E, 0x6F])
            ]
            for (name, bytes) in members { try bytes.write(to: source.appendingPathComponent(name)) }
            try Data([0x36]).write(to: source.appendingPathComponent("Another Photo.JPG"))
            let captures = try await readCaptures(source)
            try #require(captures.count == 2)
            let updates = Mutex<[Int]>([])
            let jobID = UUID()
            let stagedJob = try await stage(captures, jobs: jobs, jobID: jobID) { complete, total in
                #expect(total == 2)
                updates.withLock { $0.append(complete) }
            }

            let manifest = stagedJob.manifest
            let job = jobs.appendingPathComponent(jobID.uuidString)
            var jobState = stat()
            try #require(lstat(job.path, &jobState) == 0)
            #expect(stagedJob.directoryIdentity ==
                    "\(jobState.st_dev):\(jobState.st_ino):\(jobState.st_birthtimespec.tv_sec):\(jobState.st_birthtimespec.tv_nsec)")
            let manifestData = try Data(contentsOf: job.appendingPathComponent("manifest.json"))
            let committed = try JSONDecoder().decode(ExportJobManifest.self, from: manifestData)
            #expect(manifest == committed)
            #expect(updates.withLock { $0 } == [0, 1, 2])
            let attributes = try FileManager.default.attributesOfItem(atPath: job.path)
            #expect((attributes[.posixPermissions] as? Int) == 0o700)
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: job.path)) == ["files", "manifest.json"])
            let manifestText = String(decoding: manifestData, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            #expect(!manifestText.contains(source.path))
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: job.appendingPathComponent("files").path))
                    == Set(manifest.captures.map { $0.id.uuidString }))

            for (capture, prepared) in zip(captures, manifest.captures) {
                let selected = capture.files.filter { $0.kind != .audio }
                #expect(prepared.files.count == selected.count)
                let relativeFolder = "files/\(prepared.id.uuidString)"
                let contents = try FileManager.default.contentsOfDirectory(atPath: job.appendingPathComponent(relativeFolder).path)
                #expect(Set(contents.map { Data($0.utf8) }) == Set(selected.map { Data($0.url.lastPathComponent.utf8) }))
                for (original, output) in zip(selected, prepared.files) {
                    #expect(Data(output.path.utf8) == Data("\(relativeFolder)/\(original.url.lastPathComponent)".utf8))
                    let staged = job.appendingPathComponent(output.path)
                    #expect(try Data(contentsOf: original.url) == Data(contentsOf: staged))
                    #expect(output.byteCount == original.bytes)
                    var sourceState = stat()
                    var stagedState = stat()
                    #expect(lstat(original.url.path, &sourceState) == 0)
                    #expect(lstat(staged.path, &stagedState) == 0)
                    #expect(sourceState.st_dev != stagedState.st_dev || sourceState.st_ino != stagedState.st_ino)
                    #expect(original.isCurrent())
                }
            }
            try FileManager.default.removeItem(at: source)
            try stagedJob.revalidate()
        }
    }

    @Test func staleImageCannotStartAJob() async throws {
        try await withFolders { source, jobs in
            let image = source.appendingPathComponent("Review.JPG")
            try Data([1]).write(to: image)
            let captures = try await readCaptures(source)
            let jobID = UUID()
            try Data([2, 3]).write(to: image, options: .atomic)
            await #expect(throws: ExportJobStagingError.changedCapture("Review.JPG")) {
                try await stage(captures, jobs: jobs, jobID: jobID)
            }
            #expect(!FileManager.default.fileExists(atPath: jobs.appendingPathComponent(jobID.uuidString).path))
            #expect(try Data(contentsOf: image) == Data([2, 3]))
        }
    }

    @Test func exportKeepsTheVerifiedSidecarCopy() async throws {
        try await withFolders { source, jobs in
            try Data([1]).write(to: source.appendingPathComponent("Review.JPG"))
            let sidecar = source.appendingPathComponent("Review.xmp")
            let approved = Data("approved".utf8)
            let later = Data("later".utf8)
            try approved.write(to: sidecar)
            let captures = try await readCaptures(source)
            let jobID = UUID()
            let staged = try await stage(captures, jobs: jobs, jobID: jobID) { complete, total in
                guard complete == total else { return }
                #expect(throws: Never.self) { try later.write(to: sidecar, options: .atomic) }
            }
            try staged.revalidate()
            let copy = try #require(staged.manifest.captures.first?.files.first(where: { $0.kind == .xmp }))
            let output = jobs.appendingPathComponent(jobID.uuidString).appendingPathComponent(copy.path)
            #expect(try Data(contentsOf: output) == approved)
            #expect(try Data(contentsOf: sidecar) == later)
        }
    }

    @Test func unsupportedCaptureHasNoStageAndCancellationRemovesOnlyItsOwnJob() async throws {
        try await withFolders { source, jobs in
            let image = source.appendingPathComponent("Review.JPG")
            try Data([1]).write(to: image)
            let captures = try await readCaptures(source)
            let rejectedID = UUID()
            let unsupported = ExportPluginDescriptor(
                identifier: "test.raw", displayName: "RAW only", destinationLabel: "Destination",
                acceptedFileKinds: [.raw, .xmp]
            )
            await #expect(throws: ExportJobStagingError.unsupportedCapture("Review.JPG")) {
                try await ExportJobStager.prepare(captures: captures, descriptor: unsupported, destination: "/target",
                                                  options: [:], jobID: rejectedID, jobsRoot: jobs)
            }
            #expect(!FileManager.default.fileExists(atPath: jobs.appendingPathComponent(rejectedID.uuidString).path))

            let occupiedID = UUID()
            let occupied = jobs.appendingPathComponent(occupiedID.uuidString)
            try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: occupied, withDestinationURL: source)
            await #expect(throws: POSIXError(.EEXIST)) {
                try await stage(captures, jobs: jobs, jobID: occupiedID)
            }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: occupied.path) == source.path)

            let canceledID = UUID()
            // Cancel the stage, leaving the test task alive to verify cleanup.
            let staging = Task {
                try await stage(captures, jobs: jobs, jobID: canceledID) { complete, _ in
                    if complete == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            await #expect(throws: CancellationError.self) { try await staging.value }
            #expect(try FileManager.default.contentsOfDirectory(atPath: jobs.path) == [occupiedID.uuidString])
            #expect(try Data(contentsOf: image) == Data([1]))
        }
    }

    @Test func replacementStagePathIsNeverDeletedOrPublished() async throws {
        try await withFolders { source, jobs in
            try Data([1]).write(to: source.appendingPathComponent("Review.JPG"))
            let captures = try await readCaptures(source)
            let jobID = UUID()
            let previous = jobs.appendingPathComponent("moved-stage")
            let current = jobs.appendingPathComponent(jobID.uuidString)
            let marker = current.appendingPathComponent("unrelated")
            await #expect(throws: ExportJobStagingError.invalidStagingFolder) {
                try await stage(captures, jobs: jobs, jobID: jobID) { complete, _ in
                    guard complete == 1 else { return }
                    #expect(throws: Never.self) {
                        try FileManager.default.moveItem(at: current, to: previous)
                        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false)
                        try Data([3]).write(to: marker)
                    }
                }
            }
            #expect(try Data(contentsOf: marker) == Data([3]))
            #expect(try FileManager.default.contentsOfDirectory(atPath: current.path) == ["unrelated"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: previous.path) == ["files"])
        }
    }

    enum PrelaunchChange: CaseIterable, Sendable {
        case rootDirectory, jobDirectory, filesDirectory, captureDirectory, manifest, captureMember
    }

    @Test(arguments: PrelaunchChange.allCases)
    func postStageChangesAreRejectedBeforeLaunch(_ change: PrelaunchChange) async throws {
        try await withFolders { source, jobs in
            try Data([1]).write(to: source.appendingPathComponent("Review.JPG"))
            let captures = try await readCaptures(source)
            let jobID = UUID()
            let staged = try await stage(captures, jobs: jobs, jobID: jobID)
            try staged.revalidate()
            let job = jobs.appendingPathComponent(jobID.uuidString)
            let capture = try #require(staged.manifest.captures.first)
            let prepared = try #require(capture.files.first)
            let expected: ExportJobStagingError
            switch change {
            case .rootDirectory, .jobDirectory, .filesDirectory, .captureDirectory:
                let directory: URL
                switch change {
                case .rootDirectory: directory = jobs
                case .jobDirectory: directory = job
                case .filesDirectory: directory = job.appendingPathComponent("files")
                default: directory = job.appendingPathComponent(prepared.path).deletingLastPathComponent()
                }
                let recoveryParent = change == .rootDirectory ? jobs.deletingLastPathComponent() : jobs
                try FileManager.default.moveItem(at: directory, to: recoveryParent.appendingPathComponent("moved"))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                expected = .invalidStagingFolder
            case .manifest:
                let url = job.appendingPathComponent("manifest.json")
                var bytes = try Data(contentsOf: url)
                bytes[0] = 0x20
                let handle = try FileHandle(forWritingTo: url)
                try handle.write(contentsOf: bytes)
                try handle.close()
                expected = .couldNotVerify("manifest.json")
            case .captureMember:
                try Data([2]).write(to: job.appendingPathComponent(prepared.path))
                expected = .couldNotVerify("Review.JPG")
            }
            #expect(throws: expected) { try staged.revalidate() }
            if change == .jobDirectory {
                let replacement = job.appendingPathComponent("unrelated")
                try Data([3]).write(to: replacement)
                staged.discardBeforeLaunch()
                #expect(try Data(contentsOf: replacement) == Data([3]))
                #expect(try Data(contentsOf: jobs.appendingPathComponent("moved").appendingPathComponent(prepared.path))
                        == Data([1]))
            }
        }
    }

    @Test func discardClearsEveryPreparedCaptureAndKeepsUnrelatedJobs() async throws {
        try await withFolders { source, jobs in
            let originals = 192
            for index in 0..<originals {
                try Data([1]).write(to: source.appendingPathComponent("Frame-\(index).JPG"))
            }
            let captures = try await readCaptures(source)
            let jobID = UUID()
            let staged = try await stage(captures, jobs: jobs, jobID: jobID)
            try #require(staged.manifest.captures.count == originals)
            let unrelated = jobs.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
            let marker = unrelated.appendingPathComponent("unrelated")
            try Data([3]).write(to: marker)

            staged.discardBeforeLaunch()
            staged.discardBeforeLaunch()

            #expect(try FileManager.default.contentsOfDirectory(atPath: jobs.path) == [unrelated.lastPathComponent])
            #expect(try Data(contentsOf: marker) == Data([3]))
            #expect(try FileManager.default.contentsOfDirectory(atPath: source.path).count == originals)
        }
    }

    private func stage(
        _ captures: [PhotoCapture], jobs: URL, jobID: UUID, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> StagedExportJob {
        let descriptor = ExportPluginDescriptor(
            identifier: "test.local-folder", displayName: "Local Folder", destinationLabel: "Destination",
            destinationKind: .folder, acceptedFileKinds: [.raw, .raster, .xmp]
        )
        return try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "/target",
                                                options: [:], jobID: jobID, jobsRoot: jobs, progress: progress)
    }

    private func readCaptures(_ source: URL) async throws -> [PhotoCapture] {
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete { return scan.captures }
        return []
    }

    private func withFolders(_ test: (URL, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Private Source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await test(source, root.appendingPathComponent("Export Jobs"))
    }
}
