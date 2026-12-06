import Foundation

/// Durable, ambient "Clean up Google" scan. Tapping Clean up persists the
/// month's manifest to disk and returns at once; the upload retries on every
/// drain trigger (launch, foreground, network restored) until the server
/// accepts it, then a per-month poller watches the server's scan until it is
/// ready or failed. The state is shown on the month card; the server sends the
/// single "N to review" push itself.
@MainActor
final class ReconcileScanStore: ObservableObject {
    enum State: Equatable {
        /// Manifest saved on the phone, not yet accepted by the server (offline / failing).
        case uploading
        /// Server is scanning Google Photos.
        case scanning
        case ready(Int)
        case failed(String)
    }

    private struct Record: Codable {
        let month: String
        let assets: [Asset]
        var uploaded: Bool
        struct Asset: Codable {
            let filename: String
            let creationDate: String
            let pixelWidth: Int
            let pixelHeight: Int
        }
    }

    @Published private(set) var states: [String: State] = [:]

    private let directory: URL
    private let post: (String, [ReconcileManifestAsset]) async throws -> Void
    private let fetch: (String) async throws -> ReconcileResponse
    private let pollSleep: () async -> Void
    private var pollers: [String: Task<Void, Never>] = [:]
    private var draining = false
    private var drainAgain = false

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ReconcileScans", isDirectory: true)
    }

    init(
        directory: URL = ReconcileScanStore.defaultDirectory,
        post: @escaping (String, [ReconcileManifestAsset]) async throws -> Void = { try await ReconcileClient.postManifest(month: $0, assets: $1) },
        fetch: @escaping (String) async throws -> ReconcileResponse = { try await ReconcileClient.fetchCandidates(month: $0) },
        pollSleep: @escaping () async -> Void = { try? await Task.sleep(nanoseconds: 5_000_000_000) }
    ) {
        self.directory = directory
        self.post = post
        self.fetch = fetch
        self.pollSleep = pollSleep
    }

    func isReady(_ month: String) -> Bool {
        if case .ready = states[month] { return true }
        return false
    }

    /// Persists the manifest, shows "uploading" and starts the first upload attempt without blocking the caller.
    func start(month: String, assets: [ReconcileManifestAsset]) {
        #if DEMO
        return
        #endif
        let record = Record(
            month: month,
            assets: assets.map { .init(filename: $0.filename, creationDate: $0.creationDate, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight) },
            uploaded: false
        )
        save(record)
        pollers[month]?.cancel()
        pollers[month] = nil
        states[month] = .uploading
        Task { await drain() }
    }

    /// Clears a ready/failed state once the user has seen it.
    func dismiss(_ month: String) {
        if case .uploading = states[month] { return }
        if case .scanning = states[month] { return }
        states[month] = nil
    }

    /// Uploads every unsent manifest and (re)starts pollers for uploaded ones.
    /// Single-flight: a call during a pass schedules one rerun.
    func drain() async {
        #if DEMO
        return
        #endif
        if draining { drainAgain = true; return }
        draining = true
        defer { draining = false }
        repeat {
            drainAgain = false
            for var record in loadRecords() {
                if !record.uploaded {
                    do {
                        try await post(record.month, manifest(record))
                        record.uploaded = true
                        save(record)
                    } catch {
                        switch JobRetryPolicy.classify(error) {
                        case .permanent:
                            remove(record.month)
                            states[record.month] = .failed(ReconcileErrorMessage.plain(error))
                        case .transport, .transient:
                            states[record.month] = .uploading
                        }
                        continue
                    }
                }
                states[record.month] = .scanning
                startPoller(record.month)
            }
        } while drainAgain
    }

    private func startPoller(_ month: String) {
        guard pollers[month] == nil else { return }
        pollers[month] = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let r = try await self.fetch(month)
                    switch r.status {
                    case "ready":
                        self.finish(month, .ready(r.totalCandidates))
                        return
                    case "failed":
                        self.finish(month, .failed(r.error ?? "The Google Photos scan failed."))
                        return
                    default: break
                    }
                } catch {
                    // Server unreachable: stop; the next drain trigger restarts polling.
                    self.pollers[month] = nil
                    return
                }
                await self.pollSleep()
            }
        }
    }

    private func finish(_ month: String, _ state: State) {
        remove(month)
        pollers[month] = nil
        states[month] = state
    }

    // MARK: Disk

    private func url(_ month: String) -> URL { directory.appendingPathComponent("\(month).json") }

    private func save(_ record: Record) {
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try! JSONEncoder().encode(record).write(to: url(record.month), options: .atomic)
    }

    private func remove(_ month: String) { try? FileManager.default.removeItem(at: url(month)) }

    private func loadRecords() -> [Record] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try! JSONDecoder().decode(Record.self, from: Data(contentsOf: $0)) }
    }

    private func manifest(_ r: Record) -> [ReconcileManifestAsset] {
        r.assets.map { ReconcileManifestAsset(filename: $0.filename, creationDate: $0.creationDate, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight) }
    }
}
