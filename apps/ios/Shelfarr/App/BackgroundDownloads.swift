import Foundation
import ShelfarrCore
import UIKit

final class BackgroundDownloadSession: NSObject, DownloadExecutor, URLSessionDownloadDelegate, @unchecked Sendable {
    static let identifier = "org.shelfarr.app.downloads"

    private let router: TransferRouter
    private let lock = NSLock()
    private var session: URLSession?
    private var created: [TransferTag: URLSessionTask] = [:]
    private var eventsHandled: (() -> Void)?

    init(router: TransferRouter) {
        self.router = router
        super.init()
    }

    func activate() {
        lock.withLock {
            guard session == nil else { return }
            let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
            configuration.sessionSendsLaunchEvents = true
            configuration.isDiscretionary = false
            configuration.httpMaximumConnectionsPerHost = 2
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        }
    }

    func handleEvents(for identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        guard identifier == Self.identifier else { return false }
        lock.withLock { eventsHandled = completionHandler }
        activate()
        return true
    }

    func submit(_ request: URLRequest, tag: TransferTag, expectedBytes: Int64?) throws {
        guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw URLError(.userAuthenticationRequired) }
        guard let session = lock.withLock({ session }) else { throw URLError(.cannotLoadFromNetwork) }
        let task = session.downloadTask(with: request)
        task.taskDescription = tag.description
        if let expectedBytes { task.countOfBytesClientExpectsToReceive = expectedBytes + 4_096 }
        task.countOfBytesClientExpectsToSend = 4_096
        lock.withLock { created[tag] = task }
        task.resume()
    }

    func live() async -> [TransferTag] {
        guard let session = lock.withLock({ session }) else { return [] }
        let tasks = await session.allTasks
        return tasks
            .filter { $0.state == .running || $0.state == .suspended }
            .compactMap { TransferTag($0.taskDescription) }
    }

    func cancel(_ tags: [TransferTag]) async {
        guard !tags.isEmpty, let session = lock.withLock({ session }) else { return }
        let wanted = Set(tags.map(\.description))
        var tasks = lock.withLock { tags.compactMap { created.removeValue(forKey: $0) } }
        tasks += await session.allTasks.filter { wanted.contains($0.taskDescription ?? "") }
        tasks.forEach { $0.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        router.stage(downloadTask.taskDescription, temporaryFile: location)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        router.progress(downloadTask.taskDescription, received: totalBytesWritten)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let tag = TransferTag(task.taskDescription) { _ = lock.withLock { created.removeValue(forKey: tag) } }
        router.complete(task.taskDescription, response: task.response as? HTTPURLResponse, error: error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = lock.withLock { () -> (() -> Void)? in
            defer { eventsHandled = nil }
            return eventsHandled
        }
        guard let handler else { return }
        router.whenIdle { DispatchQueue.main.async(execute: handler) }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = AppModel.shared
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if !AppModel.shared.backgroundDownloads.handleEvents(for: identifier, completionHandler: completionHandler) {
            completionHandler()
        }
    }
}
