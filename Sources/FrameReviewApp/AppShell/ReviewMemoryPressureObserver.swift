import Dispatch
import FrameReviewCore

final class ReviewMemoryPressureObserver {
    private let source: any DispatchSourceMemoryPressure

    init(media: MediaPipeline) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        self.source = source
        source.setEventHandler { [weak source] in
            guard let flags = source?.data else { return }
            let pressure: ReviewMemoryPressure = flags.contains(.critical) ? .critical : flags.contains(.warning) ? .warning : .normal
            Task { await media.handleMemoryPressure(pressure) }
        }
        source.resume()
    }

    deinit { source.cancel() }
}
