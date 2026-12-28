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

    func restore(_ arrangement: ReviewArrangement?, replacing expected: ReviewArrangement?, for folder: String,
                 includingArrivals observed: ReviewArrangement? = nil) throws -> ReviewArrangement? {
        let current = try load(for: folder)
        // A folder check can append new photos while a move is in history. Only
        // accept that suffix when the open tab also saw the exact saved order.
        if current?.historyOrder != expected?.historyOrder {
            guard let current, let expected, current == observed,
                  current.historyOrder.starts(with: expected.historyOrder) else { throw CocoaError(.fileWriteFileExists) }
        }
        let replacement = arrangement?.rebindingHistoryIdentities(from: current, appendingAfter: expected)
        if let replacement {
            try save(replacement, for: folder)
        } else if current != nil {
            try FileManager.default.removeItem(at: location(for: folder))
        }
        guard try load(for: folder) == replacement else { throw CocoaError(.fileWriteUnknown) }
        return replacement
    }

    private func location(for folderIdentity: String) -> URL {
        let digest = SHA256.hash(data: Data(folderIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest).json")
    }
}
