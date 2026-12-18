import AppKit
import ImageIO
import SwiftUI

extension ExportDestination {
    enum IconSource: Equatable {
        case bundle(String)
        case application(String)
        case website(URL)
    }

    var iconSource: IconSource? {
        switch target {
        case .editor(let app):
            return app.bundleIdentifier.map(IconSource.bundle)
        case .application(let path, _):
            return .application(path)
        case .plugin(let plugin) where plugin.descriptor.identifier == "org.framereview.transmit-sftp":
            return .bundle("com.panic.Transmit")
        case .website:
            // Never request an upload path, signed query or fragment to discover an icon.
            guard let website = try? websiteURL(),
                  let icon = URL(string: "/favicon.ico", relativeTo: website)?.absoluteURL else { return nil }
            return .website(icon)
        default:
            return nil
        }
    }
}

struct ExportDestinationIcon: View {
    let item: ExportDestination
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).renderingMode(.original).resizable().scaledToFit()
                    .overlay(alignment: .bottomTrailing) {
                        if item.movesOriginals {
                            Image(systemName: "arrow.forward.circle.fill").font(.system(size: 10))
                                .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                        }
                    }
            } else {
                Image(systemName: item.icon)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
        .task(id: item.iconSource) {
            image = nil
            switch item.iconSource {
            case .bundle(let identifier):
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
                    image = NSWorkspace.shared.icon(forFile: app.path)
                }
            case .application(let path):
                image = NSWorkspace.shared.icon(forFile: path)
            case .website(let url):
                if let icon = await ExportFavicon.image(at: url), !Task.isCancelled {
                    image = NSImage(cgImage: icon, size: .init(width: 20, height: 20))
                }
            case nil: break
            }
        }
    }
}

/// Fetch from the destination itself. The session has no cookies, credentials or disk cache.
enum ExportFavicon {
    private static let limit = 512 * 1024
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 5
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration, delegate: RedirectPolicy(), delegateQueue: nil)
    }()

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let original = task.originalRequest?.url, let url = request.url,
                  url.scheme == "https", url.host == original.host, url.port == original.port,
                  url.user == nil, url.password == nil else { return nil }
            return request
        }
    }

    @concurrent static func image(at url: URL) async -> CGImage? {
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= limit else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { return nil }
                data.append(byte)
            }
            return thumbnail(data)
        } catch { return nil }
    }

    static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= limit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["com.microsoft.ico", "public.png", "public.jpeg", "org.webmproject.webp", "com.compuserve.gif"].contains(type)
        else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 40]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
