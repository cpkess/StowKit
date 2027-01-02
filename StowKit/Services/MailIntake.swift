import Foundation
import AppKit
import CryptoKit
import CoreGraphics
import ImageIO

struct MailIntake {
    struct Attachment {
        let name: String
        let data: Data
        let fingerprint: String
    }
    struct Issue: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    // Read only a dedicated top-level mailbox. No user or message text becomes script code.
    static let script = """
    using terms from application "Mail"
        on run
            with timeout of 30 seconds
                tell application "Mail"
                    set targets to {}
                    repeat with a in accounts
                        repeat with b in (mailboxes of a whose name is "StowKit")
                            set end of targets to contents of b
                        end repeat
                    end repeat
                    if (count targets) is not 1 then return "mailbox"
                    set boxRef to item 1 of targets
                    set keys to id of messages of boxRef
                    return keys
                end tell
            end timeout
        end run
    end using terms from
    """

    static func messageScript(_ id: Int32) -> String {
        script.replacingOccurrences(of: "set keys to id of messages of boxRef", with:
            "set keys to source of (first message of boxRef whose id is \(id))")
    }

    static func execute(_ source: String) throws -> NSAppleEventDescriptor {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { throw Issue("Couldn’t prepare the Mail check.") }
        let result = script.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 { throw Issue("Allow StowKit to access Mail in System Settings → Privacy & Security → Automation.") }
            throw Issue("Mail couldn’t read the mailbox (\(code)). Open Mail and check that messages are downloaded.")
        }
        if result.descriptorType != typeAEList && result.stringValue == "mailbox" { throw Issue("Create one top-level mailbox named StowKit in a Mail account.") }
        return result
    }

    // Parse only explicitly attached, base64-encoded PDF and image MIME parts.
    // Never use the sender's filenames to construct paths.
    static func attachments(_ raw: String) throws -> [Attachment] {
        guard raw.utf8.count <= 48_000_000 else { throw Issue("A message exceeds 48 MB. Save its attachments manually.") }
        var found = [Attachment]()
        func parse(_ text: String, depth: Int) throws {
            guard depth <= 8, let divider = text.range(of: "\n\n") else { throw Issue("Incomplete message. Download it in Mail and retry.") }
            let headers = String(text[..<divider.lowerBound]).replacingOccurrences(of: "\n[ \t]+", with: " ", options: .regularExpression)
            guard headers.utf8.count < 128_000 else { throw Issue("Unsupported message headers.") }
            let body = String(text[divider.upperBound...])
            func header(_ name: String) -> String {
                guard let line = headers.split(separator: "\n").first(where: { $0.lowercased().hasPrefix(name + ":") }) else { return "" }
                return line.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
            }
            let type = header("content-type")
            if type.lowercased().hasPrefix("multipart/") {
                guard let match = type.range(of: #"(?i)(?:^|;)\s*boundary\s*=\s*("[^"]+"|[^;\s]+)"#, options: .regularExpression),
                      let equal = type[match].firstIndex(of: "=") else { throw Issue("Missing email boundary.") }
                let boundary = "--" + type[type.index(after: equal)..<match.upperBound].trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
                var start: String.Index?
                for line in body.split(separator: "\n", omittingEmptySubsequences: false) where line.hasPrefix(boundary) {
                    let marker = line.trimmingCharacters(in: .whitespaces)
                    guard marker == boundary || marker == boundary + "--" else { continue }
                    if let start { try parse(String(body[start..<line.startIndex]), depth: depth+1) }
                    if marker == boundary + "--" { return }
                    start = line.endIndex < body.endIndex ? body.index(after: line.endIndex) : line.endIndex
                }
                throw Issue("Incomplete email. Download the full message in Mail.")
            }
            let disposition = header("content-disposition").lowercased()
            let mime = type.components(separatedBy: ";")[0].lowercased().trimmingCharacters(in: .whitespaces)
            let formats = ["application/pdf":"pdf", "image/png":"png", "image/jpeg":"jpg", "image/heic":"heic"]
            guard let ext = formats[mime], disposition.hasPrefix("attachment") || (mime == "application/pdf" && !disposition.hasPrefix("inline")) else { return }
            guard found.count < 50, header("content-transfer-encoding").lowercased() == "base64",
                  let data = Data(base64Encoded: body.filter { !$0.isWhitespace }), !data.isEmpty else {
                throw Issue("Unsupported or incomplete attachment. Save the file manually from Mail.")
            }
            if ext == "pdf" {
                guard let provider = CGDataProvider(data: data as CFData), CGPDFDocument(provider) != nil else { throw Issue("An attached PDF could not be read.") }
            } else {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
                      let actual = CGImageSourceGetType(source) as String?,
                      actual == ["jpg":"public.jpeg", "png":"public.png", "heic":"public.heic"][ext] else { throw Issue("An attached image could not be read.") }
            }
            let digest = PortableMetadata.fingerprint(data)
            found.append(Attachment(name: "Mail attachment \(digest.prefix(12)).\(ext)", data: data, fingerprint: digest))
        }
        try parse(raw.replacingOccurrences(of: "\r\n", with: "\n"), depth: 0)
        return found
    }

    static func stage(_ attachment: Attachment, in folder: URL) throws {
        let target = folder.appendingPathComponent(attachment.name)
        if FileManager.default.fileExists(atPath: target.path) {
            guard try MetadataRecovery.digest(target) == attachment.fingerprint else { throw ArchiveError.changedSource }
            return
        }
        let tmp = folder.appendingPathComponent(".mail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try attachment.data.write(to: tmp, options: .withoutOverwriting)
        try FileManager.default.moveItem(at: tmp, to: target)
    }
}


extension MailIntake {
    actor Reader {
        func deliver(_ item: Attachment, to folder: URL) throws {
            try Task.checkCancellation()
            try stage(item, in: folder)
        }
        func messages() throws -> [Int32] {
            let result = try execute(script)
            guard result.descriptorType == typeAEList else { throw Issue("Couldn’t list Mail messages.") }
            return (0..<result.numberOfItems).compactMap { result.atIndex($0 + 1)?.int32Value }
        }
        func read(_ id: Int32) throws -> [Attachment] {
            guard let text = try execute(messageScript(id)).stringValue else { throw Issue("Download the message in Mail.") }
            return try attachments(text)
        }
    }
}
