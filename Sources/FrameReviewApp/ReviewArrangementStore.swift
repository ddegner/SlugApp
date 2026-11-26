import CryptoKit
import Foundation

actor ReviewArrangementStore {
    private let directory: URL

    init(support: URL) {
        directory = support.appending(path: "Review Arrangements", directoryHint: .isDirectory)
    }

    func load(for folderIdentity: String) throws -> ReviewArrangement? {
        let data: Data
        do {
            data = try Data(contentsOf: location(for: folderIdentity))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(ReviewArrangement.self, from: data)
    }

    func save(_ arrangement: ReviewArrangement, for folderIdentity: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(arrangement).write(to: location(for: folderIdentity), options: .atomic)
    }

    private func location(for folderIdentity: String) -> URL {
        let digest = SHA256.hash(data: Data(folderIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest).json")
    }
}
