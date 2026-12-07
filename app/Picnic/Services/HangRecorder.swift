import Foundation

/// Launch diagnostics for "the auto-opened deck ignores the X and the
/// pull-down for a few seconds" (Dec 2026). A guess at the cause (the
/// per-item seed in loadRemote) was fixed and shipped, and the phone still
/// froze, so this records what the main thread was actually doing instead.
///
/// A background thread pings the main queue every 50 ms; any ping that waits
/// longer than `threshold` is a hang, recorded with its start and end. Code
/// on the launch path calls `mark(_:)`; marks are timestamped on the main
/// thread, so a mark whose time falls inside a hang (or at its end) names the
/// work that ran there. 20 s after launch the whole log is POSTed to the
/// mirror server's `/diag/launch-hangs` (read it with GET on the same path);
/// the phone's sandbox and console can't be read from the PC otherwise.
/// Best-effort: a failed report is printed and dropped.
final class HangRecorder: @unchecked Sendable {
    static let shared = HangRecorder()

    private struct Hang: Encodable { let start: Double; let ms: Int }
    private struct Mark: Encodable { let t: Double; let name: String }

    /// 250 ms: long enough that ordinary frame hitches don't flood the log,
    /// short enough that a stall a finger would feel shows up. A guess.
    private let threshold: TimeInterval = 0.25
    private let launch = Date()
    private let lock = NSLock()
    private var hangs: [Hang] = []
    private var marks: [Mark] = []
    private var started = false

    private func now() -> Double { Date().timeIntervalSince(launch) }

    func mark(_ name: String) {
        let t = now()
        lock.lock(); marks.append(Mark(t: t, name: name)); lock.unlock()
    }

    /// Starts the watchdog thread and schedules the report. Idempotent.
    func start() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()
        let thread = Thread { [self] in watch() }
        thread.name = "HangRecorder"
        thread.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { [self] in
            Task { await report() }
        }
    }

    /// Runs for the first 20 s only: the report covers the launch window.
    private func watch() {
        while now() < 20 {
            let sent = now()
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { answered.signal() }
            answered.wait()
            let back = now()
            if back - sent > threshold {
                lock.lock(); hangs.append(Hang(start: sent, ms: Int((back - sent) * 1000))); lock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func report() async {
        lock.lock()
        let body: [String: AnyEncodable] = [
            "hangs": AnyEncodable(hangs),
            "marks": AnyEncodable(marks),
        ]
        lock.unlock()
        var request = URLRequest(url: Config.mirrorQueueURL.deletingLastPathComponent().appendingPathComponent("diag/launch-hangs"))
        request.httpMethod = "POST"
        request.timeoutInterval = Config.requestTimeout
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        do {
            request.httpBody = try JSONEncoder().encode(body)
            _ = try await URLSession.shared.data(for: request)
        } catch {
            print("hang report failed: \(error)")
        }
    }
}

private struct AnyEncodable: Encodable {
    private let encodeFn: (Encoder) throws -> Void
    init<T: Encodable>(_ value: T) { encodeFn = value.encode }
    func encode(to encoder: Encoder) throws { try encodeFn(encoder) }
}
