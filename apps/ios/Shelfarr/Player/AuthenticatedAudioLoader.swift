import AVFoundation
import Foundation
import ShelfarrCore
import UniformTypeIdentifiers

final class AuthenticatedAudioLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "shelfarr-audio"
    private static let chunkSize: Int64 = 1 << 20

    private let source: URL
    private let api: ConsumerAPI
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var totalLength: Int64?
    private var contentType: String?

    let queue = DispatchQueue(label: "org.shelfarr.audio-loader")

    init(source: URL, api: ConsumerAPI) {
        self.source = source
        self.api = api
    }

    var assetURL: URL {
        var components = URLComponents(url: source, resolvingAgainstBaseURL: false)
        components?.scheme = Self.scheme
        return components?.url ?? source
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let key = ObjectIdentifier(loadingRequest)
        lock.withLock {
            let task = Task { [weak self] in
                await self?.serve(loadingRequest)
                self?.lock.withLock { _ = self?.tasks.removeValue(forKey: key) }
            }
            tasks[key] = task
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        lock.withLock { tasks.removeValue(forKey: ObjectIdentifier(loadingRequest)) }?.cancel()
    }

    func cancelAll() {
        lock.withLock {
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
        }
    }

    private func metadata() -> (length: Int64?, contentType: String?) {
        lock.withLock { (totalLength, contentType) }
    }

    private func onLoaderQueue(_ work: @escaping () -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                work()
                continuation.resume()
            }
        }
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) async {
        do {
            if let information = request.contentInformationRequest {
                try await fillInformation(information)
            }
            if let data = request.dataRequest {
                try await stream(data)
            }
            if !Task.isCancelled {
                await onLoaderQueue {
                    if !request.isCancelled { request.finishLoading() }
                }
            }
        } catch {
            if !Task.isCancelled {
                await onLoaderQueue {
                    if !request.isCancelled { request.finishLoading(with: error) }
                }
            }
        }
    }

    private func fillInformation(_ information: AVAssetResourceLoadingContentInformationRequest) async throws {
        if metadata().length == nil { _ = try await fetch(0 ... 1) }
        let current = metadata()
        await onLoaderQueue {
            information.isByteRangeAccessSupported = true
            information.contentLength = current.length ?? 0
            information.contentType = current.contentType
        }
    }

    private func stream(_ request: AVAssetResourceLoadingDataRequest) async throws {
        var offset = request.currentOffset
        if metadata().length == nil { _ = try await fetch(0 ... 1) }
        let total = metadata().length ?? 0
        let end = request.requestsAllDataToEndOfResource
            ? total
            : min(request.requestedOffset + Int64(request.requestedLength), total)

        while offset < end {
            try Task.checkCancellation()
            let last = min(offset + Self.chunkSize, end) - 1
            let data = try await fetch(offset ... last)
            if data.isEmpty { break }
            await onLoaderQueue { request.respond(with: data) }
            offset += Int64(data.count)
        }
    }

    private func fetch(_ range: ClosedRange<Int64>) async throws -> Data {
        let (data, response) = try await api.bytes(at: source, range: range)
        let header = response.value(forHTTPHeaderField: "Content-Range")
        let parsedRange = Self.parseContentRange(header)
        let sliced: Data
        if response.statusCode == 206 {
            guard let parsedRange, parsedRange.start == range.lowerBound else { throw APIError.protocolError }
            sliced = data
        } else if response.statusCode == 200 {
            let lower = Int(range.lowerBound)
            let upper = min(Int(range.upperBound) + 1, data.count)
            guard lower <= upper else { throw APIError.protocolError }
            sliced = data.subdata(in: lower ..< upper)
        } else {
            throw APIError.protocolError
        }
        let mime = response.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first.map(String.init)
        let resolvedType = mime.flatMap { UTType(mimeType: $0)?.identifier } ?? UTType.audio.identifier
        let resolvedLength = parsedRange?.total ?? Int64(data.count)
        lock.withLock {
            if totalLength == nil {
                totalLength = resolvedLength
                contentType = resolvedType
            }
        }
        return sliced
    }

    private static func parseContentRange(_ header: String?) -> (start: Int64, total: Int64)? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = trimmed.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]) else { return nil }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]) else { return nil }
        return (start, total)
    }
}
