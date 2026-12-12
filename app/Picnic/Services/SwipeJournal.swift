import CryptoKit
import Foundation

/// Append-only record of every swipe, so a sort can never be lost.
///
/// Why: sort state lives only in SwiftData, whose every save is `try?` and
/// whose container used to fatalError when the store would not open. This
/// journal is a plain JSONL file written (and fsynced) BEFORE SortStore
/// touches SwiftData, mirrored line-for-line to the server's swipes.jsonl,
/// and replayed into an empty store on launch. It is never truncated or
/// rewritten; the server upload only advances a byte offset in a sidecar file.
@MainActor
final class SwipeJournal {
    struct Event: Codable, Equatable {
        struct Asset: Codable, Equatable {
            let creationDate: String?
            let pixelWidth: Int
            let pixelHeight: Int
            let mediaType: Int
        }
        let eventId: String
        /// PHAsset localIdentifier, remote "gphotos:<album>:<key>" id, or "month:<key>".
        let itemId: String
        let monthKey: String
        /// A SortState raw value, or "sorted"/"unsorted" for `month:` items.
        let state: String
        let at: String
        let asset: Asset?
    }

    /// Last event per item, the shape both the local file and GET /swipes/latest yield.
    struct Latest: Codable, Equatable {
        let state: String
        let monthKey: String
        let at: String
    }

    static let monthItemPrefix = "month:"
    static let batchSize = 500
    static let failureBackoff: TimeInterval = 60

    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeJournal.jsonl")
    }

    nonisolated static func ackURL(for url: URL) -> URL {
        url.appendingPathExtension("ack")
    }

    /// `--reset-sort-state` (UI tests): without this the local restore would
    /// re-add the marks the reset just deleted.
    nonisolated static func deleteFiles(at url: URL = defaultURL) {
        for file in [url, ackURL(for: url)] {
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do { try FileManager.default.removeItem(at: file) } catch {
                print("SwipeJournal: could not delete \(file.path): \(error)")
            }
        }
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func isoString(_ date: Date) -> String { isoFormatter.string(from: date) }
    static func date(fromISO s: String) -> Date? { isoFormatter.date(from: s) }

    let url: URL
    private let ackURL: URL
    private let upload: ([Event]) async throws -> Void
    private let now: () -> Date
    /// Seconds to wait after an append before draining; nil = never schedule (tests drive `drain` by hand).
    private let drainDelay: TimeInterval?
    /// Events whose file append failed; retried before the next append is written.
    private var unwritten: [Event] = []
    private var draining = false
    private var rerunRequested = false
    private var retryAfter: Date?
    private var drainTask: Task<Void, Never>?

    init(
        url: URL = SwipeJournal.defaultURL,
        upload: @escaping ([Event]) async throws -> Void = SwipeJournal.post,
        drainDelay: TimeInterval? = 2,
        now: @escaping () -> Date = Date.init
    ) {
        self.url = url
        self.ackURL = Self.ackURL(for: url)
        self.upload = upload
        self.drainDelay = drainDelay
        self.now = now
    }

    // MARK: Append

    /// Durable on return (fsynced) unless the write failed, in which case the
    /// event stays in memory, loudly, and is retried on the next append.
    func append(itemId: String, monthKey: String, state: String, asset: Event.Asset? = nil) {
        unwritten.append(Event(
            eventId: UUID().uuidString, itemId: itemId, monthKey: monthKey, state: state,
            at: Self.isoString(now()), asset: asset))
        flushUnwritten()
        scheduleDrain()
    }

    /// One-time backfill of pre-journal history, one fsynced file write. eventIds are
    /// derived from the item id (hashed: remote ids can exceed the server's 64-char cap),
    /// so a repeated backfill dedupes on the server.
    func appendBackfill(_ items: [(itemId: String, monthKey: String, state: String, at: Date)]) {
        let events = items.map { item in
            let digest = SHA256.hash(data: Data(item.itemId.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            return Event(eventId: "backfill-" + digest, itemId: item.itemId, monthKey: item.monthKey,
                         state: item.state, at: Self.isoString(item.at), asset: nil)
        }
        unwritten.append(contentsOf: events)
        flushUnwritten()
        scheduleDrain()
    }

    private func flushUnwritten() {
        guard !unwritten.isEmpty else { return }
        do { try write(unwritten) } catch {
            print("SwipeJournal: APPEND FAILED, \(unwritten.count) event(s) held in memory and retried on next append: \(error)")
            return
        }
        unwritten.removeAll()
    }

    private func write(_ events: [Event]) throws {
        let encoder = JSONEncoder()
        var line = Data()
        for event in events {
            line.append(try encoder.encode(event))
            line.append(0x0A)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path), !fm.createFile(atPath: url.path, contents: nil) {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > 0 {
            // A torn final line (kill mid-write) must not swallow this event too.
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([0x0A]) { line.insert(0x0A, at: 0) }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: line)
        try handle.synchronize()
    }

    // MARK: Read

    /// Every complete, parsable line, then events not yet on disk. A torn
    /// final line or an unparsable one is reported and skipped, never fatal.
    func events() -> [Event] {
        var out: [Event] = []
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
                for (i, line) in lines.enumerated() where !line.isEmpty {
                    guard i < lines.count - 1 else {
                        print("SwipeJournal: ignoring torn final line (\(line.count) bytes)")
                        continue
                    }
                    if let event = Self.decode(Data(line)) { out.append(event) }
                }
            } catch {
                print("SwipeJournal: cannot read \(url.path): \(error)")
            }
        }
        return out + unwritten
    }

    private static func decode(_ line: Data) -> Event? {
        do { return try JSONDecoder().decode(Event.self, from: line) } catch {
            print("SwipeJournal: skipping unparsable line: \(error)")
            return nil
        }
    }

    /// Latest state per item; later `at` wins, ties go to the later line.
    func latestStates() -> [String: Latest] {
        var out: [String: Latest] = [:]
        for e in events() {
            if let cur = out[e.itemId], cur.at > e.at { continue }
            out[e.itemId] = Latest(state: e.state, monthKey: e.monthKey, at: e.at)
        }
        return out
    }

    // MARK: Upload

    private func ackedOffset() -> UInt64 {
        guard FileManager.default.fileExists(atPath: ackURL.path) else { return 0 }
        do {
            let text = try String(contentsOf: ackURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let offset = UInt64(text) else { throw CocoaError(.fileReadCorruptFile) }
            return offset
        } catch {
            // Re-sending from 0 is safe (the server dedupes by eventId); guessing a later offset is not.
            print("SwipeJournal: unreadable ack file, resending from the start: \(error)")
            return 0
        }
    }

    private func scheduleDrain() {
        guard let delay = drainDelay else { return }
        drainTask?.cancel()
        drainTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            await self?.drain()
        }
    }

    /// Single-flight: a call mid-drain schedules exactly one rerun. Never throws;
    /// a failed upload leaves the ack offset where it was and backs off.
    func drain(ignoreBackoff: Bool = false) async {
        if draining { rerunRequested = true; return }
        if !ignoreBackoff, let retryAfter, now() < retryAfter { return }
        draining = true
        defer { draining = false }
        repeat {
            rerunRequested = false
            flushUnwritten()
            do {
                try await drainOnce()
                retryAfter = nil
            } catch {
                retryAfter = now().addingTimeInterval(Self.failureBackoff)
                print("SwipeJournal: upload failed, will retry: \(error)")
                return
            }
        } while rerunRequested
    }

    private func drainOnce() async throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var offset = ackedOffset()
        try reader.seek(toOffset: offset)
        let tail = try reader.readToEnd() ?? Data()
        guard let lastNewline = tail.lastIndex(of: 0x0A) else { return }
        let lines = Data(tail[...lastNewline]).split(separator: 0x0A, omittingEmptySubsequences: false).dropLast()
        for start in stride(from: 0, to: lines.count, by: Self.batchSize) {
            let chunk = lines.dropFirst(start).prefix(Self.batchSize)
            let batch = chunk.compactMap { Self.decode(Data($0)) }
            if !batch.isEmpty { try await upload(batch) }
            offset += UInt64(chunk.reduce(0) { $0 + $1.count + 1 })
            try String(offset).write(to: ackURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: Server

    nonisolated static func post(_ events: [Event]) async throws {
        var request = URLRequest(url: Config.reconcileURL(for: "/swipes"))
        request.timeoutInterval = Config.requestTimeout
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["events": events])
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MirrorClientError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// GET /swipes/latest, for rebuilding an empty store when the local journal is gone too.
    nonisolated static func fetchLatest() async throws -> [String: Latest] {
        struct Response: Decodable { let items: [String: Latest] }
        var request = URLRequest(url: Config.reconcileURL(for: "/swipes/latest"))
        request.timeoutInterval = Config.requestTimeout
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MirrorClientError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try JSONDecoder().decode(Response.self, from: data).items
    }
}
