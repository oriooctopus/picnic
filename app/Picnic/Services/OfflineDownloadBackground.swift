import BackgroundTasks
import Foundation
import UIKit

/// The parts of BGContinuedProcessingTask used here, so tests can fake one
/// (the system never hands out a real one on the Simulator).
@MainActor
protocol ContinuedDownloadTask: AnyObject {
    func report(done: Int, total: Int)
    func onExpiration(_ handler: @escaping @MainActor () -> Void)
    func finish(success: Bool)
}

/// Keeps a Download run going after the app leaves the screen.
///
/// Why: iOS suspends the app seconds after it is backgrounded, and the run had
/// nothing asking for more time, so an overnight download did ~30 photos in
/// ten hours (2026-12-27). iOS 26's BGContinuedProcessingTask is made for this:
/// submitted while the app is on screen, it keeps the process running and shows
/// progress in a Live Activity. When iOS ends it early, the run stays `.running`
/// and continues on the next foreground or in the BGProcessingTask
/// (`AppState.refillOfflinePhotosInBackground`).
@MainActor
final class OfflineDownloadBackground {
    nonisolated static let taskIdentifier = "com.oliverullman.picnic.offlineDownload"

    private let downloader: OfflineDownloader
    /// Asks iOS for a task. False if the request was refused.
    private let submit: @MainActor () -> Bool
    private let isForeground: @MainActor () -> Bool
    private var requested = false
    private var task: ContinuedDownloadTask?

    init(downloader: OfflineDownloader,
         submit: @escaping @MainActor () -> Bool = OfflineDownloadBackground.submitRequest,
         isForeground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.downloader = downloader
        self.submit = submit
        self.isForeground = isForeground
        downloader.onRunChanged = { [weak self] in self?.sync() }
    }

    /// Matches the task to the run: requests one for a run that has none,
    /// reports progress, and ends it when the run stops. Called on every run
    /// change and when the app becomes active.
    func sync() {
        guard downloader.state == .running else {
            task?.finish(success: downloader.state == .idle)
            task = nil
            return
        }
        if let task {
            report(to: task)
        } else if !requested && isForeground() {
            requested = submit()
        }
    }

    /// iOS started the requested task.
    func began(_ newTask: ContinuedDownloadTask) {
        requested = false
        guard downloader.state == .running else {
            newTask.finish(success: true) // the run ended before iOS got to it
            return
        }
        task = newTask
        newTask.onExpiration { [weak self, weak newTask] in
            guard let self, let newTask, self.task === newTask else { return }
            self.task = nil
            self.downloader.saveCompleted()
            newTask.finish(success: false)
        }
        report(to: newTask)
    }

    private func report(to task: ContinuedDownloadTask) {
        task.report(done: downloader.doneCount + downloader.failedCount, total: downloader.items.count)
    }

    // MARK: System side

    /// Must run before the app finishes launching, so PicnicApp.init calls it.
    func register() {
        guard #available(iOS 26.0, *) else { return }
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: .main) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else { fatalError("\(Self.taskIdentifier) is not a BGContinuedProcessingTask") }
            MainActor.assumeIsolated { self?.began(SystemContinuedTask(task)) }
        }
        if !ok { print("OfflineDownloadBackground: register FAILED") }
    }

    static func submitRequest() -> Bool {
        guard #available(iOS 26.0, *) else { return false }
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier, title: "Downloading photos", subtitle: "Starting")
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            print("OfflineDownloadBackground: submit FAILED: \(error)")
            return false
        }
    }
}

@available(iOS 26.0, *)
@MainActor
private final class SystemContinuedTask: ContinuedDownloadTask {
    private let task: BGContinuedProcessingTask
    init(_ task: BGContinuedProcessingTask) { self.task = task }

    func report(done: Int, total: Int) {
        task.progress.totalUnitCount = Int64(total)
        task.progress.completedUnitCount = Int64(done)
        task.updateTitle(task.title, subtitle: "\(done.formatted()) / \(total.formatted())")
    }

    func onExpiration(_ handler: @escaping @MainActor () -> Void) {
        task.expirationHandler = { Task { @MainActor in handler() } }
    }

    func finish(success: Bool) { task.setTaskCompleted(success: success) }
}
