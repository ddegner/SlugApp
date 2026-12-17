import Foundation
import FrameReviewMetadata

extension CaptureTemplateDate {
    public init(_ capture: PhotoCapture) {
        let primary = capture.primary
        let primaryClock = PhotoLibrary.originalCaptureText(for: primary.url)
        let companion = capture.isPair ? capture.raster : nil
        self.init(cameraClock: primaryClock ?? companion.flatMap { PhotoLibrary.originalCaptureText(for: $0.url) },
                  birth: primary.created, modified: primary.modified, readsCompanion: primaryClock == nil && companion != nil)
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
