import Foundation
import CoreGraphics
import Vision
import ImageIO

/// Compare independent reads rather than concatenating guesses. All transformations
/// are on a transient raster. Neither originals nor processed files are rewritten.
enum ScanRecognition {
    struct Reading {
        let text: String
        let confidence: Double
        let score: Double
        let weak: Bool

        init(_ raw: String, confidence: Double) {
            let normalized = TextNormalization.normalize(raw)
            let words = TextQuality.words(in: normalized)
            let share = TextQuality.readableShare(normalized)
            let letters = normalized.filter { $0.isLetter || $0.isNumber }.count
            let substantial = words.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            let distinct = Set(substantial.map { $0.lowercased() }).count
            let nonLatin = normalized.unicodeScalars.lazy.filter { $0.value > 0x2ff && CharacterSet.letters.contains($0) }.count
            let international = nonLatin >= 12 && nonLatin * 2 > letters
            let quality = international ? 0.85 : share
            let strength = international ? Double(letters) / 4 : Double(distinct) + 0.25 * Double(substantial.count)
            self.text = normalized
            self.confidence = confidence
            self.score = (strength + min(Double(letters), 5000) / 25) * (0.18 + quality * quality) * (0.5 + confidence)
            self.weak = confidence < 0.55 || (international ? letters < 32 :
                words.count < TextQuality.scannedPageMinimumWords || share < 0.62 || distinct < 5)
        }
    }
    private struct Line {
        let text: String
        let box: CGRect
        let confidence: Double
    }

    private static func lines(_ image: CGImage, level: VNRequestTextRecognitionLevel,
                              orientation: CGImagePropertyOrientation = .up, correction: Bool = true) throws -> [Line] {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = correction
        request.automaticallyDetectsLanguage = level == .accurate
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let top = observation.topCandidates(1).first else { return nil }
            return Line(text: top.string, box: observation.boundingBox, confidence: Double(top.confidence))
        }
    }

    private static func assemble(_ lines: [Line]) -> Reading {
        // Merge fragments on the same baseline so labels, invoice rows and
        // amounts keep their visual association across the page.
        var rows: [[Line]] = []
        var weight = 0, confidence = 0.0
        for line in lines.sorted(by: { $0.box.midY > $1.box.midY }) {
            let length = max(1, line.text.count)
            weight += length
            confidence += Double(length) * line.confidence
            if let first = rows.last?.first, abs(first.box.midY - line.box.midY) < min(first.box.height, line.box.height) * 0.48 {
                rows[rows.count - 1].append(line)
            } else { rows.append([line]) }
        }
        let text = rows.map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: "  ") }.joined(separator: "\n")
        return Reading(text, confidence: confidence / Double(max(1, weight)))
    }

    /// Stretch the useful luminance range (including faded ink), brighten
    /// dark paper and enlarge small scans. Cap memory on large photographs.
    static func enhanced(_ image: CGImage) -> CGImage? {
        let scale = min(2, 3000 / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let memory = context.data else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(gray: 1, alpha: 1)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.fill(bounds)
        context.draw(image, in: bounds)
        let pixels = memory.assumingMemoryBound(to: UInt8.self)
        let count = width * height
        var bins = [Int](repeating: 0, count: 256)
        for i in stride(from: 0, to: count, by: 3) { bins[Int(pixels[i])] += 1 }
        func percentile(_ target: Int) -> Int {
            var sum = 0
            for i in bins.indices { sum += bins[i]; if sum > target { return i } }
            return 255
        }
        let low = percentile(count / 3000), high = percentile(count / 3 - count / 3000 - 1)
        guard high - low >= 5 else { return nil }
        let inverted = percentile(count / 6) < (low + high) / 2
        let lookup = (0...255).map { value -> UInt8 in
            let stretched = min(255, max(0, (value - low) * 255 / (high - low)))
            return UInt8(inverted ? 255 - stretched : stretched)
        }
        for i in 0..<count { pixels[i] = lookup[Int(pixels[i])] }
        return context.makeImage()
    }

    private static func strips(_ image: CGImage, level: VNRequestTextRecognitionLevel) throws -> Reading {
        let middle = image.height / 2, padding = max(1, image.height / 15)
        var result: [Line] = []
        for top in [true, false] {
            let start = top ? 0 : middle - padding, end = top ? middle + padding : image.height
            guard let crop = image.cropping(to: CGRect(x: 0, y: start, width: image.width, height: end - start)) else { continue }
            for line in try lines(crop, level: level, correction: false) {
                let center = Double(start) + (1 - line.box.midY) * Double(crop.height)
                guard (center < Double(middle)) == top else { continue }
                let height = line.box.height * Double(crop.height) / Double(image.height)
                let box = CGRect(x: line.box.minX, y: 1 - center / Double(image.height) - height / 2,
                                 width: line.box.width, height: height)
                result.append(Line(text: line.text, box: box, confidence: line.confidence))
            }
        }
        return assemble(result)
    }

    @available(macOS 26, *)
    static func layout(_ image: CGImage) async throws -> Reading {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.automaticallyDetectLanguage = true
        request.textRecognitionOptions.minimumTextHeightFraction = 0.003
        let pages = try await request.perform(on: image)
        let text = pages.map { $0.document.text.transcript }.joined(separator: "\n")
        return Reading(text, confidence: Double(pages.first?.confidence ?? 0))
    }

    static func read(_ image: CGImage) async throws -> Reading {
        var best: Reading?
        var accurate = true
        func consider(_ candidate: Reading) {
            if let old = best, (!old.weak && candidate.weak) ||
                (old.weak == candidate.weak && candidate.score <= old.score * 1.04) { return }
            best = candidate
        }
        do { consider(try assemble(lines(image, level: .accurate))) }
        catch { try Task.checkCancellation(); accurate = false }
        if let best, !best.weak { return best }
        if #available(macOS 26, *), let structured = try? await layout(image) {
            consider(structured)
            if let best, !best.weak { return best }
        }
        if let fallback = try? lines(image, level: .fast) { consider(assemble(fallback)) }
        try Task.checkCancellation()
        if let best, !best.weak { return best }
        guard let adjusted = autoreleasepool(invoking: { enhanced(image) }) else {
            if let best { return best }
            throw ProcessingError.unreadablePage
        }
        var level: VNRequestTextRecognitionLevel = accurate ? .accurate : .fast
        do { consider(assemble(try lines(adjusted, level: level, correction: false))) }
        catch {
            try Task.checkCancellation()
            accurate = false
            level = .fast
            if let pass = try? lines(adjusted, level: level, correction: false) { consider(assemble(pass)) }
        }
        if best?.weak != false, adjusted.height >= 1200, let pass = try? strips(adjusted, level: level) { consider(pass) }
        if best?.weak != false {
            for orientation in [CGImagePropertyOrientation.right, .left, .down] {
                try Task.checkCancellation()
                guard let probe = try? lines(adjusted, level: .fast, orientation: orientation) else { continue }
                let candidate = assemble(probe)
                guard candidate.score > (best?.score ?? 0) * 1.2 else { continue }
                consider(candidate)
                if accurate, let result = try? lines(adjusted, level: .accurate, orientation: orientation) { consider(assemble(result)) }
                if best?.weak == false { break }
            }
        }
        try Task.checkCancellation()
        guard let best else { throw ProcessingError.unreadablePage }
        return best
    }
}
