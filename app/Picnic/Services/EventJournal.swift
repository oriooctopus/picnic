import Combine
import Foundation

/// One sorting action as it sits on disk and as it goes to POST /events.
/// One flat struct for all four kinds: the per-kind fields are optional and
/// absent on the others.
struct JournalEvent: Codable, Equatable {
    enum Kind: String, Codable { case swipe, group, albumDecision, albumTrim }

    struct Asset: Codable, Equatable {
        let creationDate: String?
        let pixelWidth: Int
        let pixelHeight: Int
        let mediaType: Int
    }

    var eventId: String
    var installId: String
    var seq: Int
    var build: String
    var at: String
    var kind: Kind
    // swipe: PHAsset localIdentifier, "gphotos:<album>:<key>" or "month:<key>".
    var itemId: String?
    var monthKey: String?
    var state: String?
    var asset: Asset?
    // group
    var groupKey: String?
    var resolved: Bool?
    // albumDecision, albumTrim
    var albumId: String?
    var mediaKey: String?
    var decision: String?
    var startSec: Double?
    var endSec: Double?

    /// Hand-written for one reason: a cleared album decision must go out as
    /// `"decision":null`. The synthesized encoder drops a nil optional, and
    /// the server reads a missing key as a malformed event.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(eventId, forKey: .eventId)
        try c.encode(installId, forKey: .installId)
        try c.encode(seq, forKey: .seq)
        try c.encode(build, forKey: .build)
        try c.encode(at, forKey: .at)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(itemId, forKey: .itemId)
        try c.encodeIfPresent(monthKey, forKey: .monthKey)
        try c.encodeIfPresent(state, forKey: .state)
        try c.encodeIfPresent(asset, forKey: .asset)
        try c.encodeIfPresent(groupKey, forKey: .groupKey)
        try c.encodeIfPresent(resolved, forKey: .resolved)
        try c.encodeIfPresent(albumId, forKey: .albumId)
        try c.encodeIfPresent(mediaKey, forKey: .mediaKey)
        if kind == .albumDecision { try c.encode(decision, forKey: .decision) }
        try c.encodeIfPresent(startSec, forKey: .startSec)
        try c.encodeIfPresent(endSec, forKey: .endSec)
    }
}

/// What a caller knows about an action; the journal adds the id, the sequence
/// number, the install and the build when it writes it.
struct JournalDraft {
    var kind: JournalEvent.Kind
    /// Set only by the import, which must produce the same id on every run.
    var eventId: String?
    var at: String?
    var itemId: String?
    var monthKey: String?
    var state: String?
    var asset: JournalEvent.Asset?
    var groupKey: String?
    var resolved: Bool?
    var albumId: String?
    var mediaKey: String?
    var decision: String?
    var startSec: Double?
    var endSec: Double?

    static func swipe(itemId: String, monthKey: String, state: String, asset: JournalEvent.Asset? = nil) -> JournalDraft {
        JournalDraft(kind: .swipe, itemId: itemId, monthKey: monthKey, state: state, asset: asset)
    }

    static func group(_ key: String, resolved: Bool) -> JournalDraft {
        JournalDraft(kind: .group, groupKey: key, resolved: resolved)
    }

    static func albumDecision(albumId: String, mediaKey: String, decision: String?) -> JournalDraft {
        JournalDraft(kind: .albumDecision, albumId: albumId, mediaKey: mediaKey, decision: decision)
    }

    static func albumTrim(albumId: String, mediaKey: String, startSec: Double, endSec: Double) -> JournalDraft {
        JournalDraft(kind: .albumTrim, albumId: albumId, mediaKey: mediaKey, startSec: startSec, endSec: endSec)
    }
}

/// An event the server holds but could not apply, with its reason.
struct JournalProblem: Codable, Equatable, Identifiable {
    let eventId: String
    let reason: String
    var id: String { eventId }
}

/// GET /events/restore.
struct RestorePayload: Decodable {
    struct Item: Decodable { let state: String; let monthKey: String; let at: String }
    struct Group: Decodable { let resolved: Bool; let at: String }
    struct Decision: Decodable { let decision: String?; let at: String }
    struct Album: Decodable { let decisions: [String: Decision] }
    let items: [String: Item]
    let groups: [String: Group]
    let albums: [String: Album]
}

/// Where sorting actions made before this journal existed still live.
struct LegacySources {
    var swipeJournalURL: URL?
    var albumsDirectory: URL?
    static let none = LegacySources()

    static var app: LegacySources {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return LegacySources(swipeJournalURL: support.appendingPathComponent("SwipeJournal.jsonl"),
                             albumsDirectory: support.appendingPathComponent("remote-album"))
    }

    #if DEBUG
    /// `--reset-sort-state`: also forget the old files, or the next import
    /// would bring the reset marks back.
    static func deleteAppFiles() {
        guard let journalURL = app.swipeJournalURL, let albums = app.albumsDirectory else { return }
        var files = [journalURL, journalURL.appendingPathExtension("ack")]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: albums.path)) ?? []
        files += names.map { albums.appendingPathComponent($0).appendingPathComponent("pending.json") }
        for file in files { try? FileManager.default.removeItem(at: file) }
    }
    #endif
}

/// When the "N not backed up" banner shows, and what N is.
enum BackupBannerLogic {
    /// A sort made a moment ago is normally on its way; past this it is worth showing.
    static let patience: TimeInterval = 10

    /// `waiting` is the capture time of every event the server has not named;
    /// `unsupplied` is how many numbers the server is missing that the phone
    /// no longer has.
    static func label(waiting: [Date], unsupplied: Int, problems: Int, now: Date) -> String? {
        if let n = count(waiting: waiting, unsupplied: unsupplied, now: now) { return "\(n) not backed up" }
        // Held by the server but refused: the list must stay reachable.
        return problems > 0 ? "\(problems) need attention" : nil
    }

    static func count(waiting: [Date], unsupplied: Int, now: Date) -> Int? {
        let late = waiting.contains { now.timeIntervalSince($0) > patience }
        return late || unsupplied > 0 ? waiting.count + unsupplied : nil
    }
}

/// The append-only record of every sorting action, and the only thing that
/// sends them to the server.
///
/// Rules it keeps: an event is fsynced here before anything on screen moves;
/// it carries an id and a per-install number so a lost one is a visible hole;
/// nothing is ever edited or removed; and an event stops waiting only when
/// the server names its id in `held`. The held ids live in a separate file
/// because losing that file only causes re-sending.
@MainActor
final class EventJournal: ObservableObject {
    typealias Send = (URLRequest) async throws -> (Data, URLResponse)

    #if DEBUG
    /// The UI-test server: names every event it is sent, or (offline) none.
    /// UI tests must never reach the real one.
    static func fakeSend(offline: Bool) -> Send {
        { request in
            if offline { throw URLError(.notConnectedToInternet) }
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let events = body?["events"] as? [[String: Any]] ?? []
            let install = body?["install"] as? [String: Any] ?? [:]
            let reply: [String: Any] = [
                "held": events.compactMap { $0["eventId"] as? String }, "problems": [Any](),
                "install": ["installId": install["installId"] ?? "", "held": events.count,
                            "highestSeq": install["highestSeq"] ?? 0, "missing": [Any](), "missingCount": 0],
            ]
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: reply), response)
        }
    }
    #endif

    static let monthItemPrefix = "month:"
    static let batchSize = 500
    static let maxBackoff: TimeInterval = 300

    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EventJournal.jsonl")
    }

    nonisolated static func stateURL(for url: URL) -> URL { url.appendingPathExtension("state") }

    /// `--reset-sort-state` (UI tests) only.
    nonisolated static func deleteFiles(at url: URL = defaultURL) {
        for file in [url, stateURL(for: url)] where FileManager.default.fileExists(atPath: file.path) {
            do { try FileManager.default.removeItem(at: file) } catch {
                print("EventJournal: could not delete \(file.path): \(error)")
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
    private let send: Send
    private let build: String
    private let now: () -> Date
    /// Seconds after an append before sending; nil = never on its own (tests drive `drain`).
    private let drainDelay: TimeInterval?

    private(set) var installId = ""
    /// False until the line naming `installId` is on disk.
    private var installWritten = false
    /// True once every old store has been copied in.
    private(set) var importFinished = false
    /// In the order first written; a re-numbered event replaces its earlier self.
    private var log: [JournalEvent] = []
    private var indexByID: [String: Int] = [:]
    private var held: Set<String> = []
    /// The server's highest number for this install, when it was above ours (a
    /// phone restored from an older backup). Numbering carries on from here.
    private var counterFloor = 0
    /// Latest `at` on file. ISO strings of one format sort as dates.
    private var newestAt = ""

    @Published private(set) var problems: [JournalProblem] = []
    @Published private(set) var unsupplied = 0
    /// Bumped whenever what is waiting changes, so the banner redraws.
    @Published private(set) var revision = 0

    private var draining = false
    private var rerun = false
    private var urgentRerun = false
    private var failures = 0
    private var retryAfter: Date?
    private var scheduled: Task<Void, Never>?

    init(
        url: URL = EventJournal.defaultURL,
        send: @escaping Send = { try await URLSession.shared.data(for: $0) },
        drainDelay: TimeInterval? = 2,
        build: String = BuildInfo.gitSHA,
        now: @escaping () -> Date = Date.init
    ) {
        self.url = url
        self.send = send
        self.drainDelay = drainDelay
        self.build = build
        self.now = now
        load()
        loadState()
    }

    // MARK: Load

    private struct LineHeader: Decodable {
        let eventId: String?
        let installId: String?
        let imported: Bool?
        let counter: Int?
    }

    private func load() {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            do {
                var data = try Data(contentsOf: url)
                // A kill mid-write leaves a line with no newline. It is moved
                // aside so the next append cannot be glued onto it.
                let complete = data.lastIndex(of: 0x0A).map { data.index(after: $0) } ?? data.startIndex
                if complete < data.endIndex {
                    try setAside(torn: data[complete...])
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.truncate(atOffset: UInt64(complete - data.startIndex))
                    try handle.synchronize()
                    try handle.close()
                    data = data[..<complete]
                }
                var parsed = 0
                for line in data.split(separator: 0x0A) {
                    if read(line: Data(line)) { parsed += 1 }
                }
                if parsed == 0 && !data.isEmpty { throw CocoaError(.fileReadCorruptFile) }
            } catch {
                // Unreadable: keep the file for recovery and begin again under
                // a new install id, so no sequence number is ever reused.
                let aside = url.appendingPathExtension("corrupt-\(Int(now().timeIntervalSince1970 * 1000))")
                print("EventJournal: cannot open \(url.path), keeping it as \(aside.lastPathComponent): \(error)")
                do { try fm.moveItem(at: url, to: aside) } catch {
                    // Appends will keep failing loudly, which is the right outcome.
                    print("EventJournal: could not move the unreadable journal: \(error)")
                }
                log = []
                indexByID = [:]
                newestAt = ""
                counterFloor = 0
                installId = ""
                importFinished = false
            }
        }
        if installId.isEmpty {
            installId = UUID().uuidString
        } else {
            installWritten = true
        }
        if !installWritten {
            do { try write(lines: []) } catch {
                print("EventJournal: could not write the install id yet: \(error)")
            }
        }
        ServerHeaders.installId = installId
    }

    private func read(line: Data) -> Bool {
        do {
            let header = try JSONDecoder().decode(LineHeader.self, from: line)
            if header.eventId != nil {
                remember(try JSONDecoder().decode(JournalEvent.self, from: line))
            } else if let id = header.installId {
                installId = id
            } else if let counter = header.counter {
                counterFloor = max(counterFloor, counter)
            } else if header.imported == true {
                importFinished = true
            } else {
                return false
            }
            return true
        } catch {
            print("EventJournal: skipping unparsable line: \(error)")
            return false
        }
    }

    private func remember(_ event: JournalEvent) {
        newestAt = max(newestAt, event.at)
        if let i = indexByID[event.eventId] {
            log[i] = event
        } else {
            indexByID[event.eventId] = log.count
            log.append(event)
        }
    }

    private func setAside(torn: Data) throws {
        let tornURL = url.appendingPathExtension("torn")
        var all = FileManager.default.fileExists(atPath: tornURL.path) ? try Data(contentsOf: tornURL) : Data()
        all.append(torn)
        all.append(0x0A)
        try all.write(to: tornURL, options: .atomic)
    }

    // MARK: Read

    func events() -> [JournalEvent] { log }

    /// Events the server has not named yet.
    func waiting() -> [JournalEvent] { log.filter { !held.contains($0.eventId) } }

    /// Not yet applied by the server: not named in `held`, or named but listed
    /// in `problems` (stored, then refused). Those are sent again on every
    /// drain, so a refusal that later clears does clear here.
    private func unapplied() -> [JournalEvent] {
        let refused = Set(problems.map(\.eventId))
        return log.filter { !held.contains($0.eventId) || refused.contains($0.eventId) }
    }

    /// Per photo of an album, the newest decision and trim the server has not
    /// applied yet. These override the server's listing. "Newest" is taken over
    /// every event first: an older one still waiting must not come back over a
    /// newer one the server already holds.
    func waitingAlbum(_ albumId: String) -> (decisions: [String: String?], trims: [String: JournalEvent]) {
        var decisions: [String: JournalEvent] = [:]
        var trims: [String: JournalEvent] = [:]
        for event in log where event.albumId == albumId {
            guard let key = event.mediaKey else { continue }
            if event.kind == .albumDecision, event.at >= decisions[key]?.at ?? "" { decisions[key] = event }
            if event.kind == .albumTrim, event.at >= trims[key]?.at ?? "" { trims[key] = event }
        }
        let open = Set(unapplied().map(\.eventId))
        return (decisions.filter { open.contains($0.value.eventId) }.mapValues(\.decision),
                trims.filter { open.contains($0.value.eventId) })
    }

    private var highestSeq: Int {
        log.reduce(counterFloor) { $1.installId == installId ? max($0, $1.seq) : $0 }
    }

    // MARK: Append

    /// Durable on return. Throws with nothing added when the write fails, and
    /// the caller must then leave the screen as it was.
    @discardableResult
    func append(_ drafts: [JournalDraft]) throws -> [JournalEvent] {
        guard !drafts.isEmpty else { return [] }
        let events = stamp(drafts)
        try write(lines: events.map { try encodeLine($0) })
        events.forEach(remember)
        revision += 1
        scheduleDrain(after: drainDelay)
        return events
    }

    /// The first-run import. Ids already present are skipped, so running it
    /// again after a kill half way adds only what is left. `finished` writes
    /// the line that stops later launches from looking again.
    func importDrafts(_ drafts: [JournalDraft], finished: Bool) throws {
        var seen: Set<String> = []
        let new = drafts.filter { draft in
            guard let id = draft.eventId else { return true }
            return indexByID[id] == nil && seen.insert(id).inserted
        }
        let events = stamp(new)
        var lines = try events.map { try encodeLine($0) }
        if finished { lines.append(Data(#"{"imported":true}"#.utf8)) }
        try write(lines: lines)
        events.forEach(remember)
        importFinished = finished
        revision += 1
        scheduleDrain(after: drainDelay)
    }

    private func stamp(_ drafts: [JournalDraft]) -> [JournalEvent] {
        var seq = highestSeq
        var previous = Self.date(fromISO: newestAt)
        /// Never earlier than the event before it, so a clock set back cannot
        /// make a later choice lose to an earlier one.
        func nextAt() -> String {
            var millis = (now().timeIntervalSince1970 * 1000).rounded(.down)
            if let previous { millis = max(millis, (previous.timeIntervalSince1970 * 1000).rounded() + 1) }
            // The fraction keeps the formatter from dropping to the millisecond below.
            let date = Date(timeIntervalSince1970: (millis + 0.2) / 1000)
            previous = date
            return Self.isoString(date)
        }
        return drafts.map { d in
            seq += 1
            return JournalEvent(
                eventId: d.eventId ?? UUID().uuidString, installId: installId, seq: seq, build: build,
                at: d.at ?? nextAt(), kind: d.kind, itemId: d.itemId, monthKey: d.monthKey, state: d.state,
                asset: d.asset, groupKey: d.groupKey, resolved: d.resolved, albumId: d.albumId,
                mediaKey: d.mediaKey, decision: d.decision, startSec: d.startSec, endSec: d.endSec)
        }
    }

    private func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    /// One write and one fsync for the whole batch, so a group confirm or an
    /// undo is all on disk or not at all.
    private func write(lines: [Data]) throws {
        var all = lines
        if !installWritten { all.insert(try encodeLine(["installId": installId]), at: 0) }
        var data = Data()
        for line in all {
            data.append(line)
            data.append(0x0A)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path), !fm.createFile(atPath: url.path, contents: nil) {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        let end = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            // Take back a partial write: the next line must not be glued to it.
            do { try handle.truncate(atOffset: end) } catch {
                print("EventJournal: could not trim a failed write: \(error)")
            }
            throw error
        }
        installWritten = true
    }

    // MARK: Held state

    private struct SavedState: Codable {
        var held: [String]
        var problems: [JournalProblem]
        var unsupplied: Int
    }

    private func loadState() {
        let stateURL = Self.stateURL(for: url)
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return }
        do {
            let state = try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: stateURL))
            held = Set(state.held)
            problems = state.problems
            unsupplied = state.unsupplied
        } catch {
            // Re-sending everything is safe (the server dedupes by eventId).
            print("EventJournal: unreadable held file, resending: \(error)")
        }
    }

    private func saveState() {
        do {
            let state = SavedState(held: Array(held), problems: problems, unsupplied: unsupplied)
            try JSONEncoder().encode(state).write(to: Self.stateURL(for: url), options: .atomic)
        } catch {
            print("EventJournal: could not save the held ids, they will be re-sent: \(error)")
        }
    }

    // MARK: Send

    private func scheduleDrain(after delay: TimeInterval?) {
        guard drainDelay != nil, let delay else { return }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            // Past the wait: a later schedule must not cancel a send in flight.
            self?.scheduled = nil
            await self?.drain()
        }
    }

    /// Sends what is waiting, or an empty check-in when nothing is.
    /// Foreground: the next drain goes out at once, however long the failures
    /// before it had stretched the wait.
    func resetBackoff() {
        failures = 0
        retryAfter = nil
    }

    /// `ignoreBackoff` is for launch, foreground and network return.
    /// Single-flight: a call made mid-send causes one more pass.
    func drain(ignoreBackoff: Bool = false) async {
        if draining {
            rerun = true
            if ignoreBackoff { urgentRerun = true }
            return
        }
        if !ignoreBackoff, let retryAfter, now() < retryAfter {
            // An append may have replaced the scheduled retry with its own
            // sooner one, so put the retry back or nothing sends until a tap.
            scheduleDrain(after: retryAfter.timeIntervalSince(now()))
            return
        }
        draining = true
        defer { draining = false }
        repeat {
            rerun = false
            urgentRerun = false
            do {
                try await drainOnce()
                failures = 0
                retryAfter = nil
            } catch {
                failures += 1
                let delay = min(pow(2, Double(failures)), Self.maxBackoff)
                retryAfter = now().addingTimeInterval(delay)
                print("EventJournal: not delivered, retrying in \(Int(delay))s: \(error)")
                if urgentRerun { continue }
                scheduleDrain(after: delay)
                return
            }
        } while rerun || urgentRerun
    }

    private struct InstallReport: Encodable {
        let installId: String
        let build: String
        let highestSeq: Int
        let waiting: Int
    }

    private struct Body: Encodable {
        let install: InstallReport
        let events: [JournalEvent]
    }

    private struct Reply: Decodable {
        struct Problem: Decodable {
            let eventId: String?
            let index: Int
            let reason: String
        }
        struct Install: Decodable {
            let installId: String
            let highestSeq: Int
            let missing: [[Int]]
            let missingCount: Int
        }
        let held: [String]
        let problems: [Problem]
        let install: Install
    }

    private struct StillWaiting: Error { let count: Int }

    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: Config.reconcileURL(for: path))
        request.timeoutInterval = Config.requestTimeout
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        request.setValue(installId, forHTTPHeaderField: ServerHeaders.installField)
        request.setValue(build, forHTTPHeaderField: ServerHeaders.buildField)
        return request
    }

    private func data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await send(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw MirrorClientError.badStatus(status) }
        return data
    }

    private func post(_ batch: [JournalEvent]) async throws -> Reply {
        var request = request("/events")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(
            install: InstallReport(installId: installId, build: build, highestSeq: highestSeq,
                                   waiting: waiting().count),
            events: batch))
        // A login page or a reply without `held` fails to decode, so it frees nothing.
        return try JSONDecoder().decode(Reply.self, from: try await data(for: request))
    }

    private func drainOnce() async throws {
        var sent: Set<String> = []
        var resentMissing = false
        var failure: Error?
        repeat {
            let batch = Array(unapplied().filter { !sent.contains($0.eventId) }.prefix(Self.batchSize))
            sent.formUnion(batch.map(\.eventId))
            let reply: Reply
            do {
                reply = try await post(batch)
            } catch let error as URLError where error.code == .notConnectedToInternet {
                throw error
            } catch {
                // One batch the server will not take must not hold back the rest.
                failure = error
                continue
            }
            apply(reply, to: batch)

            if reply.install.installId == installId {
                if reply.install.highestSeq > highestSeq {
                    try jumpCounter(to: reply.install.highestSeq, refused: batch)
                }
                let lost = log.filter { event in
                    event.installId == installId && reply.install.missing.contains {
                        $0.count == 2 && $0[0] <= event.seq && event.seq <= $0[1]
                    }
                }
                unsupplied = max(0, reply.install.missingCount - lost.count)
                if !resentMissing {
                    // Once per pass: a server that keeps asking must not spin us.
                    for event in lost where held.contains(event.eventId) {
                        held.remove(event.eventId)
                        sent.remove(event.eventId)
                        resentMissing = true
                    }
                }
            }
            saveState()
            revision += 1
        } while unapplied().contains { !sent.contains($0.eventId) }
        if let failure { throw failure }
        let left = waiting().count
        if left > 0 { throw StillWaiting(count: left) }
    }

    private func apply(_ reply: Reply, to batch: [JournalEvent]) {
        var found: [String: String] = [:]
        for problem in reply.problems {
            let id = problem.eventId
                ?? (batch.indices.contains(problem.index) ? batch[problem.index].eventId : nil)
            if let id {
                found[id] = problem.reason
            } else {
                print("EventJournal: server problem with no event: \(problem.reason)")
            }
        }
        let named = Set(reply.held)
        held.formUnion(named.filter { indexByID[$0] != nil })
        let kept = problems.filter { !named.contains($0.eventId) && found[$0.eventId] == nil }
        problems = kept + found.sorted { $0.key < $1.key }.map { JournalProblem(eventId: $0.key, reason: $0.value) }
    }

    /// The server has numbers this phone does not remember issuing: it was
    /// restored from an older backup. Numbering jumps past them, on disk before
    /// anything else is numbered. Events of this batch that the server refused
    /// were made since the restore under numbers already used; they would lose
    /// to the older choices, so each is made again as a new event with a new
    /// number. The old records stay and are no longer listed.
    private func jumpCounter(to serverHighest: Int, refused batch: [JournalEvent]) throws {
        let refusedIDs = Set(problems.map(\.eventId))
        let stale = batch.filter { refusedIDs.contains($0.eventId) && $0.seq <= serverHighest }
        var seq = serverHighest
        let again = stale.map { event -> JournalEvent in
            seq += 1
            var copy = event
            copy.eventId = UUID().uuidString
            copy.seq = seq
            return copy
        }
        counterFloor = serverHighest
        try write(lines: [try encodeLine(["counter": serverHighest])] + again.map { try encodeLine($0) })
        again.forEach(remember)
        problems.removeAll { problem in stale.contains { $0.eventId == problem.eventId } }
    }

    // MARK: Restore

    func fetchRestore() async throws -> RestorePayload {
        try JSONDecoder().decode(RestorePayload.self, from: try await data(for: request("/events/restore")))
    }
}
