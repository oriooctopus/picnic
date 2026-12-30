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
    private struct Sample: Encodable { let t: Double; let frames: [String] }

    /// 250 ms: long enough that ordinary frame hitches don't flood the log,
    /// short enough that a stall a finger would feel shows up. A guess.
    private let threshold: TimeInterval = 0.25
    private let launch = Date()
    private let lock = NSLock()
    private var hangs: [Hang] = []
    private var marks: [Mark] = []
    private var samples: [Sample] = []
    private var started = false
    private var mainThread: pthread_t = pthread_self()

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
        // start() is called from PicnicApp.init, i.e. on the main thread.
        mainThread = pthread_self()
        signal(SIGUSR2) { _ in
            hangSampleCount = backtrace(hangSampleBuffer, 64)
            hangSampleReady = 1
        }
        let thread = Thread { [self] in watch() }
        thread.name = "HangRecorder"
        thread.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { [self] in
            Task { await report() }
        }
    }

    /// Runs for the first 20 s only: the report covers the launch window.
    /// While a ping is overdue past `sampleAfter`, samples the main thread's
    /// stack every `sampleEvery` (see `sampleMainStack`): the first report
    /// showed a 4.5 s stall with no app marks inside it, i.e. time spent in
    /// SwiftUI/UIKit/PhotoKit code that marks can't name.
    private func watch() {
        while now() < 20 {
            let sent = now()
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { answered.signal() }
            var nextSample = sent + sampleAfter
            while answered.wait(timeout: .now() + 0.02) == .timedOut {
                if now() >= nextSample, samples.count < maxSamples {
                    let frames = sampleMainStack()
                    lock.lock(); samples.append(Sample(t: now(), frames: frames)); lock.unlock()
                    nextSample = now() + sampleEvery
                }
            }
            let back = now()
            if back - sent > threshold {
                lock.lock(); hangs.append(Hang(start: sent, ms: Int((back - sent) * 1000))); lock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// Guesses, not measurements: sample only stalls a finger would feel,
    /// about 4 per second, capped so the report stays small.
    private let sampleAfter: TimeInterval = 0.4
    private let sampleEvery: TimeInterval = 0.25
    private let maxSamples = 40

    /// Interrupts the main thread with SIGUSR2; its handler records its own
    /// return addresses (`backtrace`), and this thread turns them into
    /// `image symbol+offset` strings with `dladdr`. System frameworks resolve
    /// to real names; stripped app frames keep `Picnic +0x<offset from the
    /// image base>` for offline symbolication. Diagnostic only: `backtrace`
    /// in a signal handler is not async-signal-safe in theory, fine here.
    private func sampleMainStack() -> [String] {
        hangSampleReady = 0
        pthread_kill(mainThread, SIGUSR2)
        let deadline = now() + 0.1
        while hangSampleReady == 0, now() < deadline { usleep(1000) }
        guard hangSampleReady == 1 else { return ["<no sample>"] }
        return (0..<Int(hangSampleCount)).map { i in
            guard let addr = hangSampleBuffer[i] else { return "?" }
            var info = Dl_info()
            guard dladdr(addr, &info) != 0 else { return String(format: "? 0x%lx", UInt(bitPattern: addr)) }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            let base = UInt(bitPattern: info.dli_fbase)
            if let sname = info.dli_sname, image != "Picnic" {
                return "\(image) \(String(cString: sname))+\(UInt(bitPattern: addr) - UInt(bitPattern: info.dli_saddr))"
            }
            return String(format: "%@ +0x%lx", image, UInt(bitPattern: addr) - base)
        }
    }

    private func report() async {
        lock.lock()
        let body: [String: AnyEncodable] = [
            "hangs": AnyEncodable(hangs),
            "marks": AnyEncodable(marks),
            "samples": AnyEncodable(samples),
        ]
        lock.unlock()
        var request = URLRequest(url: Config.mirrorQueueURL.deletingLastPathComponent().appendingPathComponent("diag/launch-hangs"))
        request.httpMethod = "POST"
        request.timeoutInterval = Config.requestTimeout
        request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
        ServerHeaders.apply(to: &request)
        do {
            request.httpBody = try JSONEncoder().encode(body)
            _ = try await URLSession.shared.data(for: request)
        } catch {
            print("hang report failed: \(error)")
        }
    }
}

// Written by the SIGUSR2 handler on the main thread, read by the watchdog
// thread in HangRecorder.sampleMainStack. Globals because a C signal handler
// can't capture context.
nonisolated(unsafe) private let hangSampleBuffer = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 64)
nonisolated(unsafe) private var hangSampleCount: Int32 = 0
nonisolated(unsafe) private var hangSampleReady: Int32 = 0

private struct AnyEncodable: Encodable {
    private let encodeFn: (Encoder) throws -> Void
    init<T: Encodable>(_ value: T) { encodeFn = value.encode }
    func encode(to encoder: Encoder) throws { try encodeFn(encoder) }
}
