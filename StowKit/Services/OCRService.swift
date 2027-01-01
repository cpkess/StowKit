import Foundation
import PDFKit
import Vision
import ImageIO
import CoreGraphics

protocol DocumentTextExtractor: Sendable {
    func pageCount(for input: ExtractionInput) async throws -> Int
    func extractPage(for input: ExtractionInput, index: Int) async throws -> ExtractedPage
}

/// PDF parsing, rasterization, and Vision requests are confined to this background actor.
actor OCRService: DocumentTextExtractor {
    private let modelReader: any ImageTextReading
    private let settings: ReaderSettings?
    init(modelReader: any ImageTextReading = AppleImageTextReader(), settings: ReaderSettings? = nil) {
        self.modelReader = modelReader
        self.settings = settings
    }
    private var cachedID: UUID?
    private var pdf: PDFDocument?
    private var cgPDF: CGPDFDocument?

    func pageCount(for input: ExtractionInput) throws -> Int {
        try Task.checkCancellation()
        // Drop the previous document even on retries; an unavailable original may have been restored.
        cachedID = nil; pdf = nil; cgPDF = nil
        guard FileManager.default.fileExists(atPath: input.url.path) else { throw ProcessingError.missingOriginal }
        if input.isImage {
            guard let source = CGImageSourceCreateWithURL(input.url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
                throw ArchiveError.invalidDocument
            }
            return 1
        }
        guard let loaded = PDFDocument(url: input.url) else { throw ArchiveError.invalidDocument }
        guard !loaded.isLocked else { throw ProcessingError.lockedPDF }
        guard loaded.pageCount > 0 else { throw ArchiveError.invalidDocument }
        pdf = loaded
        cgPDF = CGPDFDocument(input.url as CFURL)
        cachedID = input.documentID
        return loaded.pageCount
    }

    func extractPage(for input: ExtractionInput, index: Int) async throws -> ExtractedPage {
        try await extract(input, index: index)
    }
    private func extract(_ input: ExtractionInput, index: Int) async throws -> ExtractedPage {
        try Task.checkCancellation()
        let forced = await settings?.wantsImages(input.documentID) == true
        if input.isImage {
            guard index == 0 else { throw ProcessingError.unreadablePage }
            guard let source = CGImageSourceCreateWithURL(input.url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 3800,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { throw ProcessingError.unreadablePage }
            return try await recognize(image, forced: forced)
        }
        if cachedID != input.documentID { _ = try pageCount(for: input) }
        guard let page = pdf?.page(at: index) else { throw ProcessingError.unreadablePage }
        let embedded = TextNormalization.normalize(page.string ?? "")
        if !forced && Self.hasUsableEmbeddedText(embedded) { return ExtractedPage(text: embedded, method: .embedded) }
        guard let cgPage = cgPDF?.page(at: index + 1) else { throw ProcessingError.unreadablePage }
        let image = try autoreleasepool { try Self.render(cgPage) }
        let recognized = try await recognize(image, forced: forced)
        if forced, !recognized.readByModel, Self.hasUsableEmbeddedText(embedded) { return ExtractedPage(text: embedded, method: .embedded) }
        // Sparse digital text is still useful when a blank/low-contrast raster yields no OCR.
        if !embedded.isEmpty && (recognized.text.isEmpty || (embedded.count > recognized.text.count && !TextQuality.looksUnusable(embedded))) { return ExtractedPage(text: embedded, method: .embedded) }
        return recognized
    }
    static func hasUsableEmbeddedText(_ text: String) -> Bool {
        let scalars = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        let readable = scalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        let broken = scalars.filter { $0 == "\u{FFFD}" || CharacterSet.controlCharacters.contains($0) }.count
        // Short headers alone are not evidence that a scanned page has a complete text layer.
        let words = TextQuality.words(in: text)
        if words.count >= 10 && scalars.allSatisfy({ $0.value < 768 }) &&
            (TextQuality.readableShare(text) < 0.42 || Set(words).count < 3) { return false }
        return readable >= 60 && Double(broken) / Double(max(scalars.count, 1)) < 0.02
    }
    private func recognize(_ image: CGImage, forced: Bool = false) async throws -> ExtractedPage {
        try Task.checkCancellation()
        let page: ScanRecognition.Reading
        do { page = try await ScanRecognition.read(image) }
        catch {
            try Task.checkCancellation()
            let server = await settings?.visionServer(forced: forced)
            guard modelReader.isAvailable || server != nil else { throw error }
            page = .init("", confidence: 0)
        }
        try Task.checkCancellation()
        let recognized = ExtractedPage(text: page.text, method: .ocr)
        guard page.weak || forced else { return recognized }
        if let settings, let server = await settings.visionServer(forced: forced) {
            do {
                let candidate = TextNormalization.normalize(try await server.transcribe(image))
                try Task.checkCancellation()
                if Self.reads(candidate, betterThan: page.text, requested: forced) {
                    await settings.report("Image transcribed by " + server.config.visionID, for: server.config)
                    return ExtractedPage(text: candidate, method: .ocr, readByModel: true)
                }
                await settings.report("Kept the built-in reading. The vision model did not improve it.", for: server.config)
            } catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                await settings.report("Using built-in image reading. " + ModelServer.message(error), for: server.config)
            }
        }
        guard page.weak, modelReader.isAvailable else { return recognized }
        do {
            let candidate = TextNormalization.normalize(try await modelReader.read(image))
            try Task.checkCancellation()
            if Self.reads(candidate, betterThan: page.text) {
                return ExtractedPage(text: candidate, method: .ocr, readByModel: true)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation() }
        return recognized
    }
    /// More of the page, in words a human could read. Text is never traded for less text: a model
    /// that answers a receipt with one clean word has read less of the page, not more — that
    /// happened on the owner's archive ("Dillenburg" for a page recognition read as eight words).
    static func reads(_ candidate: String, betterThan current: String, requested: Bool = false) -> Bool {
        let candidateWords = TextQuality.words(in: candidate).filter { $0.contains { $0.isLetter || $0.isNumber } }.count
        let currentWords = TextQuality.words(in: current).count
        let lower = candidate.lowercased()
        guard !["i cannot", "i can't", "i’m unable", "i am unable", "as an ai", "the image shows", "i'm sorry", "no readable text"].contains(where: lower.hasPrefix),
              candidate.utf8.count < 65_536, candidateWords >= 2 else { return false }
        guard TextQuality.readableShare(candidate) >= 0.4 || candidate.unicodeScalars.filter({ $0.value > 0x2ff && CharacterSet.letters.contains($0) }).count >= 10 else { return false }
        guard currentWords > 0 else { return true }
        guard candidateWords >= currentWords else { return false }
        let candidateShare = TextQuality.readableShare(candidate), currentShare = TextQuality.readableShare(current)
        if requested, candidateShare >= currentShare - 0.05 { return true }
        return candidateShare > currentShare + 0.1 || candidateWords >= currentWords * 2
    }
    #if DEBUG
    /// The recognition chain on one image, for tests.
    func readForTesting(_ image: CGImage) async throws -> ExtractedPage { try await recognize(image) }
    /// The exact image the recognizer is given, for `OCRDiagnostic`.
    static func renderForDiagnostic(_ page: CGPDFPage) throws -> CGImage { try render(page) }
    #endif
    private static func render(_ page: CGPDFPage) throws -> CGImage {
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { throw ProcessingError.unreadablePage }
        let rotated = abs(page.rotationAngle) % 180 == 90
        let width = rotated ? box.height : box.width
        let height = rotated ? box.width : box.height
        // Bound memory per page while retaining enough pixels for household paperwork.
        let scale = min(4.2, 3800 / max(width, height))
        let size = CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ProcessingError.unreadablePage
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { throw ProcessingError.unreadablePage }
        return image
    }
}
