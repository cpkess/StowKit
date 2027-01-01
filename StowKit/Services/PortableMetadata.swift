import Foundation
import CryptoKit
import CoreGraphics

struct FilingOptions: Codable, Equatable, Sendable {
    enum Storage: String, Codable, CaseIterable {
        case automatic = "Automatic"
        case sidecar = "Always use sidecars"
        case database = "Database only"
    }
    var storage: Storage = .automatic
    var byCollection = true
    var includeSummary = false
    var includeProtected = false

    func folder(for document: HouseholdDocument, protected: Bool) -> String? {
        guard byCollection else { return nil }
        if protected && (!includeProtected || storage == .database) { return "Protected" }
        guard let first = document.collections.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }).first else { return "Unfiled" }
        var safe = ArchiveExporter.safe(first)
        safe.removeAll { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
        while safe.utf8.count > 220 { safe.removeLast() }
        return safe.isEmpty || safe.hasPrefix(".") ? "Unfiled" : safe
    }
}

/// The UUID identifies the format, not a product. Prefixes can change without changing the schema.
struct PortableMetadata: Equatable, Codable, Sendable {
    static let namespace = "urn:uuid:50bd59ee-f5f7-4f29-a764-aba993def1e3"
    static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    static let managedFields: Set<String> = ["Title", "Correspondent", "DocumentType", "DocumentDate",
        "Tags", "Amount", "Favorite", "NeedsReview", "DueDate", "ExpirationDate", "Summary", "Entities"]
    static let limit = 512 * 1024
    let id: UUID
    let hash: String
    private(set) var fields: [String: String]
    private(set) var collections: [String]
    var hasDetails: Bool { fields["Title"] != nil }

    init(_ doc: HouseholdDocument, options: FilingOptions, protected: Bool) {
        id = doc.id
        hash = doc.contentHash
        fields = [:]
        collections = []
        guard !protected || options.includeProtected else { return }
        collections = doc.collections.sorted()
        fields = ["Title": doc.title, "Correspondent": doc.correspondent, "DocumentType": doc.documentType,
                  "DocumentDate": DocumentFacts.dayString(doc.documentDate), "Tags": doc.tags,
                  "Amount": doc.amount, "Favorite": String(doc.favorite), "NeedsReview": String(doc.needsReview)]
        fields["DueDate"] = doc.dueDate.map(DocumentFacts.dayString)
        fields["ExpirationDate"] = doc.expiresAt.map(DocumentFacts.dayString)
        if options.includeSummary { fields["Summary"] = doc.summary; fields["Entities"] = doc.entities }
    }

    func apply(to doc: inout HouseholdDocument) {
        guard hasDetails, doc.contentHash == hash else { return }
        doc.title = fields["Title"] ?? doc.title
        doc.correspondent = fields["Correspondent"] ?? doc.correspondent
        doc.documentType = fields["DocumentType"] ?? doc.documentType
        doc.documentDate = fields["DocumentDate"].flatMap(DocumentFacts.date) ?? doc.documentDate
        doc.dueDate = fields["DueDate"].flatMap(DocumentFacts.date)
        doc.expiresAt = fields["ExpirationDate"].flatMap(DocumentFacts.date)
        doc.tags = fields["Tags"] ?? doc.tags
        doc.amount = fields["Amount"] ?? doc.amount
        doc.summary = fields["Summary"] ?? doc.summary
        doc.entities = fields["Entities"] ?? doc.entities
        doc.collections = Set(collections)
        doc.favorite = fields["Favorite"] == "true"
        doc.needsReview = fields["NeedsReview"] != "false"
    }

    func packet() throws -> Data {
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\r", with: "&#13;")
        }
        var values = fields
        values["SchemaVersion"] = "1"
        values["DocumentID"] = id.uuidString
        values["OriginalSHA256"] = hash
        var text = """
        <?xpacket begin="\u{feff}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="\(Self.rdf)">
        <rdf:Description rdf:about="" xmlns:docmeta="\(Self.namespace)">
        """
        for key in values.keys.sorted() {
            text += "\n<docmeta:\(key)>\(escaped(values[key] ?? ""))</docmeta:\(key)>"
        }
        if !collections.isEmpty {
            text += "\n<docmeta:Collections><rdf:Bag>"
            for value in collections { text += "<rdf:li>\(escaped(value))</rdf:li>" }
            text += "</rdf:Bag></docmeta:Collections>"
        }
        text += "\n</rdf:Description></rdf:RDF></x:xmpmeta>\n<?xpacket end=\"w\"?>"
        let data = Data(text.utf8)
        guard let decoded = Self.read(data), decoded == self else { throw MetadataError.unsupported }
        return data
    }

    private init(id: UUID, hash: String, fields: [String: String], collections: [String]) {
        self.id = id; self.hash = hash; self.fields = fields; self.collections = collections
    }

    static func read(_ data: Data) -> Self? {
        guard data.count <= limit, let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!"), !xml.contains("\0"), !xml.contains("<?xml"),
              let root = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]).rootElement(),
              root.localName == "xmpmeta", root.uri == "adobe:ns:meta/",
              let description = root.elements(forLocalName: "RDF", uri: rdf).first?.elements(forLocalName: "Description", uri: rdf).first else { return nil }
        var values: [String: String] = [:], names: [String] = []
        for case let node as XMLElement in description.children ?? [] where node.uri == namespace {
            guard let key = node.localName, values[key] == nil else { return nil }
            if key == "Collections" {
                guard let bag = node.elements(forLocalName: "Bag", uri: rdf).first, names.isEmpty else { return nil }
                names = bag.elements(forLocalName: "li", uri: rdf).compactMap(\.stringValue)
                guard names.count <= 128, names.allSatisfy({ !$0.isEmpty && $0.utf8.count < 1024 }) else { return nil }
            } else {
                guard !(node.children ?? []).contains(where: { $0 is XMLElement }) else { return nil }
                values[key] = node.stringValue ?? ""
            }
        }
        guard values.removeValue(forKey: "SchemaVersion") == "1",
              let id = values.removeValue(forKey: "DocumentID").flatMap(UUID.init(uuidString:)),
              let hash = values.removeValue(forKey: "OriginalSHA256"), hash.utf8.count == 64,
              hash.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return Self(id: id, hash: hash, fields: values, collections: names)
    }

    static func readSidecar(_ url: URL) throws -> (Data, Self) {
        let stamp = try InboxFiles.Stamp(url)
        guard stamp.size <= limit else { throw MetadataError.unsupported }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count == stamp.size,
              try InboxFiles.Stamp(url) == stamp, let packet = read(data) else { throw MetadataError.unsupported }
        return (data, packet)
    }

    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    var isManaged: Bool { fields.keys.allSatisfy(Self.managedFields.contains) }

    static func isProtected(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "pdf" else { return false }
        guard let pdf = CGPDFDocument(url as CFURL), !pdf.isEncrypted, let catalog = pdf.catalog else { return true }
        var item: CGPDFObjectRef?
        if ["AcroForm", "Perms", "DSS"].contains(where: { $0.withCString { CGPDFDictionaryGetObject(catalog, $0, &item) } }) { return true }
        guard let file = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? file.close() }
        var tail = Data()
        do {
            while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
                tail.append(chunk)
                if ["/ByteRange", "/Sig", "/DocMDP", "/Encrypt", "/FT /Sig"].contains(where: { tail.range(of: Data($0.utf8)) != nil }) { return true }
                tail = Data(tail.suffix(24))
            }
        } catch { return true }
        return false
    }
}

enum MetadataError: LocalizedError {
    case unsupported, mismatch, paired, missing, conflict, pending
    var errorDescription: String? {
        switch self {
        case .pending: "Still reading this document. The scan will be filed on a later check."
        case .unsupported: "The XMP file is unreadable or uses another metadata format. Both files were left in place."
        case .mismatch: "The XMP fingerprint doesn’t match the document. Check the pair before retrying."
        case .paired: "A matching XMP file already exists. Reconnect the pair in Imports."
        case .missing: "No matching document was found. The sidecar was left in place."
        case .conflict: "A file with this name already exists. Both files were kept."
        }
    }
}
