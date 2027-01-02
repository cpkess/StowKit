import Foundation
import UniformTypeIdentifiers
import CryptoKit

/// Files in a user-selected folder can change or disappear on another device during an import.
/// Never finish by path alone. Coordinate the move and compare against the committed original.
enum InboxFiles {
    enum DestinationError: LocalizedError {
        case sameFolder, managed, unavailable
        var errorDescription: String? {
            switch self {
            case .sameFolder: "Choose a processed folder different from the scan folder."
            case .managed: "Choose a folder outside StowKit’s archive."
            case .unavailable: "StowKit can’t write to the processed folder. Reconnect it or choose another folder in Settings → Processed Files."
            }
        }
    }

    static func defaultProcessedFolder(in folder: URL) -> URL {
        folder.appendingPathComponent("Processed", isDirectory: true)
    }

    /// Check the actual directories, including alternate spellings on case-insensitive volumes.
    /// Callers hold access to both folders. A custom destination must already exist.
    static func validateDestination(_ folder: URL, scan: URL, archive: URL) throws {
        var fresh = folder
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isWritableKey, .fileResourceIdentifierKey]),
              values.isDirectory == true, values.isSymbolicLink != true, values.isWritable == true else {
            throw DestinationError.unavailable
        }
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let scanID = try scan.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if path == scan.resolvingSymlinksInPath().standardizedFileURL.path ||
            (scanID != nil && values.fileResourceIdentifier?.isEqual(scanID) == true) {
            throw DestinationError.sameFolder
        }
        try requireExternal(folder, archive: archive)
    }

    static func requireExternal(_ url: URL, archive: URL) throws {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        for root in [archive, DocumentStorageManager.defaultRoot] {
            let base = root.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            guard path != base, !path.hasPrefix(base + "/") else { throw DestinationError.managed }
        }
    }

    struct Stamp: Equatable, Sendable {
        let size: Int
        let modified: Date?
        let created: Date?
        init(_ url: URL) throws {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values = try fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey,
                                                          .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw ArchiveError.changedSource }
            size = values.fileSize ?? 0
            modified = values.contentModificationDate
            created = values.creationDate
        }
    }

    static func candidates(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
            .filter { file in
                guard let type = UTType(filenameExtension: file.pathExtension),
                      DocumentStorageManager.supportedTypes.contains(where: { type.conforms(to: $0) }) else { return false }
                let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return values?.isRegularFile == true && values?.isSymbolicLink != true
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func preview(_ folder: URL, archive: URL) async throws -> Int {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let destination = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let root = archive.resolvingSymlinksInPath().standardizedFileURL.path
        guard destination != root, !destination.hasPrefix(root + "/") else { throw ArchiveError.unsafePath }
        return try candidates(in: folder).count
    }

    struct Listing: Sendable {
        var ready: [(URL, Stamp)] = []
        var waiting = 0
        var issues: [String: String] = [:]
    }
    static func list(_ folder: URL) async throws -> Listing {
        var listing = Listing()
        for file in try candidates(in: folder) {
            try Task.checkCancellation()
            do {
                let values = try file.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
                                                              .ubiquitousItemHasUnresolvedConflictsKey])
                if values.ubiquitousItemHasUnresolvedConflicts == true {
                    listing.issues[file.lastPathComponent] = "Resolve the iCloud file conflict in Finder."
                } else if values.isUbiquitousItem == true && values.ubiquitousItemDownloadingStatus != .current {
                    try FileManager.default.startDownloadingUbiquitousItem(at: file)
                    listing.waiting += 1
                } else {
                    listing.ready.append((file, try Stamp(file)))
                }
            } catch { listing.issues[file.lastPathComponent] = error.localizedDescription }
        }
        return listing
    }

    static func protectedPDF(_ file: URL) async -> Bool { PortableMetadata.isProtected(file) }

    static func isStable(_ file: URL, since stamp: Stamp) async -> Bool { (try? Stamp(file)) == stamp }

    enum Destination {
        case shareStaging
        case processed(custom: URL?, archive: URL, document: HouseholdDocument, options: FilingOptions)
    }

    @discardableResult
    static func finish(_ file: URL, stamp: Stamp, matching hash: String, destination: Destination,
                       refilingFrom scanRoot: URL? = nil) async throws -> URL? {
        var result: URL?
        try Task.checkCancellation()
        let fm = FileManager.default
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        func verify(_ source: URL) throws {
            guard try Stamp(source) == stamp else { throw ArchiveError.changedSource }
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var digest = SHA256()
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                digest.update(data: chunk)
            }
            guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == hash,
                  try Stamp(source) == stamp else { throw ArchiveError.changedSource }
            try Task.checkCancellation()
        }
        switch destination {
        case .shareStaging:
            coordinator.coordinate(writingItemAt: file, options: .forDeleting, error: &coordinationError) { source in
                outcome = Result { try verify(source); try fm.removeItem(at: source) }
            }
        case .processed(let custom, let archive, let document, let options):
            let scan = scanRoot ?? file.deletingLastPathComponent()
            let processed = custom ?? defaultProcessedFolder(in: scan)
            let access = custom?.startAccessingSecurityScopedResource() == true
            defer { if access { custom?.stopAccessingSecurityScopedResource() } }
            if custom == nil && !fm.fileExists(atPath: processed.path) {
                try fm.createDirectory(at: processed, withIntermediateDirectories: false)
            }
            try validateDestination(processed, scan: scan, archive: archive)
            let protected = PortableMetadata.isProtected(file)
            var directory = processed
            for subfolder in options.directories(for: document, protected: protected) {
                directory = directory.appendingPathComponent(subfolder, isDirectory: true)
                if !fm.fileExists(atPath: directory.path) {
                    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                }
                try validateDestination(directory, scan: scan, archive: archive)
            }
            var destination = directory.appendingPathComponent(options.filename(for: document, source: file, protected: protected))
            func occupied(_ url: URL) -> Bool {
                [url, url.appendingPathExtension("xmp")].contains {
                    fm.fileExists(atPath: $0.path) || (try? fm.destinationOfSymbolicLink(atPath: $0.path)) != nil
                }
            }
            let inPlace = scanRoot != nil && destination.standardizedFileURL == file.standardizedFileURL
            if !inPlace && occupied(destination) {
                let suffix = UUID().uuidString.prefix(8)
                destination = directory.appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent) \(suffix)").appendingPathExtension(file.pathExtension)
            }
            let side = file.appendingPathExtension("xmp")
            var paired: Data?
            if fm.fileExists(atPath: side.path) {
                let (data, packet) = try PortableMetadata.readSidecar(side)
                guard packet.hash == hash else { throw MetadataError.mismatch }
                paired = data
            }
            var writeSidecar: Data?
            var embedded: Data?
            if options.storage != .database && paired == nil && hash == document.contentHash {
                let packet = try PortableMetadata(document, options: options, protected: protected).packet()
                if options.storage == .automatic && !protected, EmbeddedMetadata.canReplace(file),
                   let data = EmbeddedMetadata.load(file),
                   let updated = EmbeddedMetadata.embed(data, packet: packet),
                   EmbeddedMetadata.recover(updated)?.metadata.hash == hash {
                    embedded = updated
                } else { writeSidecar = packet }
            }
            let install: (URL, URL) -> Void = { source, target in
                outcome = Result {
                    try verify(source)
                    try validateDestination(target.deletingLastPathComponent(), scan: scan, archive: archive)
                    guard (inPlace || !occupied(target)), source.standardizedFileURL == file.standardizedFileURL,
                          target.standardizedFileURL == destination.standardizedFileURL else { throw MetadataError.conflict }
                    let companion = target.appendingPathExtension("xmp")
                    try Task.checkCancellation()
                    if let paired {
                        guard try PortableMetadata.readSidecar(side).0 == paired else { throw MetadataError.mismatch }
                        if !inPlace { try fm.moveItem(at: side, to: companion) }
                    } else {
                        guard !fm.fileExists(atPath: side.path), (try? fm.destinationOfSymbolicLink(atPath: side.path)) == nil else {
                            throw MetadataError.conflict
                        }
                        if let writeSidecar { try writeSidecar.write(to: companion, options: .withoutOverwriting) }
                    }
                    if !inPlace {
                        do {
                            try fm.moveItem(at: source, to: target)
                        } catch {
                            if paired != nil { try? fm.moveItem(at: companion, to: side) }
                            else if let writeSidecar, (try? Data(contentsOf: companion)) == writeSidecar {
                                try? fm.removeItem(at: companion)
                            }
                            throw error
                        }
                        coordinator.item(at: source, didMoveTo: target)
                    }
                    result = target
                    if let embedded {
                        // Preserve the moved file on any embedding failure. A safe fallback is a sidecar.
                        do {
                            guard EmbeddedMetadata.canReplace(target), let bytes = EmbeddedMetadata.load(target),
                                  PortableMetadata.fingerprint(bytes) == hash
                            else { throw ArchiveError.changedSource }
                            try embedded.write(to: target, options: .atomic)
                        } catch {
                            guard let bytes = EmbeddedMetadata.load(target), PortableMetadata.fingerprint(bytes) == hash
                            else { throw ArchiveError.changedSource }
                            try PortableMetadata(document, options: options, protected: protected).packet()
                                .write(to: companion, options: .withoutOverwriting)
                        }
                    }
                }
            }
            if inPlace {
                coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { install($0, $0) }
            } else {
                coordinator.coordinate(writingItemAt: file, options: .forMoving, writingItemAt: destination, options: [],
                                       error: &coordinationError, byAccessor: install)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw ArchiveError.changedSource }
        try outcome.get()
        return result
    }
}
