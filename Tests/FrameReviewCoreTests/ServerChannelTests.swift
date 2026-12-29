import Foundation
import Synchronization
import Testing
@testable import FrameReviewCore

/// Hold the actual length-prefixed replies so ordering is independent of RTT.
private final class DelayedConnection: SlugConnection, Sendable {
    private let pipe = Pipe()
    private let greeting: RemoteReply
    init(version: String = SlugWire.version, build: Int = SlugWire.build) {
        greeting = .hello(RemoteHello(root: "test", name: "Photos", writable: true, version: version, build: build))
    }
    init(refusal: String) { greeting = .failure(refusal) }
    private let sent = Mutex([String]())
    var requests: [String] { sent.withLock { $0 } }

    func send(_ command: RemoteCommand) throws -> FileHandle {
        switch command {
        case .hello(let version, let build):
            #expect(version == SlugWire.version && build == SlugWire.build)
            try respond(greeting)
        case .fields: sent.withLock { $0.append("fields") }
        case .previews: sent.withLock { $0.append("previews") }
        case .download(_, _, _, let offset): sent.withLock { $0.append(String(offset)) }
        case .save: sent.withLock { $0.append("save") }
        default: throw RemoteError("Unexpected request")
        }
        return pipe.fileHandleForReading
    }

    func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while requests.count < count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(requests.count == count)
    }

    func respond(_ reply: RemoteReply) throws {
        try SlugWire.send(reply, to: pipe.fileHandleForWriting)
    }

    func close() { try? pipe.fileHandleForWriting.close() }
}

struct ServerChannelTests {
    @Test func allowsADifferentPatchAndBuild() async throws {
        let parts = SlugWire.version.split(separator: ".")
        let patch = "\(parts[0]).\(parts[1]).\(parts[2] == "0" ? 7 : 0)"
        let connection = DelayedConnection(version: patch, build: SlugWire.build + 9)
        let hello = try await ServerChannel().open(session: UUID()) { connection }
        #expect(hello.version == patch)
        #expect(hello.build == SlugWire.build + 9)
    }

    @Test(arguments: ["999.2.0", "0.20", ""])
    func refusesAMismatchedWorkerBeforeListing(version: String) async {
        let connection = DelayedConnection(version: version)
        await #expect(throws: RemoteError.self) {
            _ = try await ServerChannel().open(session: UUID()) { connection }
        }
        #expect(connection.requests.isEmpty)
    }

    @Test func preservesTheReasonForRefusalAndClosesTheChannel() async {
        let message = "The configured archive is unavailable."
        let connection = DelayedConnection(refusal: message)
        let channel = ServerChannel()
        do {
            _ = try await channel.open(session: UUID()) { connection }
            Issue.record("A refused worker opened a session.")
        } catch {
            #expect(error.localizedDescription == message)
        }
        #expect(await channel.session == nil)
        #expect(connection.requests.isEmpty)
    }

    @Test(arguments: [true, false])
    func previewsAndFieldsShareARoundTripAndSavesWait(fieldsFirst: Bool) async throws {
        let connection = DelayedConnection(), channel = ServerChannel(), session = UUID()
        defer { connection.close() }
        _ = try await channel.open(session: session) { connection }
        let fields = RemoteCommand.fields(ids: ["A"], order: MetadataReadOrder.default.wire)
        let preview = RemoteCommand.previews(ids: ["B"], size: 384)
        let first = Task { try await channel.send(fieldsFirst ? fields : preview, session: session) }
        try await connection.waitForRequests(1)
        let second = Task { try await channel.send(fieldsFirst ? preview : fields, session: session) }
        try await connection.waitForRequests(2)
        let order = fieldsFirst ? ["fields", "previews"] : ["previews", "fields"]
        #expect(connection.requests == order)
        first.cancel()
        let save = Task {
            try await channel.send(.save(job: UUID(), ids: ["A"], policy: .sidecar,
                                         patch: .init(rating: .set(4)), order: MetadataReadOrder.default.wire), session: session)
        }
        try connection.respond(.failure("First read refused"))
        await #expect(throws: SlugRefusal.self) { try await first.value }
        #expect(connection.requests == order)
        try connection.respond(fieldsFirst ? .previews(["B": Data([1])]) : .fields(["A": .init(tagged: true)]))
        switch try await second.value {
        case .previews(let images): #expect(fieldsFirst && images["B"] == Data([1]))
        case .fields(let values): #expect(!fieldsFirst && values["A"]?.tagged == true)
        default: Issue.record("The second read received the wrong reply.")
        }
        try await connection.waitForRequests(3)
        #expect(connection.requests == order + ["save"])
        try connection.respond(.ok)
        guard case .ok = try await save.value else {
            Issue.record("Missing save reply")
            return
        }
        await channel.close()
    }

    @Test func losingTheConnectionRetiresBothOutstandingReads() async throws {
        let connection = DelayedConnection(), channel = ServerChannel(), session = UUID()
        defer { connection.close() }
        _ = try await channel.open(session: session) { connection }
        let fields = Task { try await channel.send(.fields(ids: ["A"], order: []), session: session) }
        let preview = Task { try await channel.send(.previews(ids: ["B"], size: 512), session: session) }
        try await connection.waitForRequests(2)
        connection.close()
        await #expect(throws: (any Error).self) { try await fields.value }
        await #expect(throws: (any Error).self) { try await preview.value }
        #expect(await channel.session == nil)
    }

    @Test func cancelledDownloadPairDrainsBothRepliesBeforeASave() async throws {
        let channel = ServerChannel()
        let connection = DelayedConnection()
        let session = UUID()
        _ = try await channel.open(session: session) { connection }
        let requests = [0, SlugWire.chunk].map {
            RemoteCommand.download(id: "A", name: "A.raw", revision: "v1", offset: Int64($0))
        }
        let transfer = Task { try await channel.download(requests, session: session) }
        try await connection.waitForRequests(2)
        #expect(connection.requests == ["0", String(SlugWire.chunk)])
        transfer.cancel()
        let save = Task {
            try await channel.send(.save(job: UUID(), ids: ["B"], policy: .sidecar, patch: .init(), order: []), session: session)
        }
        try connection.respond(.failure("Source changed"))
        try await Task.sleep(for: .milliseconds(10))
        #expect(connection.requests.count == 2)
        try connection.respond(.chunk(Data([1]), end: true))
        await #expect(throws: SlugRefusal.self) { try await transfer.value }
        try await connection.waitForRequests(3)
        try connection.respond(.ok)
        guard case .ok = try await save.value else { Issue.record("Wrong reply after cancelled transfer"); return }
        await channel.close()
    }
}
