import Foundation
import FrameReviewMetadata
import SlugWire

extension CaptureTemplateDate {
    public init(_ capture: PhotoCapture, facts: RemoteTemplateFacts) {
        self.init(cameraClock: facts.camera.flatMap { PhotoLibrary.originalCaptureText(for: $0) },
                  birth: capture.primary.created, modified: capture.primary.modified, readsCompanion: facts.usedCompanion)
    }

    public init(_ capture: PhotoCapture, fileDatesFrom original: PhotoFile? = nil) {
        let primary = capture.primary
        let primaryClock = PhotoLibrary.originalCaptureText(for: primary.url)
        let companion = capture.isPair ? capture.raster : nil
        let dates = original ?? primary
        self.init(cameraClock: primaryClock ?? companion.flatMap { PhotoLibrary.originalCaptureText(for: $0.url) },
                  birth: dates.created, modified: dates.modified, readsCompanion: primaryClock == nil && companion != nil)
    }
}

extension XMPPatch {
    public mutating func prepareCaptureTemplate(
        filenameBase: String, date: CaptureTemplateDate?, on instant: Date, timeZone: TimeZone,
        locale: Locale, calendar: Calendar, place: CaptureGPSReport?,
        gps: [IPTCField: XMPChange<IPTCValue>], preservedFields: Set<IPTCField>
    ) {
        prepareTemplateValues(filenameBase: filenameBase, date: date, on: instant, timeZone: timeZone,
                              locale: locale, calendar: calendar, place: place?.templatePlace,
                              gps: gps, preservedFields: preservedFields)
    }
}
