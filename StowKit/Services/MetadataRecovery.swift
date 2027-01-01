import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// User-initiated, read-only discovery. Never follow links, import a sidecar as a
/// document, or trust a name or a document ID without verifying the original bytes.
enum MetadataRecovery {
    struct Report: Sendable {
        var ready: [URL] = []
        var orphans: [URL] = []
        var problems: [String] = []
    }

    static func digest(_ url: URL) throws -> String {
        let stamp = try InboxFiles.Stamp(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        guard try InboxFiles.Stamp(url) == stamp else { throw ArchiveError.changedSource }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func supported(_ file: URL) -> Bool {
        guard let type = UTType(filenameExtension: file.pathExtension) else { return false }
        return DocumentStorageManager.supportedTypes.contains { type.conforms(to: $0) }
    }

    static func scan(_ root: URL, archive: URL = DocumentStorageManager.defaultRoot) async throws -> Report {
        try InboxFiles.requireExternal(root, archive: archive)
        var result = Report()
        var stack = [root]
        let fm = FileManager.default
        while let folder = stack.popLast() {
            try Task.checkCancellation()
            guard (try? InboxFiles.requireExternal(folder, archive: archive)) != nil else { continue }
            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isPackageKey, .isRegularFileKey], options: [.skipsHiddenFiles])
            } catch { result.problems.append(folder.lastPathComponent + " could not be read."); continue }
            for item in entries {
                try Task.checkCancellation()
                do {
                    let flags = try item.resourceValues(forKeys: [.isSymbolicLinkKey,.isDirectoryKey,.isPackageKey,.isRegularFileKey,.ubiquitousItemDownloadingStatusKey])
                    guard flags.isSymbolicLink != true else { continue }
                    if flags.isDirectory == true {
                        if flags.isPackage != true { stack.append(item) }
                        continue
                    }
                    guard flags.isRegularFile == true, item.pathExtension.lowercased() == "xmp" || supported(item) else { continue }
                    if let status = flags.ubiquitousItemDownloadingStatus, status != .current {
                        result.problems.append("Download \(item.lastPathComponent) in Finder first.")
                        continue
                    }
                    if item.pathExtension.lowercased() == "xmp" {
                        _ = try PortableMetadata.readSidecar(item)
                        let file = item.deletingPathExtension()
                        if !supported(file) || !fm.fileExists(atPath: file.path) { result.orphans.append(item) }
                    } else {
                        let side = item.appendingPathExtension("xmp")
                        if fm.fileExists(atPath: side.path) {
                            let (_, info) = try PortableMetadata.readSidecar(side)
                            guard try digest(item) == info.hash else { throw MetadataError.mismatch }
                            result.ready.append(item)
                        } else if let data = EmbeddedMetadata.load(item), EmbeddedMetadata.recover(data) != nil {
                            result.ready.append(item)
                        }
                    }
                } catch { result.problems.append("\(item.lastPathComponent) · \(error.localizedDescription)") }
            }
        }
        return result
    }

    static func reconnect(_ sidecar: URL, to file: URL) async throws {
        let fm = FileManager.default
        guard supported(file), sidecar.pathExtension.lowercased() == "xmp" else { throw MetadataError.unsupported }
        let target = file.appendingPathExtension("xmp")
        let old = sidecar.deletingPathExtension()
        guard !fm.fileExists(atPath: old.path) else { throw MetadataError.paired }
        let coordinator = NSFileCoordinator()
        var failure: NSError?
        var outcome: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: sidecar, options: .forMoving, writingItemAt: target, options: [], error: &failure) { source, destination in
            outcome = Result {
                guard !fm.fileExists(atPath: destination.path) else { throw MetadataError.conflict }
                let (_, info) = try PortableMetadata.readSidecar(source)
                guard try digest(file) == info.hash else { throw MetadataError.mismatch }
                try fm.moveItem(at: source, to: destination)
                coordinator.item(at: source, didMoveTo: destination)
            }
        }
        if let failure { throw failure }
        guard let outcome else { throw MetadataError.missing }
        try outcome.get()
    }

    /// A manual refresh touches only byte-verified files with our exact, canonical
    /// packet. Another tool's tags or edits make a packet ineligible for replacement.
    static func refresh(_ file: URL, from document: HouseholdDocument, options: FilingOptions) async throws {
        guard options.storage != .database, document.trashedAt == nil else { return }
        let side = file.appendingPathExtension("xmp")
        let hasSide = FileManager.default.fileExists(atPath: side.path)
        let coordinator = NSFileCoordinator()
        var failure: NSError?
        var outcome: Result<Void, Error>?
        let write: (URL) -> Void = { target in
            outcome = Result {
                guard EmbeddedMetadata.canReplace(target) else { throw CocoaError(.fileWriteNoPermission) }
                let protected = PortableMetadata.isProtected(file)
                let packet = try PortableMetadata(document, options: options, protected: protected).packet()
                if hasSide {
                    let (data, old) = try PortableMetadata.readSidecar(target)
                    guard old.hash == document.contentHash, try digest(file) == old.hash else { throw MetadataError.mismatch }
                    guard try old.packet() == data, old.isManaged else {
                        throw MetadataError.conflict
                    }
                    if data != packet { try packet.write(to: target, options: .atomic) }
                } else {
                    guard options.storage == .automatic, !protected, let bytes = EmbeddedMetadata.load(target),
                          let recovered = EmbeddedMetadata.recover(bytes), recovered.metadata.hash == document.contentHash,
                          let replacement = EmbeddedMetadata.embed(recovered.original, packet: packet),
                          EmbeddedMetadata.recover(replacement)?.original == recovered.original else { throw MetadataError.unsupported }
                    if bytes != replacement { try replacement.write(to: target, options: .atomic) }
                }
            }
        }
        if hasSide {
            coordinator.coordinate(readingItemAt: file, options: [], writingItemAt: side, options: .forReplacing,
                                   error: &failure) { _, target in write(target) }
        } else {
            coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: &failure, byAccessor: write)
        }
        if let failure { throw failure }
        guard let outcome else { throw MetadataError.missing }
        try outcome.get()
    }

    static func identity(_ url: URL) async throws -> String {
        if let data = EmbeddedMetadata.load(url), let embedded = EmbeddedMetadata.recover(data) { return embedded.metadata.hash }
        return try digest(url)
    }
}
