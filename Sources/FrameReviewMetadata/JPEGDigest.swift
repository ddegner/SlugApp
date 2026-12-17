import CryptoKit
import Foundation

/// Adobe Extended XMP and legacy Photoshop IPTC resources specify MD5 on the wire.
enum JPEGDigest {
    static func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }
}
