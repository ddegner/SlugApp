import CryptoKit
import Foundation

actor ReviewArrangementStore {
    private let directory: URL
    private var savedHere = [String: SHA256.Digest]()

    init(support: URL) {
        directory = support.appending(path: "Review Arrangements", directoryHint: .isDirectory)
    }

    func load(for folderIdentity: String) throws -> ReviewArrangement? {
        try read(folderIdentity)?.arrangement
    }

    private func read(_ folder: String) throws -> (arrangement: ReviewArrangement, data: Data)? {
        let data: Data
        do {
            data = try Data(contentsOf: location(for: folder))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        return (try JSONDecoder().decode(ReviewArrangement.self, from: data), data)
    }

    func save(_ arrangement: ReviewArrangement, for folderIdentity: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(arrangement)
        try data.write(to: location(for: folderIdentity), options: .atomic)
        savedHere[folderIdentity] = SHA256.hash(data: data)
    }

    func restore(_ arrangement: ReviewArrangement?, replacing expected: ReviewArrangement?, for folder: String,
                 includingArrivals observed: ReviewArrangement? = nil) throws -> ReviewArrangement? {
        let saved = try read(folder)
        let current = saved?.arrangement
        // Keep arrivals that this session verified, even if the tab has closed.
        if current?.historyOrder != expected?.historyOrder {
            guard let current, let expected, let saved,
                  current == observed || savedHere[folder] == SHA256.hash(data: saved.data),
                  current.historyOrder.starts(with: expected.historyOrder) else { throw CocoaError(.fileWriteFileExists) }
        }
        let replacement = arrangement?.rebindingHistoryIdentities(from: current, appendingAfter: expected)
        if let replacement {
            try save(replacement, for: folder)
        } else if current != nil {
            try FileManager.default.removeItem(at: location(for: folder))
            savedHere[folder] = nil
        }
        guard try load(for: folder) == replacement else { throw CocoaError(.fileWriteUnknown) }
        return replacement
    }

    private func location(for folderIdentity: String) -> URL {
        let digest = SHA256.hash(data: Data(folderIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest).json")
    }
}
