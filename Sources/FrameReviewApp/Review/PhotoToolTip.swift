import Foundation
import FrameReviewCore
import SwiftUI

/// A snapshot of the files behind one thumbnail. A future save destination
/// belongs in a note and cannot contribute to the file count or size.
struct PhotoToolTip: Equatable {
    struct File: Equatable {
        let name: String
        let size: String
    }

    struct Note: Equatable {
        enum Kind: String { case protection = "shield", restriction = "lock", problem = "exclamationmark.triangle", sidecar = "doc" }
        let kind: Kind
        let title: String
        var detail: String?
        var destination: String?

        var text: String { [title, detail, destination].compactMap { $0 }.joined(separator: "\n") }
    }

    let images: String
    let companions: String
    let total: String
    let files: [File]
    let folder: String?
    let notes: [Note]

    var sizeSummary: String { files.count > 1 ? "\(files.count) files · \(total)" : total }

    var accessibilityLabel: String {
        var lines = ["\(images)\(companions) · \(sizeSummary)"]
        lines += files.map { files.count > 1 ? "\($0.name) · \($0.size)" : $0.name }
        if let folder { lines.append(folder) }
        return (lines + notes.map(\.text)).joined(separator: "\n")
    }

    init(capture: PhotoCapture, canWrite: Bool, folderRoot: URL? = nil,
         thumbnailUnavailable: Bool = false, warning: String? = nil) {
        let members = capture.files.sorted { $0.kind.displayOrder < $1.kind.displayOrder }
        images = members.filter(\.kind.isImage).map(\.photoFormat).joined(separator: " + ")
        companions = members.filter { !$0.kind.isImage }.map { " + " + $0.photoFormat }.joined()
        func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file, spellsOutZero: false)) }
        total = size(capture.totalBytes)
        files = members.map { File(name: $0.url.lastPathComponent, size: size($0.bytes)) }
        folder = folderRoot.map { root in
            let prefix = root.deletingLastPathComponent().path
            let path = capture.directory.path
            return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count + 1)) : path
        }

        var notes = [Note]()
        for file in members {
            let role = file.kind == .xmp ? "XMP Sidecar" : file.photoFormat
            switch file.writeRestriction {
            case .locked:
                notes.append(Note(kind: .restriction, title: "\(role) locked",
                                  detail: "Unlock the .\(file.url.pathExtension) file to save changes to it."))
            case .readOnly: notes.append(Note(kind: .restriction, title: "\(role) is read-only"))
            case .appendOnly: notes.append(Note(kind: .restriction, title: "\(role) is append-only"))
            case nil: break
            }
        }
        if !canWrite { notes.append(Note(kind: .restriction, title: "Slug: has read-only access to this folder.")) }
        if capture.hasAmbiguousCompanions {
            notes.append(Note(kind: .problem, title: "Metadata editing is blocked until the companion files are matched."))
        }
        if let warning { notes.append(Note(kind: .problem, title: warning)) }
        if thumbnailUnavailable { notes.append(Note(kind: .problem, title: "Thumbnail unavailable")) }

        if let reason = capture.imageSidecarReason {
            let protected = reason == .contentCredentials
            var note = Note(kind: protected ? .protection : .sidecar,
                            title: protected ? "Protected by Content Credentials" : "Edits use an XMP Sidecar")
            if let sidecar = capture.reviewSidecar {
                if members.contains(where: { $0.kind == .xmp }) {
                    if protected { note.detail = "Edits go to the XMP Sidecar." }
                } else {
                    let action = canWrite ? "First save creates an XMP Sidecar" : "Edits require a new XMP Sidecar"
                    if protected { note.detail = action } else { note = Note(kind: .sidecar, title: action) }
                    note.destination = sidecar.lastPathComponent
                }
            }
            notes.append(note)
        }
        self.notes = notes
    }
}

extension Workspace {
    /// Use the folder scan and current diagnostics without opening the files.
    func photoToolTip(for capture: PhotoCapture, in tab: ReviewTab?, thumbnailUnavailable: Bool = false) -> PhotoToolTip {
        let photo = tab?.byID[capture.id] ?? capture
        return PhotoToolTip(capture: photo, canWrite: tab?.canWrite ?? true,
                            folderRoot: tab?.includesSubfolders == true ? tab?.lease.url : nil,
                            thumbnailUnavailable: thumbnailUnavailable,
                            warning: MetadataSavePresentation(workspace: self, capture: photo, draft: nil).warning)
    }
}

private extension PhotoFile.Kind {
    var displayOrder: Int {
        switch self {
        case .raw: 0
        case .raster: 1
        case .xmp: 2
        case .adjustment: 3
        case .audio: 4
        }
    }
}

private extension PhotoFile {
    var photoFormat: String {
        switch kind {
        case .raw: "RAW"
        case .raster: MetadataEmbeddingFormat(image: self)?.rawValue ?? url.pathExtension.uppercased()
        case .xmp, .adjustment, .audio: url.pathExtension.uppercased()
        }
    }
}

struct PhotoToolTipView: View {
    let info: PhotoToolTip
    var width: CGFloat = 416
    private let secondaryInk = Color.primary.opacity(0.76)

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                let companions = Text(verbatim: info.companions).foregroundStyle(secondaryInk)
                Text("\(info.images)\(companions)").fontWeight(.semibold)
                Spacer(minLength: 0)
                Text(verbatim: info.sizeSummary).monospacedDigit().foregroundStyle(secondaryInk)
                    .fixedSize(horizontal: true, vertical: false)
            }
            ForEach(info.files, id: \.name) { file in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    filename(file.name)
                    if info.files.count > 1 {
                        Spacer(minLength: 0)
                        Text(verbatim: file.size).monospacedDigit().foregroundStyle(secondaryInk)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            if let folder = info.folder { Text(verbatim: folder).foregroundStyle(secondaryInk) }
            if !info.notes.isEmpty {
                Divider().padding(.vertical, 3)
                ForEach(info.notes.indices, id: \.self) { index in
                    let note = info.notes[index]
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: note.kind.rawValue)
                            .foregroundStyle(note.kind == .protection || note.kind == .sidecar ? Color.blue : .orange)
                            .saturation(note.kind == .protection ? 0.45 : 1)
                            .frame(width: 16).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: note.title).fontWeight(.semibold)
                            if let detail = note.detail { Text(verbatim: detail) }
                            if let destination = note.destination { filename(destination) }
                        }
                    }
                }
            }
        }
        .font(.system(size: 13))
        .lineLimit(nil)
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
        .frame(width: width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
    }

    private func filename(_ name: String) -> Text {
        let leaf = name as NSString
        var stem = leaf.deletingPathExtension
        if leaf.pathExtension.lowercased() == "xmp",
           PhotoFile.Kind.from(extension: (stem as NSString).pathExtension) == .raster {
            stem = (stem as NSString).deletingPathExtension
        }
        let suffix = Text(verbatim: String(name.dropFirst(stem.count))).fontWeight(.semibold)
        return Text("\(stem)\(suffix)")
    }
}
