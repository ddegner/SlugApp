import Foundation
import JavaScriptCore

/// The interpreter runs only bundled scripts. No network or file APIs are exposed to it.
final class OvertureParquetReader {
    private let context: JSContext

    init() throws {
        guard let context = JSContext() else { throw OvertureCityPack.Issue.format }
        self.context = context
        // JavaScriptCore provides typed arrays, but no browser TextDecoder.
        let decode: @convention(block) (JSValue) -> String = { value in
            guard let bytes = Self.bytes(of: value) else { return "" }
            return String(decoding: bytes, as: UTF8.self)
        }
        context.setObject(decode, forKeyedSubscript: "decodeUTF8" as NSString)
        context.evaluateScript("class TextDecoder { decode(bytes) { return decodeUTF8(bytes) } }")
        for name in ["Parquet", "Overture"] {
            guard let url = Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "Resources") else {
                throw OvertureCityPack.Issue.format
            }
            context.evaluateScript(try String(contentsOf: url, encoding: .utf8), withSourceURL: url)
            guard context.exception == nil else { throw OvertureCityPack.Issue.format }
        }
    }

    struct Chunk: Sendable {
        let file: URL
        let group: Int
        let range: Range<Int>
    }

    func candidates(in file: URL, footer: Data, country: String) throws -> [Chunk] {
        try chunks(in: file, from: call("candidates", [buffer(footer), country]))
    }

    func cities(in chunk: Chunk, data: Data) throws -> [Chunk] {
        try chunks(in: chunk.file, from: call("cities", [chunk.group, buffer(data)]))
    }

    func insertBoundaries(in chunk: Chunk, data: Data, into writer: CityPackWriter) throws {
        var failure: Error?
        let insert: @convention(block) (String, String, [Double], JSValue) -> Bool = { feature, name, bounds, polygon in
            do {
                guard let bytes = Self.bytes(of: polygon) else { throw OvertureCityPack.Issue.format }
                try writer.insert(feature: feature, name: name, bounds: bounds, polygon: bytes)
                return true
            } catch {
                failure = error
                return false
            }
        }
        _ = try call("boundaries", [chunk.group, buffer(data), insert])
        if let failure { throw failure }
    }

    private func chunks(in file: URL, from result: JSValue) throws -> [Chunk] {
        guard let ranges = result.toArray() as? [[Int]] else { throw OvertureCityPack.Issue.format }
        return try ranges.map { values in
            guard values.count == 3, values[1] >= 4, values[2] > values[1], values[2] - values[1] <= 128 * 1_024 * 1_024 else {
                throw OvertureCityPack.Issue.format
            }
            return Chunk(file: file, group: values[0], range: values[1]..<values[2])
        }
    }

    private func call(_ name: String, _ arguments: [Any]) throws -> JSValue {
        try Task.checkCancellation()
        guard let value = context.objectForKeyedSubscript(name)?.call(withArguments: arguments),
              context.exception == nil else { throw OvertureCityPack.Issue.format }
        return value
    }

    private func buffer(_ data: Data) throws -> JSValue {
        let ctx = context.jsGlobalContextRef
        guard let array = JSObjectMakeTypedArray(ctx, kJSTypedArrayTypeUint8Array, data.count, nil),
              let destination = JSObjectGetTypedArrayBytesPtr(ctx, array, nil) else { throw OvertureCityPack.Issue.format }
        data.copyBytes(to: destination.assumingMemoryBound(to: UInt8.self), count: data.count)
        return JSValue(jsValueRef: array, in: context)
    }

    // A view can point into the middle of a page. Consume it before calling back into JavaScript.
    private static func bytes(of value: JSValue) -> UnsafeRawBufferPointer? {
        let ctx = value.context.jsGlobalContextRef, array = value.jsValueRef
        let offset = JSObjectGetTypedArrayByteOffset(ctx, array, nil)
        let count = JSObjectGetTypedArrayByteLength(ctx, array, nil)
        guard let buffer = JSObjectGetTypedArrayBuffer(ctx, array, nil),
              let base = JSObjectGetArrayBufferBytesPtr(ctx, buffer, nil) else { return nil }
        return UnsafeRawBufferPointer(start: base.advanced(by: offset), count: count)
    }
}
