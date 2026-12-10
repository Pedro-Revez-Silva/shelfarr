import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct Credential: Equatable, Sendable, CustomStringConvertible {
    public let server: ServerAddress
    public let accessToken: String

    public init(server: ServerAddress, accessToken: String) {
        self.server = server
        self.accessToken = accessToken
    }

    public var description: String { "Credential(server: \(server.display))" }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)

    func download(_ request: URLRequest, to file: URL, onResponse: @escaping @Sendable (HTTPURLResponse) -> Void, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> HTTPURLResponse
}

public final class URLSessionTransport: NSObject, HTTPTransport, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxBodyBytes = 32 * 1024 * 1024

    private final class Transfer {
        var body = Data()
        var file: FileHandle?
        var response: HTTPURLResponse?
        var blockedLocation: String?
        var ioError: Error?
        var written: Int64 = 0
        var onProgress: (@Sendable (Int64) -> Void)?
        var onResponse: (@Sendable (HTTPURLResponse) -> Void)?
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var destination: URL?
        var cancelled = false
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private var session: URLSession!
    private let credential: @Sendable () -> Credential?

    public init(credential: @escaping @Sendable () -> Credential?) {
        self.credential = credential
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await run(request, Transfer())
    }

    public func download(_ request: URLRequest, to file: URL, onResponse: @escaping @Sendable (HTTPURLResponse) -> Void, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> HTTPURLResponse {
        let transfer = Transfer()
        transfer.destination = file
        transfer.onResponse = onResponse
        transfer.onProgress = onProgress
        return try await run(request, transfer).1
    }

    private func run(_ request: URLRequest, _ transfer: Transfer) async throws -> (Data, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = lock.withLock { () -> Bool in
                    if transfer.cancelled || Task.isCancelled {
                        transfer.cancelled = true
                        return false
                    }
                    transfer.continuation = continuation
                    transfers[task.taskIdentifier] = transfer
                    return true
                }
                if shouldStart {
                    task.resume()
                } else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let early = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
                transfer.cancelled = true
                if transfers.removeValue(forKey: task.taskIdentifier) != nil {
                    let c = transfer.continuation
                    transfer.continuation = nil
                    return c
                }
                return nil
            }
            task.cancel()
            early?.resume(throwing: CancellationError())
        }
    }

    private func transfer(for task: URLSessionTask) -> Transfer? {
        lock.withLock { transfers[task.taskIdentifier] }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let scope = credential()?.server
        if let target = request.url, let origin = task.originalRequest?.url, let scope,
           scope.contains(target), scope.contains(origin) {
            completionHandler(request)
        } else {
            transfer(for: task)?.blockedLocation = request.url?.absoluteString ?? ""
            completionHandler(nil)
        }
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let transfer = transfer(for: dataTask), let http = response as? HTTPURLResponse {
            transfer.response = http
            transfer.onResponse?(http)
            if let destination = transfer.destination, (200 ..< 300).contains(http.statusCode) {
                let manager = FileManager.default
                if http.statusCode == 200 || !manager.fileExists(atPath: destination.path) {
                    if !manager.createFile(atPath: destination.path, contents: nil) {
                        transfer.ioError = CocoaError(.fileWriteUnknown)
                        completionHandler(.cancel)
                        return
                    }
                }
                do {
                    let handle = try FileHandle(forWritingTo: destination)
                    let offset = Int64(try handle.seekToEnd())
                    if http.statusCode == 206, let start = Self.contentRangeStart(http), start != offset {
                        try? handle.close()
                        transfer.ioError = APIError.protocolError
                        completionHandler(.cancel)
                        return
                    }
                    transfer.file = handle
                    transfer.written = offset
                } catch {
                    transfer.ioError = error
                    completionHandler(.cancel)
                    return
                }
            }
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask) else { return }
        if let file = transfer.file {
            do {
                try file.write(contentsOf: data)
                transfer.written += Int64(data.count)
                transfer.onProgress?(transfer.written)
            } catch {
                transfer.ioError = error
                dataTask.cancel()
            }
        } else if transfer.destination == nil {
            if transfer.body.count + data.count > Self.maxBodyBytes {
                transfer.ioError = APIError.protocolError
                dataTask.cancel()
                return
            }
            transfer.body.append(data)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (transfer, continuation) = lock.withLock { () -> (Transfer?, CheckedContinuation<(Data, HTTPURLResponse), Error>?) in
            guard let found = transfers.removeValue(forKey: task.taskIdentifier) else { return (nil, nil) }
            let c = found.continuation
            found.continuation = nil
            return (found, c)
        }
        guard let transfer else { return }
        try? transfer.file?.close()
        guard let continuation else { return }
        if let location = transfer.blockedLocation {
            continuation.resume(throwing: APIError.redirectBlocked(location))
        } else if let ioError = transfer.ioError {
            continuation.resume(throwing: ioError)
        } else if let error {
            continuation.resume(throwing: Self.mapped(error))
        } else if let response = transfer.response {
            continuation.resume(returning: (transfer.body, response))
        } else {
            continuation.resume(throwing: APIError.protocolError)
        }
    }

    private static func contentRangeStart(_ response: HTTPURLResponse) -> Int64? {
        guard let header = response.value(forHTTPHeaderField: "Content-Range") else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let span = trimmed.dropFirst(6).split(separator: "/").first ?? ""
        let start = span.split(separator: "-").first ?? ""
        return Int64(start)
    }

    private static func mapped(_ error: Error) -> Error {
        let code = (error as? URLError)?.code
        if code == .cancelled { return CancellationError() }
        let certificate = [
            URLError.serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
            .secureConnectionFailed,
        ].contains { $0 == code }
        return APIError.offline(certificate: certificate)
    }
}
