import Foundation
import FrameReviewCore

enum CopyPhotoDestination: String, Codable, CaseIterable {
    case sourceFolder = "Original folder"
    case sourceSubfolder = "Subfolder of original folder"
    case chosenFolder = "Choose a folder"
    case chooseEachTime = "Choose a folder each time"

    var usesFolderPicker: Bool {
        self == .chosenFolder || self == .chooseEachTime
    }
}

enum CopyPhotoComponents: String, Codable, CaseIterable {
    // Presets use the original raw values. Menus use title.
    case both = "Both files"
    case rawOnly = "RAW only"
    case developedOnly = "Developed Image only"
    case jpegOnly = "JPEG only"

    var title: String {
        switch self {
        case .both: "All"
        case .developedOnly: MetadataReadOrder.Source.developedImage.title
        case .jpegOnly: "\(MetadataReadOrder.Source.developedImage.title) (JPEG only)"
        case .rawOnly: MetadataReadOrder.Source.raw.title
        }
    }
}

enum CopyPhotoCompletion: String, Codable, CaseIterable {
    case none = "Stay in the current folder"
    case open = "Open in the Contact Sheet"
    case reveal = "Reveal in Finder"
}

enum CopyPhotoCollision: String, Codable, CaseIterable {
    case review = "Ask me to resolve conflicts"
    case skip = "Skip conflicting captures"
    case unique = "Choose unique names"
}

struct CopyPhotoOptions: Codable, Equatable {
    static let supportedMetadataNamingVariables: Set<String> = ["slug", "date", "original", "sequence", "todaysort"]

    var destination: CopyPhotoDestination = .chosenFolder
    var chosenFolderPath: String?
    var subfolderPattern = ""
    var filenamePattern = ""
    var slug = ""
    var sequenceStart = 1
    var sequenceDigits = 4
    var components: CopyPhotoComponents = .both
    var includeAudio = true
    var embedSavedXMP: Bool?
    var applyTemplate = false
    var captionTemplateID: UUID?
    var completion: CopyPhotoCompletion = .none
    var collision: CopyPhotoCollision = .review

    /// Only the settings exposed by Copy Photos may be restored from older presets.
    var copyOnly: Self {
        let current = !destination.usesFolderPicker
        let folder = destination == .sourceFolder ? "" : subfolderPattern
        return Self(
            destination: current ? .sourceSubfolder : destination,
            chosenFolderPath: destination == .chosenFolder ? chosenFolderPath : nil,
            subfolderPattern: folder.isEmpty ? "Edit" : folder,
            slug: slug, components: components, embedSavedXMP: false,
            completion: completion == .open ? .open : .none
        )
    }

    var includes: (PhotoCapture) -> Bool {
        let types = fileTypes
        return { capture in capture.files(matching: types).contains { $0.kind.isImage } }
    }

    var fileTypes: Set<ExportFileType> {
        var types: Set<ExportFileType> = [.xmp]
        if components == .both || components == .rawOnly { types.formUnion([.raw, .adjustment]) }
        if components != .rawOnly { types.insert(.jpeg) }
        if components == .both || components == .developedOnly { types.insert(.otherRaster) }
        if includeAudio { types.insert(.audio) }
        return types
    }

    func deliversJPEG(_ capture: PhotoCapture) -> Bool {
        guard let raster = capture.raster, MetadataEmbeddingFormat(image: raster) == .jpeg else { return false }
        return fileTypes.contains(.jpeg) && (!capture.isPair || !fileTypes.contains(.raw))
    }

    private var naming: TransferNaming {
        TransferNaming(slug: slug, sequenceStart: sequenceStart, sequenceDigits: sequenceDigits)
    }

    func destinationSubfolder(on date: Date, timeZone: TimeZone = .current) throws -> String? {
        guard destination != .sourceFolder else { return nil }
        let pattern = subfolderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern.isEmpty {
            if destination == .sourceSubfolder { throw TransferNamingError.missingSubfolder }
            return nil
        }
        return try naming.render(pattern, for: .folderOrPrefix, on: date, timeZone: timeZone)
    }

    func outputStem(original: String, on date: Date, offset: Int, timeZone: TimeZone = .current) throws -> String? {
        let pattern = filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return nil }
        return try naming.render(pattern, for: .filename(original: original, offset: offset), on: date, timeZone: timeZone)
    }

    func sequenceValue(at offset: Int) throws -> String {
        try naming.sequenceValue(at: offset)
    }
}

struct CopyPhotoPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var options: CopyPhotoOptions
}
