import Foundation

public enum ReaderFormat: String, Codable, CaseIterable, Sendable {
    case epub, pdf, cbz

    public static let header = "X-Shelfarr-Reader-Formats"
    public static let declared = "epub,pdf,cbz"

    public static let pdfMediaType = "application/pdf"
    public static let cbzMediaType = "application/vnd.comicbook+zip"
    public static let maxPDFBytes: Int64 = 500 << 20
    public static let maxCBZBytes: Int64 = 2 << 30

    public var isFixedLayout: Bool { self != .epub }

    public var label: String {
        switch self {
        case .epub: return "EPUB"
        case .pdf: return "PDF"
        case .cbz: return "Comic (CBZ)"
        }
    }
}

public enum FormatDecision: Equatable, Sendable {
    case open(ReaderFormat)
    case ask([ReaderFormat])
    case savedFormatUnavailable(saved: ReaderFormat, alternatives: [ReaderFormat])

    public static func decide(
        publication: Publication,
        placeAssetId: String?,
        readyDownload: ReaderFormat?,
        local: Set<ReaderFormat>,
        offline: Bool
    ) -> FormatDecision? {
        let formats = publication.readerFormats
        guard !formats.isEmpty else { return nil }
        let suggested = suggestedOrder(publication).filter(formats.contains)
        if let placeAssetId, let saved = publication.readableAssets.first(where: { $0.id == placeAssetId })?.readerFormat {
            if offline, !local.contains(saved) {
                let alternatives = suggested.filter { $0 != saved && local.contains($0) }
                if !alternatives.isEmpty { return .savedFormatUnavailable(saved: saved, alternatives: alternatives) }
            }
            return .open(saved)
        }
        if let readyDownload, formats.contains(readyDownload) { return .open(readyDownload) }
        if formats.count == 1 { return .open(formats[0]) }
        if offline {
            let here = suggested.filter(local.contains)
            if here.count == 1 { return .open(here[0]) }
            if !here.isEmpty { return .ask(here) }
        }
        return .ask(suggested)
    }

    public static func suggestedOrder(_ publication: Publication) -> [ReaderFormat] {
        publication.isGraphic ? [.cbz, .pdf, .epub] : [.epub, .pdf, .cbz]
    }
}

public enum PDFSniff {
    public static let window = 1024

    public static func hasHeader(_ head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(window))
        let marker = Array("%PDF-".utf8)
        guard bytes.count >= marker.count + 3 else { return false }
        for start in 0 ... bytes.count - marker.count - 3 where Array(bytes[start ..< start + marker.count]) == marker {
            let version = bytes[(start + marker.count)...]
            let digits = Array(version.prefix(3))
            if digits.count == 3, (0x30 ... 0x39).contains(digits[0]), digits[1] == 0x2E, (0x30 ... 0x39).contains(digits[2]) {
                return true
            }
        }
        return false
    }

    public static func hasHeader(file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return hasHeader((try? handle.read(upToCount: window)) ?? Data())
    }
}
