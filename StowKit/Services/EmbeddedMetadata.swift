import Foundation
import CoreGraphics
import ImageIO

/// Only make reversible additions. Existing XMP, complex PDF catalogs, signatures and
/// unsupported encodings are sidecar cases. Never redraw pages or transcode images.
enum EmbeddedMetadata {
    static let limit = 64 * 1024 * 1024
    private static let jpegHeader = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let pngHeader = Data("XML:com.adobe.xmp\0\0\0\0\0".utf8)
    private static let png = Data([137,80,78,71,13,10,26,10])
    private static let pdfMarker = Data("\n%docmeta-xmp-1\n".utf8)
    private static let packetEnd = Data("<?xpacket end=\"w\"?>".utf8)

    // An atomic rename can replace a read-only file in a writable directory.
    // Also avoid stripping Finder tags when replacing a document.
    static func canReplace(_ url: URL) -> Bool {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.isWritableKey, .tagNamesKey, .isSymbolicLinkKey]),
              values.isWritable == true, values.isSymbolicLink != true else { return false }
        return values.tagNames?.isEmpty != false
    }

    static func load(_ url: URL) -> Data? {
        guard let stamp = try? InboxFiles.Stamp(url), stamp.size <= limit else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    static func embed(_ original: Data, packet: Data) -> Data? {
        guard original.count + packet.count + 4096 < limit, original.range(of: Data("adobe:ns:meta/".utf8)) == nil,
              original.range(of: Data("<?xpacket".utf8)) == nil else { return nil }
        if original.starts(with: Data("%PDF-".utf8)) {
            return pdf(original, packet: packet)
        }
        var output = original
        if original.starts(with: [0xff,0xd8,0xff]), original.last == 0xd9,
           original.range(of: jpegHeader) == nil, original.range(of: Data("jumb".utf8)) == nil {
            let length = 2 + jpegHeader.count + packet.count
            guard length <= 65535 else { return nil }
            // Keep the required JFIF/Exif header first.
            guard let offset = jpegOffset(original) else { return nil }
            output.insert(contentsOf: Data([0xff,0xe1,UInt8(length >> 8),UInt8(length & 255)]) + jpegHeader + packet, at: offset)
        } else if original.starts(with: png), original.count > 45, original[12..<16] == Data("IHDR".utf8),
                  original.range(of: Data("XML:com.adobe.xmp".utf8)) == nil, original.range(of: Data("caBX".utf8)) == nil {
            let payload = pngHeader + packet
            let chunk = Data("iTXt".utf8) + payload
            var crc = UInt32.max
            for b in chunk {
                crc ^= UInt32(b)
                for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
            }
            output.insert(contentsOf: bytes(UInt32(payload.count)) + chunk + bytes(~crc), at: 33)
        } else { return nil }
        guard let image = CGImageSourceCreateWithData(output as CFData, nil),
              CGImageSourceGetCount(image) == 1,
              CGImageSourceGetStatus(image) == .statusComplete,
              let metadata = CGImageSourceCopyMetadataAtIndex(image, 0, nil),
              let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag],
              tags.contains(where: { CGImageMetadataTagCopyNamespace($0) as String? == PortableMetadata.namespace }) else { return nil }
        return output
    }

    private static func jpegOffset(_ data: Data) -> Int? {
        var offset = 2
        while offset + 4 < data.count && data[offset] == 0xff &&
                (data[offset + 1] == 0xe0 || (data[offset + 1] == 0xe1 && data[(offset + 4)...].starts(with: Data("Exif\0\0".utf8)))) {
            let length = Int(data[offset+2]) * 256 + Int(data[offset+3])
            guard length >= 2 else { return nil }
            offset += 2 + length
        }
        return offset + 4 < data.count && data[offset] == 0xff ? offset : nil
    }

    private static func bytes(_ x: UInt32) -> Data {
        withUnsafeBytes(of: x.bigEndian) { Data($0) }
    }

    /// A packet's claimed digest alone never establishes identity. Remove only a recognized
    /// insertion, then reproduce the entire input from the recovered bytes before accepting it.
    static func recover(_ input: Data) -> (original: Data, metadata: PortableMetadata)? {
        guard input.count <= limit, let begin = input.range(of: Data("<?xpacket begin=".utf8)),
              let end = input.range(of: packetEnd, in: begin.lowerBound..<input.endIndex),
              end.upperBound - begin.lowerBound <= PortableMetadata.limit else { return nil }
        let packet = input.subdata(in: begin.lowerBound..<end.upperBound)
        guard let info = PortableMetadata.read(packet), info.isManaged, (try? info.packet()) == packet else { return nil }
        var original = input
        if input.starts(with: Data("%PDF-".utf8)), let marker = input.range(of: pdfMarker) {
            original = Data(input.prefix(marker.lowerBound))
        } else if input.starts(with: png), begin.lowerBound == 33 + 8 + pngHeader.count,
                  end.upperBound + 4 <= input.count {
            original.removeSubrange(33..<(end.upperBound + 4))
        } else if input.starts(with: [0xff,0xd8]), let offset = jpegOffset(input),
                  begin.lowerBound == offset + 4 + jpegHeader.count {
            original.removeSubrange(offset..<end.upperBound)
        } else { return nil }
        guard PortableMetadata.fingerprint(original) == info.hash,
              embed(original, packet: packet) == input else { return nil }
        return (original, info)
    }

    /// Append a classic incremental update only for a plain, single-revision page tree.
    /// The prior catalog must contain exactly the two entries copied here.
    private static func pdf(_ original: Data, packet: Data) -> Data? {
        func open(_ bytes: Data) -> CGPDFDocument? {
            guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
            return CGPDFDocument(provider)
        }
        guard let document = open(original), !document.isEncrypted, let catalog = document.catalog,
              CGPDFDictionaryGetCount(catalog) == 2,
              !["/Sig","/ByteRange","/DocMDP","/AcroForm","/Encrypt","/Prev","/ObjStm","/Metadata","/Linearized","/XRefStm","/Perms","/DSS","/C2PA"].contains(where: { original.range(of: Data($0.utf8)) != nil }),
              original.range(of: pdfMarker) == nil else { return nil }
        let tail = String(decoding: original.suffix(4096), as: UTF8.self)
        func matches(_ pattern: String, _ value: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
            return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: value).map { String(value[$0]) } ?? "" }
        }
        guard let trailer = matches(#"trailer\s*<<\s*/Size\s+([0-9]{1,7})\s*/Root\s+([0-9]{1,7})\s+0\s+R\s*((?:/Info\s+[0-9]+\s+0\s+R\s*)?(?:/ID\s*\[\s*<[a-fA-F0-9]+>\s*<[a-fA-F0-9]+>\s*\]\s*)?)>>\s*startxref\s+([0-9]{1,9})\s*%%EOF\s*\z"#, tail),
              let size = Int(trailer[1]), let root = Int(trailer[2]), let xref = Int(trailer[4]),
              root > 0, root < size, size <= 100_000, xref < original.count,
              original[xref...].starts(with: Data("xref".utf8)) else { return nil }
        let table = String(decoding: original[xref...].prefix(2_200_000), as: UTF8.self)
            .split(whereSeparator: \.isNewline)
        guard table.count > 2 + size, table[1].split(separator: " ").map(String.init) == ["0", String(size)],
              let offset = Int(table[root + 2].prefix(10)), offset >= 0, offset < xref,
              let object = matches(#"^([0-9]+)\s+0\s+obj\s*<<\s*/Type\s*/Catalog\s*/Pages\s+([0-9]+)\s+0\s+R\s*>>\s*endobj"#,
                                   String(decoding: original[offset...].prefix(300), as: UTF8.self)),
              object[1] == trailer[2] else { return nil }
        var result = original + pdfMarker
        let metadataOffset = result.count
        result += Data("\(size) 0 obj\n<< /Type /Metadata /Subtype /XML /Length \(packet.count) >>\nstream\n".utf8)
        result += packet + Data("\nendstream\nendobj\n".utf8)
        let catalogOffset = result.count
        result += Data("\(root) 0 obj\n<< /Type /Catalog /Pages \(object[2]) 0 R /Metadata \(size) 0 R >>\nendobj\n".utf8)
        let next = result.count
        func entry(_ offset: Int) -> String { String(format: "%010d 00000 n \n", offset) }
        result += Data("xref\n\(root) 1\n\(entry(catalogOffset))\(size) 1\n\(entry(metadataOffset))trailer\n<< /Size \(size + 1) /Root \(root) 0 R \(trailer[3]) /Prev \(xref) >>\nstartxref\n\(next)\n%%EOF\n".utf8)
        var stream: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard let check = open(result), check.numberOfPages == document.numberOfPages,
              let updated = check.catalog, CGPDFDictionaryGetStream(updated, "Metadata", &stream),
              let stream, let copy = CGPDFStreamCopyData(stream, &format), copy as Data == packet else { return nil }
        return result
    }
}
