import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

struct ReviewPreferences: Codable, Equatable {
    static let thumbnailSizeRange: ClosedRange<Double> = 36...442

    var autoAdvance = true
    var thumbnailSize: Double = 174
    var showInspector = false
    var preferPairedJPEG = true
    private var lightTableLayout: String?

    var lightTableOrientation: LightTableOrientation {
        get { lightTableLayout.flatMap(LightTableOrientation.init(rawValue:)) ?? .rows }
        set { lightTableLayout = newValue.rawValue }
    }

    private var reopenLastFolder: Bool?

    var reopensLastFolderOnLaunch: Bool {
        get { reopenLastFolder == true }
        set { reopenLastFolder = newValue }
    }

    private var opensIngestOnMount: Bool?

    var opensIngestForMemoryCards: Bool {
        get { opensIngestOnMount == true }
        set { opensIngestOnMount = newValue }
    }
    private var automaticLocationLookup: Bool?

    var automaticLocationLookupEnabled: Bool {
        get { automaticLocationLookup ?? true }
        set { automaticLocationLookup = newValue }
    }

    var inspectorLayout: InspectorLayout?
    var metadataLayouts: [MetadataLocation: MetadataTemplateLayout]?
    var metadataDisclosures: [MetadataLocation: Set<ReviewWindow>]?
    var extendedMetadataWindows: Set<ReviewWindow>?
    var metadataPasteFields: Set<InspectorField>?
    private var metadataReadPreference: String?
    private var metadataWritePreference: String?

    var metadataReadOrder: MetadataReadOrder {
        get { metadataReadPreference.flatMap(MetadataReadOrder.init(rawValue:)) ?? .default }
        set { metadataReadPreference = newValue.rawValue }
    }

    var metadataWriteMode: MetadataWritePolicy {
        get { metadataWritePreference.flatMap(MetadataWritePolicy.init(rawValue:)) ?? .default }
        set { metadataWritePreference = newValue.rawValue }
    }

    var embedInDevelopedImages: Bool {
        get { metadataWriteMode.embedsDevelopedImage }
        set { setDestinations(developed: newValue, raw: embedInRAWs, sidecar: writeXMPSidecars) }
    }

    var embedInRAWs: Bool {
        get { metadataWriteMode.embedsRAW }
        set { setDestinations(developed: embedInDevelopedImages, raw: newValue, sidecar: writeXMPSidecars) }
    }

    var writeXMPSidecars: Bool {
        get { metadataWriteMode.writesSidecar }
        set { setDestinations(developed: embedInDevelopedImages, raw: embedInRAWs, sidecar: newValue) }
    }

    private mutating func setDestinations(developed: Bool, raw: Bool, sidecar: Bool) {
        guard developed || raw || sidecar else { return }
        metadataWriteMode = MetadataWritePolicy(embedsDevelopedImage: developed, embedsRAW: raw, writesSidecar: sidecar)
    }

    func canToggleDestination(_ key: WritableKeyPath<Self, Bool>) -> Bool {
        var proposed = self
        proposed[keyPath: key].toggle()
        return proposed.metadataWriteMode != metadataWriteMode
    }

    struct MetadataWarning {
        let message: String
        var suggestedOrder: MetadataReadOrder?
    }

    var metadataWarning: MetadataWarning? {
        let policy = metadataWriteMode
        if let conflict = metadataReadOrder.possibleConflict(savingTo: policy) {
            let message = conflict.read == .sidecar && policy == .jpeg
                ? "If \(conflict.read.title) says Untagged, Slug will still show Untagged after you tag the \(conflict.saved.title) file."
                : "An existing value in \(conflict.read.title) can hide changes saved to \(conflict.saved.title)."
            return MetadataWarning(message: message, suggestedOrder: metadataReadOrder.readingDestinationsFirst(policy))
        }
        let excluded: MetadataReadOrder.Source
        switch policy {
        case .jpeg: excluded = .raw
        case .raw: excluded = .developedImage
        default: return nil
        }
        return MetadataWarning(message: "Photos with only \(excluded.title) files have nowhere to save changes. Select \(MetadataReadOrder.Source.sidecar.title) to include them.")
    }
}
