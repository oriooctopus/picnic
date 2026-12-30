import Foundation

enum MirrorClientError: Error, CustomStringConvertible {
    case badStatus(Int)
    /// 2xx without the server's JSON: a captive portal or proxy answered.
    case notTheServer

    var description: String {
        switch self {
        case .badStatus(let code): return "mirror server returned HTTP \(code)"
        case .notTheServer: return "reply did not come from the mirror server"
        }
    }
}

/// Decoded slice of GET /queue's response -- only the fields the banner
/// needs, not the full job array (server/queue-server.mjs also returns up
/// to 50 recent jobs, which we deliberately don't model). `oldestQueuedWaitMs`
/// is nil exactly when the server reports no queued jobs at all.
struct MirrorQueueStatus: Decodable {
    struct Counts: Decodable { let queued: Int }
    struct AutoDrain: Decodable { let oldestQueuedWaitMs: Int? }

    let counts: Counts
    let autoDrain: AutoDrain
}

/// Talks to the picnic-mirror server's POST /queue endpoint. Fire-and-retry:
/// callers persist the job and only mark it sent after a 2xx response.
enum MirrorClient {
    static func post(job: MirrorJobRecord) async throws {
        let request = try request(for: job)
        let (data, response) = try await URLSession.shared.data(for: request)
        try requireReceipt(data, response, key: "job")
    }

    /// A write counts as delivered only when OUR server answered: 2xx with its
    /// JSON reply, which carries `key`. A captive portal's 200 login page is
    /// not a receipt, and marking it sent would lose the write.
    static func requireReceipt(_ data: Data, _ response: URLResponse, key: String) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MirrorClientError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], reply[key] != nil else {
            throw MirrorClientError.notTheServer
        }
    }

    static func request(for job: MirrorJobRecord) throws -> URLRequest {
        var request = URLRequest(url: Config.mirrorQueueURL)
        request.timeoutInterval = Config.requestTimeout
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        ServerHeaders.apply(to: &request)

        var payload: [String: Any] = [
            // One id per delete, the same on every re-send: how the server tells
            // a retry from the same photo being restored and deleted again.
            "clientId": job.id.uuidString,
            "filename": job.filename,
            "creationDate": job.creationDateISO8601,
            "pixelWidth": job.pixelWidth,
            "pixelHeight": job.pixelHeight,
            "mediaType": job.mediaType,
            "isLivePhoto": job.isLivePhoto,
        ]
        // Key omitted entirely (not sent as null) when there's no thumbnail —
        // a job PhotoKit couldn't produce one for is still a fully valid job,
        // and the server treats the field as optional.
        if let thumbnailBase64 = job.thumbnailBase64 {
            payload["thumbnailBase64"] = thumbnailBase64
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    /// GET /queue -- the server-side backlog status the device-side pending
    /// queue can't see (see MirrorSyncBanner.swift's header comment). Reuses
    /// the same endpoint POST uses rather than adding a new one; the ?token=
    /// query param that /issues and /thumb accept does NOT work here, this
    /// route only checks the bearer header (server/lib/auth.mjs).
    static func statusRequest() -> URLRequest {
        var request = URLRequest(url: Config.mirrorQueueURL)
        request.timeoutInterval = Config.requestTimeout
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        ServerHeaders.apply(to: &request)
        return request
    }

    static func fetchStatus() async throws -> MirrorQueueStatus {
        let request = statusRequest()
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw MirrorClientError.badStatus(code)
        }
        return try JSONDecoder().decode(MirrorQueueStatus.self, from: data)
    }
}
