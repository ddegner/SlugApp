import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
enum BenchmarkError:Error {case fixtureEncoding}
private func makeJPEG(_ variant: Int) throws -> Data {
    let width = 1_800
    let height = 1_200
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let canvas = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { throw BenchmarkError.fixtureEncoding }
    for row in 0..<12 {
        for column in 0..<18 {
            let red = CGFloat((column * 11 + row * 7 + variant * 13 + variant / 255 * 31) % 255) / 255
            let green = CGFloat((column * 17 + row * 13 + variant * 9) % 255) / 255
            let blue = CGFloat((column * 7 + row * 23 + variant * 11) % 255) / 255
            canvas.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            canvas.fill(CGRect(x: column * 100, y: row * 100, width: 100, height: 100))
        }
    }
    let bytes = NSMutableData()
    guard let image = canvas.makeImage(),
          let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw BenchmarkError.fixtureEncoding }
    CGImageDestinationAddImage(
        encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary
    )
    guard CGImageDestinationFinalize(encoder) else { throw BenchmarkError.fixtureEncoding }
    return bytes as Data
}


@main struct FixtureGenerator {
    static func main() throws {
        let args = CommandLine.arguments
        let folder = URL(filePath: args[1])
        let count = Int(args[2])!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unique = args.dropFirst(3).contains("--unique")
        let variants = try unique ? [] : (0..<128).map(makeJPEG)
        for number in 1...count {
            let data = try unique ? makeJPEG(number) : variants[number % variants.count]
            try data.write(to: folder.appending(path: String(format: "Frame_%06d.jpg", number)), options: .withoutOverwriting)
        }
        print("Generated \(count) JPEGs with \(unique ? count : variants.count) variants")
    }
}
