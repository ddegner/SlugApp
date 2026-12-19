import Foundation
import FrameReviewCore

extension ExportPluginRunner {
    static func discover(in directory: URL) throws -> ExportPluginDiscovery<ExportNativePackage> {
        try discover(in: directory) { bytes in
            let native = try JSONDecoder().decode(ExportNativePackage.self, from: bytes)
            try native.validate()
            return native
        }
    }
}
