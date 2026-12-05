import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public actor ReadAlongLibrary {
    public struct Bundle: Codable, Equatable, Sendable {
        public let publicationId: String
        public let ebookAssetId: String
        public let generation: String
        public let source: ReadAlongSource
        public var audioFiles: [String]
        public var audioComplete: Bool
        public var savedAt: Date
    }

    public struct Stored: Sendable, Equatable {
        public let bundle: Bundle
        public let manifest: ReadAlongManifest
        public let directory: URL

        public var overlayAudio: [URL]? {
            guard manifest.source == .mediaOverlay, bundle.audioComplete, bundle.audioFiles.count == manifest.audio.count else { return nil }
            var found: [URL] = []
            for (index, name) in bundle.audioFiles.enumerated() {
                let url = directory.appendingPathComponent(name)
                guard ReadAlongLibrary.size(of: url) == manifest.audio[index].sizeBytes else { return nil }
                found.append(url)
            }
            return found
        }
    }

    public enum Readiness: Sendable, Equatable {
        case ready(Stored, audio: [URL])
        case none
        case otherEdition
        case audioMissing(Stored)
        case audiobookMissing(Stored)
    }

    private let root: URL
    private let files = FileManager.default
    private var closed = false

    public init(root: URL) {
        self.root = root
    }

    public func close() {
        closed = true
    }

    private func folder(_ publicationId: String) -> URL {
        root.appendingPathComponent(String(SHA256.hexDigest(Data(publicationId.utf8)).prefix(32)), isDirectory: true)
    }

    private func generationFolder(_ publicationId: String, _ generation: String) -> URL {
        folder(publicationId).appendingPathComponent(generation, isDirectory: true)
    }

    public func current(_ publicationId: String, ebookAssetId: String, server: ServerAddress) -> Stored? {
        guard let generation = currentGeneration(publicationId) else { return nil }
        return stored(publicationId, generation: generation, ebookAssetId: ebookAssetId, server: server)
    }

    public func stored(_ publicationId: String, generation: String, ebookAssetId: String, server: ServerAddress) -> Stored? {
        guard ReadAlongManifest.isGeneration(generation) else { return nil }
        let directory = generationFolder(publicationId, generation)
        guard let bundleData = try? Data(contentsOf: directory.appendingPathComponent("bundle.json")),
              let bundle = try? JSONDecoder().decode(Bundle.self, from: bundleData),
              bundle.publicationId == publicationId, bundle.generation == generation, bundle.ebookAssetId == ebookAssetId,
              let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let manifest = try? ReadAlongManifest.parse(data, ebookAssetId: ebookAssetId, generation: generation, publicationId: publicationId, server: server)
        else { return nil }
        return Stored(bundle: bundle, manifest: manifest, directory: directory)
    }

    public func latest(_ publicationId: String, ebookAssetId: String, server: ServerAddress) -> Stored? {
        let names = ((try? files.contentsOfDirectory(atPath: folder(publicationId).path)) ?? []).filter(ReadAlongManifest.isGeneration)
        return names
            .compactMap { stored(publicationId, generation: $0, ebookAssetId: ebookAssetId, server: server) }
            .max { $0.bundle.savedAt < $1.bundle.savedAt }
    }

    public func currentGenerationName(_ publicationId: String) -> String? {
        currentGeneration(publicationId)
    }

    private func currentGeneration(_ publicationId: String) -> String? {
        guard let data = try? Data(contentsOf: folder(publicationId).appendingPathComponent("current.json")),
              let value = try? JSONDecoder().decode([String: String].self, from: data),
              let generation = value["generation"], ReadAlongManifest.isGeneration(generation)
        else { return nil }
        return generation
    }

    public func readiness(_ publicationId: String, ebookAssetId: String, server: ServerAddress, audiobookFiles: [String: URL]?) -> Readiness {
        guard let generation = currentGeneration(publicationId) else { return .none }
        guard let stored = stored(publicationId, generation: generation, ebookAssetId: ebookAssetId, server: server) else {
            return files.fileExists(atPath: generationFolder(publicationId, generation).path) ? .otherEdition : .none
        }
        return Self.readiness(stored, audiobookFiles: audiobookFiles)
    }

    public static func readiness(_ stored: Stored, audiobookFiles: [String: URL]?) -> Readiness {
        switch stored.manifest.source {
        case .mediaOverlay:
            guard let audio = stored.overlayAudio else { return .audioMissing(stored) }
            return .ready(stored, audio: audio)
        case .imported:
            var audio: [URL] = []
            for track in stored.manifest.audio {
                guard let id = track.assetId, let url = audiobookFiles?[id], FileManager.default.fileExists(atPath: url.path) else {
                    return .audiobookMissing(stored)
                }
                audio.append(url)
            }
            return .ready(stored, audio: audio)
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case closed
        case storage
        case audio(String)
    }

    @discardableResult
    public func save(manifestData data: Data, manifest: ReadAlongManifest, publicationId: String) throws -> Stored {
        try save(manifestData: data, manifest: manifest, publicationId: publicationId, while: { true })!
    }

    public func save(manifestData data: Data, manifest: ReadAlongManifest, publicationId: String, while valid: @Sendable () -> Bool) throws -> Stored? {
        guard !closed else { throw Failure.closed }
        guard valid() else { return nil }
        let directory = generationFolder(publicationId, manifest.generation)
        let bundle = Bundle(
            publicationId: publicationId, ebookAssetId: manifest.ebookAssetId, generation: manifest.generation,
            source: manifest.source, audioFiles: [], audioComplete: manifest.source == .imported, savedAt: Date()
        )
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            excludeFromBackup(root)
            try data.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
            if let existing = try? Data(contentsOf: directory.appendingPathComponent("bundle.json")),
               let previous = try? JSONDecoder().decode(Bundle.self, from: existing), previous.ebookAssetId == bundle.ebookAssetId, previous.audioComplete {
                return Stored(bundle: previous, manifest: manifest, directory: directory)
            }
            try JSONEncoder().encode(bundle).write(to: directory.appendingPathComponent("bundle.json"), options: .atomic)
        } catch {
            throw Failure.storage
        }
        return Stored(bundle: bundle, manifest: manifest, directory: directory)
    }

    public func prepareAudio(_ stored: Stored, epub: URL) throws -> Stored {
        try prepareAudio(stored, epub: epub, while: { true })!
    }

    public func prepareAudio(_ stored: Stored, epub: URL, while valid: @Sendable () -> Bool) throws -> Stored? {
        guard !closed else { throw Failure.closed }
        guard stored.manifest.source == .mediaOverlay else { return stored }
        guard valid() else { return nil }
        if stored.overlayAudio != nil {
            return try promote(stored, while: valid) ? stored : nil
        }
        let archive: ComicArchive
        do {
            archive = try ComicArchive(file: epub)
        } catch {
            throw Failure.audio("This EPUB's archive couldn't be read to prepare its narration.")
        }
        defer { archive.close() }
        var names: [String] = []
        for (index, track) in stored.manifest.audio.enumerated() {
            guard !closed else { throw Failure.closed }
            guard valid() else { return nil }
            guard let href = track.href else { throw Failure.audio("Unexpected narration entry.") }
            let name = String(format: "audio-%03d", index) + "." + Self.fileExtension(href)
            let target = stored.directory.appendingPathComponent(name)
            if Self.size(of: target) != track.sizeBytes {
                do {
                    let copied = try archive.copyEntry(href, to: target, maxBytes: max(track.sizeBytes, 0))
                    guard copied == track.sizeBytes else {
                        try? files.removeItem(at: target)
                        throw Failure.audio("A narration file in this EPUB isn't the size its manifest says.")
                    }
                } catch let error as Failure {
                    throw error
                } catch ArchiveEntryError.unwritable {
                    throw Failure.storage
                } catch {
                    throw Failure.audio("A narration file in this EPUB is missing or damaged.")
                }
            }
            names.append(name)
        }
        var bundle = stored.bundle
        bundle.audioFiles = names
        bundle.audioComplete = true
        guard valid() else { return nil }
        do {
            try JSONEncoder().encode(bundle).write(to: stored.directory.appendingPathComponent("bundle.json"), options: .atomic)
        } catch {
            throw Failure.storage
        }
        let complete = Stored(bundle: bundle, manifest: stored.manifest, directory: stored.directory)
        return try promote(complete, while: valid) ? complete : nil
    }

    public func promote(_ stored: Stored) throws {
        _ = try promote(stored, while: { true })
    }

    @discardableResult
    public func promote(_ stored: Stored, while valid: @Sendable () -> Bool) throws -> Bool {
        guard !closed else { throw Failure.closed }
        guard valid() else { return false }
        let book = folder(stored.bundle.publicationId)
        do {
            try JSONEncoder().encode(["generation": stored.bundle.generation]).write(to: book.appendingPathComponent("current.json"), options: .atomic)
        } catch {
            throw Failure.storage
        }
        let others = (try? files.contentsOfDirectory(at: book, includingPropertiesForKeys: nil)) ?? []
        for other in others where other.lastPathComponent != stored.bundle.generation && other.lastPathComponent != "current.json" {
            try? files.removeItem(at: other)
        }
        return true
    }

    public func remove(_ publicationId: String, while valid: @Sendable () -> Bool = { true }) {
        guard valid() else { return }
        try? files.removeItem(at: folder(publicationId))
    }

    public func discardPending(_ publicationId: String, while valid: @Sendable () -> Bool = { true }) {
        guard valid() else { return }
        let book = folder(publicationId)
        guard let current = currentGeneration(publicationId) else {
            try? files.removeItem(at: book)
            return
        }
        let entries = (try? files.contentsOfDirectory(at: book, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent != current && entry.lastPathComponent != "current.json" {
            try? files.removeItem(at: entry)
        }
    }

    public func trim(keeping limit: Int, except publicationId: String? = nil) {
        let books = ((try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { publicationId == nil || $0.lastPathComponent != folder(publicationId!).lastPathComponent }
            .sorted { modified($0) > modified($1) }
        for book in books.dropFirst(max(0, limit)) { try? files.removeItem(at: book) }
    }

    private func modified(_ url: URL) -> Date {
        (try? url.appendingPathComponent("current.json").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).flatMap { $0 } ?? .distantPast
    }

    private func excludeFromBackup(_ url: URL) {
        #if os(iOS)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
        #endif
    }

    static func size(of url: URL) -> Int64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.seekToEnd()).map(Int64.init)
    }

    static func fileExtension(_ href: String) -> String {
        let ext = (href as NSString).pathExtension.lowercased()
        return (1 ... 5).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? ext : "audio"
    }
}

public enum ReadAlongFetch {
    public static func manifest(
        _ summary: ReadAlongSummary,
        ebookAssetId: String,
        publicationId: String,
        server: ServerAddress,
        transport: HTTPTransport,
        authorize: @Sendable (URL) -> URLRequest,
        scratch: URL
    ) async throws -> (data: Data, manifest: ReadAlongManifest) {
        guard summary.isAvailable, let reference = summary.manifestUrl, let url = server.resolve(reference), server.contains(url) else {
            throw ReadAlongError.unusable("This book's read-along data isn't on your server.")
        }
        var request = authorize(url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let response: HTTPURLResponse
        let body: Data?
        do {
            (response, body) = try await BoundedFetch.fetch(transport, request, scratch: scratch, limit: ReadAlongManifest.maxBytes)
        } catch is BoundedFetch.TooLarge {
            throw ReadAlongError.unusable("This read-along data is too large.")
        }
        switch response.statusCode {
        case 200:
            guard let body else { throw APIError.protocolError }
            let manifest = try ReadAlongManifest.parse(body, ebookAssetId: ebookAssetId, generation: summary.generation, publicationId: publicationId, server: server)
            return (body, manifest)
        case 404: throw ReadAlongError.unaligned(nil)
        case 409: throw ReadAlongError.stale(nil)
        case 422: throw ReadAlongError.invalid(nil)
        case 410: throw ReadAlongError.changed
        case 401: throw APIError.unauthorized
        case 403: throw APIError.forbidden
        case 500 ..< 600: throw APIError.server(response.statusCode)
        default: throw APIError.protocolError
        }
    }
}
