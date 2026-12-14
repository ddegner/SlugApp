import AppKit
import CryptoKit
import SwiftUI

enum ExportDraftStatus: String, Codable, Sendable {
    case requested, saved, unconfirmed
}

extension ExportJobRecord {
    var finishedLinks: [String] {
        guard runnerReturned, !stoppedBeforeLaunch, cooperativeStopRequested != true, interruptedOnQuit != true,
              message == nil, runnerIssue == nil, failed == 0, pending == 0, accepted > 0 else { return [] }
        return shareURLs ?? shareURL.map { [$0] } ?? []
    }

    var finishedLink: String? {
        let links = finishedLinks
        return links.count == 1 ? links[0] : nil
    }

    var deliveryFolder: String {
        values?["folder"] ?? manifest.destination
    }
}

/// User-initiated action only. No plugin-supplied recipient, command, or draft text.
struct ExportEmailRequest: Encodable, Sendable {
    let requestID: String
    let recipient: String
    let subject: String
    let body: String
    let link: String

    init?(jobID: UUID, recipient: String, subject: String, body: String, link: String) {
        let address = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.wholeMatch(of: /[^\s<>,;@]+@[^\s<>,;@]+\.[^\s<>,;@]+/) != nil,
              address.utf8.count <= 254, !title.isEmpty, title.utf8.count <= 512,
              !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              URL(string: link, encodingInvalidCharacters: false)?.scheme?.lowercased() == "https",
              body.split(whereSeparator: \.isNewline).contains(Substring(link)),
              let fields = try? JSONEncoder().encode([address, title, body, link]), fields.count <= 3800 else { return nil }
        let hash = SHA256.hash(data: fields).map { String(format: "%02x", $0) }.joined()
        self.requestID = "frame-review.\(jobID.uuidString).\(hash)"
        self.recipient = address
        self.subject = title
        self.body = body
        self.link = link
    }

    static var helper: URL? {
        guard let folder = FileManager.default.urls(for: .applicationScriptsDirectory, in: .userDomainMask).first else { return nil }
        let path = folder.appending(path: "Frame Review Drafts/draft")
        guard FileManager.default.isExecutableFile(atPath: path.path),
              (try? path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              path.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().appending(path: "Frame Review Drafts/draft").path else { return nil }
        return path
    }

    @concurrent func save(using helper: URL? = Self.helper) async throws {
        guard let helper else { throw CocoaError(.fileNoSuchFile) }
        let task = try NSUserUnixTask(url: helper)
        let input = Pipe(), output = Pipe()
        task.standardInput = input.fileHandleForReading
        task.standardOutput = output.fileHandleForWriting
        let payload = try JSONEncoder().encode(self)
        guard payload.count <= 4096 else { throw CocoaError(.fileWriteUnknown) }
        try input.fileHandleForWriting.write(contentsOf: payload)
        try input.fileHandleForWriting.close()
        defer { withExtendedLifetime(task) {} }
        try await task.execute(withArguments: [])
        try? output.fileHandleForWriting.close()
        let proof = try output.fileHandleForReading.read(upToCount: 256)
        guard proof == Data("DRAFT_SAVED \(requestID)\n".utf8) else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct ExportEmailSheet: View {
    let workflow: ExportWorkflow
    let record: ExportJobRecord
    let link: String
    @State private var recipient = ""
    @State private var subject: String
    @State private var text: String
    @State private var saving = false
    @State private var issue: String?
    @FocusState private var focus: Bool
    @Environment(\.dismiss) private var dismiss

    init(workflow: ExportWorkflow, record: ExportJobRecord, link: String) {
        self.workflow = workflow
        self.record = record
        self.link = link
        let folder = record.deliveryFolder.split(separator: "/").last.map(String.init) ?? "Photos"
        _subject = State(initialValue: "Photos from \(folder)")
        _text = State(initialValue: "Hi,\n\nYou can view and download the photos here.\n\n\(link)\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Draft Email").font(.headline)
            Group {
                TextField("To", text: $recipient).focused($focus)
                TextField("Subject", text: $subject)
                TextEditor(text: $text).font(.body).frame(height: 170)
                    .border(Color.secondary.opacity(0.3))
            }
            .disabled(saving || issue != nil)
            if let issue { Text(issue).foregroundStyle(.orange) }
            else if !text.split(whereSeparator: \.isNewline).contains(Substring(link)) {
                Text("Keep the folder link on a line of its own.").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(issue == nil ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(saving)
                if issue == nil {
                    Button(saving ? "Saving…" : "Save to iCloud Drafts") {
                        guard !saving, let request else { return }
                        saving = true
                        Task {
                            do {
                                workflow.upsert(try await workflow.store.updateDraft(record.id, link: link, status: .requested))
                                do {
                                    try await request.save()
                                } catch {
                                    workflow.upsert(try await workflow.store.updateDraft(record.id, link: link, status: .unconfirmed))
                                    throw error
                                }
                                workflow.upsert(try await workflow.store.updateDraft(record.id, link: link, status: .saved))
                                dismiss()
                            } catch {
                                issue = "Draft unconfirmed. Check iCloud Drafts before creating another message."
                                saving = false
                            }
                        }
                    }
                    .disabled(request == nil || saving)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 440)
        .padding(20)
        .interactiveDismissDisabled(saving)
        .onAppear { focus = true }
    }

    private var request: ExportEmailRequest? {
        ExportEmailRequest(jobID: record.id, recipient: recipient, subject: subject, body: text, link: link)
    }
}
