import Foundation

/// Every request to our server names the install and the build, so the server
/// can tell an old build (which sends neither) from this one. Never add these
/// to a request for any other host.
enum ServerHeaders {
    static let installField = "X-Picnic-Install"
    static let buildField = "X-Picnic-Build"

    private static let lock = NSLock()
    private static var storedInstallId: String?

    /// Set by EventJournal; read from the download queues too, hence the lock.
    static var installId: String? {
        get { lock.withLock { storedInstallId } }
        set { lock.withLock { storedInstallId = newValue } }
    }

    static func apply(to request: inout URLRequest) {
        request.setValue(BuildInfo.gitSHA, forHTTPHeaderField: buildField)
        if let installId { request.setValue(installId, forHTTPHeaderField: installField) }
    }

    /// For requests built from a bare URL (the media downloads).
    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        apply(to: &request)
        return request
    }
}
