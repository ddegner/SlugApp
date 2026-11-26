import Foundation
import FrameReviewCore
import Testing

struct ExportProtocolTests {
    @Test func localFolderDescriptorAndIndependentReceiptUseTheSameContract() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let descriptorURL = root.appending(path: "Examples/ExportExtensions/LocalFolder/extension.json")
        let decoder = JSONDecoder()
        let descriptor = try decoder.decode(ExportPluginDescriptor.self, from: Data(contentsOf: descriptorURL))
        try descriptor.validate()
        #expect(descriptor.identifier == "org.framereview.local-folder")
        #expect(descriptor.effectiveDestinationKind == .folder)
        #expect(descriptor.acceptedFileKinds == [.raw, .raster, .xmp, .adjustment, .audio])
        let manifest = try decoder.decode(ExportJobManifest.self, from: Data("""
        {
          "protocolVersion": 1,
          "jobID": "A0F285FF-4959-4FDE-ADCB-922B14854397",
          "extensionIdentifier": "org.framereview.local-folder",
          "destination": "/absolute/output",
          "options": {},
          "captures": [{
            "id": "34b36154-339c-4016-a951-f08a5b8c989e",
            "files": [
              {"path": "files/34b36154-339c-4016-a951-f08a5b8c989e/Frame.JPG", "kind": "raster", "byteCount": 4096},
              {"path": "files/34b36154-339c-4016-a951-f08a5b8c989e/Frame.xmp", "kind": "xmp", "byteCount": 512}
            ]
          }]
        }
        """.utf8))
        try manifest.validate(against: descriptor)
        let encoded = try JSONEncoder().encode(manifest)
        #expect(try decoder.decode(ExportJobManifest.self, from: encoded) == manifest)
        #expect(String(decoding: encoded, as: UTF8.self).contains("\"id\":\"34b36154-339c-4016-a951-f08a5b8c989e\""))

        let receipt = try decoder.decode(ExportJobResult.self, from: Data("""
        {
          "protocolVersion": 1,
          "jobID": "A0F285FF-4959-4FDE-ADCB-922B14854397",
          "extensionIdentifier": "org.framereview.local-folder",
          "captures": [{
            "id": "34b36154-339c-4016-a951-f08a5b8c989e",
            "status": "accepted",
            "outputIdentifier": "a0f285ff-4959-4fde-adcb-922b14854397/34b36154-339c-4016-a951-f08a5b8c989e"
          }]
        }
        """.utf8))
        try receipt.validate(against: manifest)
        #expect(receipt.captures[0].id == manifest.captures[0].id)
        #expect(receipt.captures[0].status == .accepted)
    }

    @Test func descriptorOptionsHaveTypedDefaultsAndScalarValues() throws {
        let descriptor = descriptor(options: [
            .init(key: "album", label: "Album name", kind: .text, required: true),
            .init(key: "publish", label: "Publish", kind: .boolean, defaultValue: .flag(false)),
            .init(key: "privacy", label: "Privacy", kind: .choice, choices: ["private", "public"], defaultValue: .text("private")),
        ])
        try descriptor.validate()
        #expect(descriptor.destinationKind == nil)
        #expect(descriptor.effectiveDestinationKind == .text)
        let options: [String: ExportOptionValue] = ["album": .text("News"), "publish": .flag(false), "privacy": .text("private")]
        try descriptor.validateOptions(options)
        #expect(throws: ExportProtocolError.self) { try descriptor.validateOptions(["publish": .flag(false)]) }
        let manifest = manifest(options: options)
        try manifest.validate(against: descriptor)
        let encoded = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(ExportJobManifest.self, from: encoded)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let values = try #require(json["options"] as? [String: Any])
        #expect(decoded == manifest)
        #expect(values["album"] as? String == "News")
        #expect(values["publish"] as? Bool == false)
        #expect(values["privacy"] as? String == "private")
        for invalid in ["1", "null", "[]", "{}"] {
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(ExportOptionValue.self, from: Data(invalid.utf8))
            }
        }
    }

    @Test func invalidDescriptorVersionsAndOptionDefinitionsAreRejected() throws {
        #expect(throws: ExportProtocolError.unsupportedVersion(2)) { try descriptor(version: 2).validate() }
        for invalid in [
            descriptor(identifier: "../extension"),
            descriptor(acceptedKinds: []),
            descriptor(acceptedKinds: [.raster, .raster]),
            descriptor(options: [
                .init(key: "share", label: "Share", kind: .boolean),
                .init(key: "share", label: "Share more", kind: .text),
            ]),
            descriptor(options: [.init(key: "access", label: "Access", kind: .choice)]),
            descriptor(options: [.init(key: "access", label: "Access", kind: .choice, choices: ["same", "same"])]),
            descriptor(options: [.init(key: "access", label: "Access", kind: .choice, choices: ["private"], defaultValue: .text("public"))]),
            descriptor(options: [.init(key: "share", label: "Share", kind: .boolean, defaultValue: .text("yes"))]),
        ] {
            #expect(throws: ExportProtocolError.self) { try invalid.validate() }
        }
    }

    @Test func manifestChecksDestinationAndOnlyApprovedOptions() throws {
        let folder = descriptor(destinationKind: .folder, options: [
            .init(key: "album", label: "Album name", kind: .text, required: true),
            .init(key: "privacy", label: "Privacy", kind: .choice, choices: ["private", "public"]),
        ])
        try manifest(destination: "/Volumes/Photo Drive/Exports", options: ["album": .text("Assignment")]).validate(against: folder)
        for invalid in [
            manifest(destination: "Exports", options: ["album": .text("Assignment")]),
            manifest(destination: "/Volumes/../Exports", options: ["album": .text("Assignment")]),
            manifest(destination: "/Exports", options: ["album": .text(" ")]),
            manifest(destination: "/Exports", options: ["album": .flag(true)]),
            manifest(destination: "/Exports"),
            manifest(destination: "/Exports", options: ["album": .text("Assignment"), "privacy": .text("unknown")]),
            manifest(destination: "/Exports", options: ["album": .text("Assignment"), "undeclared": .flag(true)]),
            manifest(identifier: "org.example.different", destination: "/Exports", options: ["album": .text("Assignment")]),
        ] {
            #expect(throws: ExportProtocolError.self) { try invalid.validate(against: folder) }
        }
        #expect(throws: ExportProtocolError.unsupportedVersion(2)) { try manifest(version: 2).validate(against: folder) }
    }

    @Test func manifestRejectsMisplacedPathsCollisionsAndUnusableMembers() throws {
        let id = UUID()
        let directory = "files/\(id.uuidString)"
        let descriptor = descriptor(acceptedKinds: [.raster])
        let file = ExportPreparedFile(path: "\(directory)/Frame.jpg", kind: .raster, byteCount: 0)
        let combining = ExportPreparedFile(path: "\(directory)/\u{0301}Frame.jpg", kind: .raster, byteCount: 0)
        let capture = ExportPreparedCapture(id: id, files: [file])
        try manifest(captures: [.init(id: id, files: [file, combining])]).validate(against: descriptor)
        for path in [
            "/\(directory)/Frame.jpg", "files/\(UUID().uuidString)/Frame.jpg", "\(directory)/../Frame.jpg",
            "\(directory)//Frame.jpg", "\(directory)/", "\(directory)/.", "\(directory)/..",
            "\(directory)/subdir/\u{0301}Frame.jpg", "\(directory)/colon:\u{0301}Frame.jpg",
            "\(directory)/Null\0.jpg", "\(directory)/\(String(repeating: "e", count: 256))",
            "files/\(id.uuidString.lowercased())/Frame.jpg",
        ] {
            let badFile = ExportPreparedFile(path: path, kind: .raster, byteCount: 1)
            let invalid = manifest(captures: [.init(id: id, files: [badFile])])
            #expect(throws: ExportProtocolError.self) { try invalid.validate(against: descriptor) }
        }
        let alias = ExportPreparedFile(path: "\(directory)/FRAME.JPG", kind: .raster, byteCount: 1)
        let raw = ExportPreparedFile(path: "\(directory)/Frame.ARW", kind: .raw, byteCount: 1)
        let negative = ExportPreparedFile(path: file.path, kind: .raster, byteCount: -1)
        for invalid in [
            manifest(captures: []), manifest(captures: [capture, capture]),
            manifest(captures: [.init(id: id, files: [])]),
            manifest(captures: [.init(id: id, files: [file, alias])]),
            manifest(captures: [.init(id: id, files: [raw])]),
            manifest(captures: [.init(id: id, files: [negative])]),
            manifest(captures: [.init(id: id, files: Array(repeating: file, count: 17))]),
        ] {
            #expect(throws: ExportProtocolError.self) { try invalid.validate(against: descriptor) }
        }
    }

    @Test func resultAllowsOmittedCapturesButRequiresTheExactManifestIdentity() throws {
        let first = capture()
        let second = capture()
        let third = capture()
        let approved = manifest(captures: [first, second, third])
        let accepted = ExportCaptureResult(id: first.id, status: .accepted, outputIdentifier: "https://example.org/photo/123")
        let failed = ExportCaptureResult(id: second.id, status: .failed, message: "Permission denied")
        let partial = ExportJobResult(jobID: approved.jobID, extensionIdentifier: approved.extensionIdentifier, captures: [accepted, failed])
        try partial.validate(against: approved)
        #expect(!partial.captures.contains { $0.id == third.id })
        try ExportJobResult(jobID: approved.jobID, extensionIdentifier: approved.extensionIdentifier, captures: []).validate(against: approved)
        for invalid in [
            ExportJobResult(protocolVersion: 2, jobID: approved.jobID, extensionIdentifier: approved.extensionIdentifier, captures: []),
            ExportJobResult(jobID: UUID(), extensionIdentifier: approved.extensionIdentifier, captures: []),
            ExportJobResult(jobID: approved.jobID, extensionIdentifier: "foreign", captures: []),
            ExportJobResult(jobID: approved.jobID, extensionIdentifier: approved.extensionIdentifier, captures: [accepted, accepted]),
            ExportJobResult(jobID: approved.jobID, extensionIdentifier: approved.extensionIdentifier, captures: [.init(id: UUID(), status: .pending)]),
            ExportJobResult(jobID: approved.jobID, extensionIdentifier: approved.extensionIdentifier,
                            captures: [.init(id: first.id, status: .accepted, outputIdentifier: "malformed\0identifier")]),
        ] {
            #expect(throws: ExportProtocolError.self) { try invalid.validate(against: approved) }
        }
    }

    private func descriptor(version: Int = 1, identifier: String = "org.example.export", destinationKind: ExportDestinationKind? = nil,
                            acceptedKinds: [ExportFileKind] = [.raster], options: [ExportOptionDefinition] = []) -> ExportPluginDescriptor {
        ExportPluginDescriptor(protocolVersion: version, identifier: identifier, displayName: "Example",
                               destinationLabel: "Destination", destinationKind: destinationKind, acceptedFileKinds: acceptedKinds, options: options)
    }

    private func manifest(version: Int = 1, identifier: String = "org.example.export", destination: String = "Example destination",
                          options: [String: ExportOptionValue] = [:], captures: [ExportPreparedCapture]? = nil) -> ExportJobManifest {
        ExportJobManifest(protocolVersion: version, jobID: UUID(), extensionIdentifier: identifier,
                          destination: destination, options: options, captures: captures ?? [capture()])
    }

    private func capture() -> ExportPreparedCapture {
        let id = UUID()
        return ExportPreparedCapture(id: id, files: [.init(path: "files/\(id.uuidString)/Frame.jpg", kind: .raster, byteCount: 4_096)])
    }
}
