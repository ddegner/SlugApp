import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import CAdobeXMP
#endif

/// Adobe Extended XMP and legacy Photoshop IPTC resources specify MD5 on the wire.
enum JPEGDigest {
    static func md5(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        Data(Insecure.MD5.hash(data: data))
        #else
        var result = [UInt8](repeating: 0, count: 16)
        data.withUnsafeBytes {
            fr_adobe_iptc_digest($0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count), &result)
        }
        return Data(result)
        #endif
    }
}
