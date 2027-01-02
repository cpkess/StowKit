import Foundation
import PDFKit
import ImageIO
import UniformTypeIdentifiers

struct ScanPage: Identifiable, Sendable {
    let id = UUID()
    let source: UUID
    let label: String
    let index: Int
    let preview: Data
    let likelyBlank: Bool
    var turns = 0
    var included = true
    var splitBefore = false

    static func groups(_ pages: [Self]) -> [[Self]] {
        var result: [[Self]] = []
        var boundary = false
        for page in pages {
            boundary = boundary || page.splitBefore
            guard page.included else { continue }
            if result.isEmpty || boundary { result.append([]) }
            result[result.count - 1].append(page)
            boundary = false
        }
        return result
    }
}

enum ScanEditError: LocalizedError {
    case protectedPDF, tooLarge, invalid
    var errorDescription: String? {
        switch self {
        case .protectedPDF: "Choose ordinary PDFs. Signed, encrypted and form PDFs can’t be rearranged here."
        case .tooLarge: "Choose up to 200 pages at a time."
        case .invalid: "Choose at least one readable PDF page."
        }
    }
}

/// All parsing and writing stays on this actor. Originals are opened read-only.
actor PDFWorkspace {
    private var sources: [UUID: (URL, String)] = [:]

    func load(_ documents: [HouseholdDocument], storage: DocumentStorageManager) async throws -> [ScanPage] {
        var pages = [ScanPage]()
        var urls: [UUID: (URL, String)] = [:]
        for doc in documents {
            try Task.checkCancellation()
            guard !doc.isImage, doc.trashedAt == nil else { throw ScanEditError.invalid }
            let file = try await storage.localOriginal(for: doc)
            guard try await storage.hash(file) == doc.contentHash else { throw ArchiveError.changedSource }
            guard !PortableMetadata.isProtected(file) else { throw ScanEditError.protectedPDF }
            guard let pdf = CGPDFDocument(file as CFURL), !pdf.isEncrypted, pdf.numberOfPages > 0 else { throw ScanEditError.invalid }
            guard pdf.numberOfPages <= 200 - pages.count else { throw ScanEditError.tooLarge }
            urls[doc.id] = (file, doc.contentHash)
            for i in 0..<pdf.numberOfPages {
                try Task.checkCancellation()
                guard let page = pdf.page(at: i + 1) else { throw ScanEditError.invalid }
                let (data, blank) = try autoreleasepool { try Self.thumbnail(page) }
                pages.append(ScanPage(source: doc.id, label: doc.originalFilename, index: i, preview: data, likelyBlank: blank))
            }
        }
        guard !pages.isEmpty else { throw ScanEditError.invalid }
        sources = urls
        return pages
    }

    private static func thumbnail(_ page: CGPDFPage) throws -> (Data, Bool) {
        let box = page.getBoxRect(.cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width >= 1, box.height >= 1 else { throw ScanEditError.invalid }
        let scale = 640 / max(box.width, box.height)
        let rotated = abs(page.rotationAngle) % 180 == 90
        let w = max(1, Int((rotated ? box.height : box.width) * scale))
        let h = max(1, Int((rotated ? box.width : box.height) * scale))
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { throw ScanEditError.invalid }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        let bytes = NSMutableData()
        guard let image = context.makeImage(), let memory = context.data,
              let dest = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else { throw ScanEditError.invalid }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ScanEditError.invalid }
        let pixels = memory.assumingMemoryBound(to: UInt8.self)
        var ink = 0
        for i in 0..<(w*h) where pixels[i] < 220 { ink += 1 }
        return (bytes as Data, ink < max(1, w*h/2000))
    }

    func write(_ pages: [ScanPage], title: String, into directory: URL) throws -> [URL] {
        let groups = ScanPage.groups(pages)
        guard !groups.isEmpty else { throw ScanEditError.invalid }
        var pdfs = [UUID: PDFDocument]()
        for (id, source) in sources {
            try Task.checkCancellation()
            guard try MetadataRecovery.digest(source.0) == source.1,
                  let pdf = PDFDocument(url: source.0), !pdf.isEncrypted else { throw ArchiveError.changedSource }
            pdfs[id] = pdf
        }
        var base = ArchiveExporter.safe(title)
        if base.lowercased().hasSuffix(".pdf") { base.removeLast(4) }
        while base.utf8.count > 200 { base.removeLast() }
        if base.isEmpty { base = "Scan" }
        var files = [URL]()
        for (offset, group) in groups.enumerated() {
            try autoreleasepool {
                let result = PDFDocument()
                for item in group {
                    try Task.checkCancellation()
                    guard let page = pdfs[item.source]?.page(at: item.index)?.copy() as? PDFPage else { throw ScanEditError.invalid }
                    page.rotation = (page.rotation + 90 * item.turns) % 360
                    result.insert(page, at: result.pageCount)
                }
                let name = groups.count == 1 ? base : "\(base) \(offset + 1)"
                let file = directory.appendingPathComponent(name + ".pdf")
                guard let data = result.dataRepresentation() else { throw ScanEditError.invalid }
                try data.write(to: file, options: .withoutOverwriting)
                guard PDFDocument(url: file)?.pageCount == group.count else { throw ScanEditError.invalid }
                files.append(file)
            }
        }
        return files
    }
}
