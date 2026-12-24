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
        set {
            guard newValue || embedInRAWs || writeXMPSidecars else { return }
            metadataWriteMode = MetadataWritePolicy(embedsDevelopedImage: newValue, embedsRAW: embedInRAWs, writesSidecar: writeXMPSidecars)
        }
    }

    var embedInRAWs: Bool {
        get { metadataWriteMode.embedsRAW }
        set {
            guard newValue || embedInDevelopedImages || writeXMPSidecars else { return }
            metadataWriteMode = MetadataWritePolicy(embedsDevelopedImage: embedInDevelopedImages, embedsRAW: newValue, writesSidecar: writeXMPSidecars)
        }
    }

    var writeXMPSidecars: Bool {
        get { metadataWriteMode.writesSidecar }
        set {
            guard newValue || embedInDevelopedImages || embedInRAWs else { return }
            metadataWriteMode = MetadataWritePolicy(embedsDevelopedImage: embedInDevelopedImages, embedsRAW: embedInRAWs, writesSidecar: newValue)
        }
    }
}
