import Foundation

/// Inventory and placement run outside the UI actor. A filename, path cache or XMP
/// identifier is never authority to move a file. Recheck the content at commit.
struct ProcessedFiles: Sendable, Equatable {
    let scan: URL
    let output: URL
    let previous: URL?
    let archive: URL
    let options: FilingOptions
    let useDefault: Bool

    struct Match: Sendable {
        let url: URL
        let stamp: InboxFiles.Stamp
        let rawHash: String
        let protected: Bool
        let sidecarHash: String?
        let embedded: Bool
        var hasPacket: Bool { embedded || sidecarHash != nil }
    }
    struct Plan: Sendable {
        let folders: ProcessedFiles
        let documents: [HouseholdDocument]
        var matches: [UUID: [Match]] = [:]
        var issues: [String] = []
        var incomplete = false
        var missing: [HouseholdDocument] { documents.filter { matches[$0.id] == nil } }
        var count: Int { matches.values.reduce(0) { $0 + $1.count } }
        func destination(_ match: Match, for document: HouseholdDocument) -> URL {
            var parent = folders.output
            for group in folders.options.directories(for: document, protected: match.protected) {
                parent.appendPathComponent(group, isDirectory: true)
            }
            return parent.appendingPathComponent(folders.options.filename(for: document, source: match.url, protected: match.protected))
        }
    }

    private var roots: [URL] { [output] + [previous].compactMap { $0 } }
    private func access() -> [URL] { ([scan] + roots).filter { $0.startAccessingSecurityScopedResource() } }
    private func contains(_ root: URL, _ file: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }
    private func validate(_ directory: URL) throws {
        try InboxFiles.validateDestination(directory, scan: scan, archive: archive)
        guard !contains(directory, scan), !contains(directory, archive),
              !contains(directory, DocumentStorageManager.defaultRoot) else { throw ArchiveError.unsafePath }
    }
    private func current(_ file: URL) throws {
        var url = file
        url.removeAllCachedResourceValues()
        let flags = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey])
        guard flags.ubiquitousItemHasUnresolvedConflicts != true else { throw FileIssue.conflict }
        if let status = flags.ubiquitousItemDownloadingStatus, status != .current {
            try FileManager.default.startDownloadingUbiquitousItem(at: file)
            throw FileIssue.downloading
        }
    }

    enum FileIssue: LocalizedError {
        case downloading, conflict
        var errorDescription: String? {
            switch self {
            case .downloading: "Requested from iCloud. Try again after it downloads."
            case .conflict: "Resolve the iCloud conflict in Finder."
            }
        }
    }

    private func inspect(_ url: URL, ids: [String: UUID]) throws -> (UUID, Match)? {
        try current(url)
        let stamp = try InboxFiles.Stamp(url)
        let bytes = EmbeddedMetadata.load(url)
        let embedded = bytes.flatMap(EmbeddedMetadata.recover)
        let raw = try bytes.map(PortableMetadata.fingerprint) ?? MetadataRecovery.digest(url)
        let hash = embedded?.metadata.hash ?? raw
        guard let id = ids[hash] else { return nil }
        let side = url.appendingPathExtension("xmp")
        let paired = FileManager.default.fileExists(atPath: side.path)
        var sidecarHash: String?
        if paired {
            try current(side)
            let (packet, info) = try PortableMetadata.readSidecar(side)
            guard embedded == nil, info.hash == raw else { throw MetadataError.mismatch }
            sidecarHash = PortableMetadata.fingerprint(packet)
            guard info.isManaged, try info.packet() == packet else { throw MetadataError.conflict }
        }
        let protected = PortableMetadata.isProtected(url)
        guard try InboxFiles.Stamp(url) == stamp else { throw ArchiveError.changedSource }
        return (id, Match(url: url, stamp: stamp, rawHash: raw, protected: protected, sidecarHash: sidecarHash, embedded: embedded != nil))
    }

    func inventory(_ documents: [HouseholdDocument], known: [UUID: [String]] = [:]) async throws -> Plan {
        let scopes = access()
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        var plan = Plan(folders: self, documents: documents.filter { $0.trashedAt == nil })
        var ids: [String: UUID] = [:]
        for doc in plan.documents { ids[doc.contentHash] = doc.id }
        for root in roots {
            if root == output, useDefault, !fm.fileExists(atPath: root.path),
               (try? fm.destinationOfSymbolicLink(atPath: root.path)) == nil { continue }
            try validate(root)
        }
        // Ordinary edits typically need just one file. Fall back to discovery after
        // a Finder rename or for documents filed by a version without a path cache.
        if !known.isEmpty && previous == nil && plan.documents.allSatisfy({ known[$0.id]?.isEmpty == false }) {
            var complete = true
            for doc in plan.documents {
                for relative in known[doc.id] ?? [] {
                    try Task.checkCancellation()
                    let file = output.appendingPathComponent(relative)
                    let expected = output.resolvingSymlinksInPath().appendingPathComponent(relative)
                    guard contains(output, file), expected.path == file.resolvingSymlinksInPath().path,
                          let (id, match) = try? inspect(file, ids: ids), id == doc.id else { complete = false; break }
                    plan.matches[id, default: []].append(match)
                }
                if !complete { break }
            }
            if complete { return plan }
            plan.matches = [:]
        }
        var visited = Set<String>()
        var stack = roots.filter { fm.fileExists(atPath: $0.path) }
        while let directory = stack.popLast() {
            try Task.checkCancellation()
            guard visited.insert(directory.resolvingSymlinksInPath().path).inserted else { continue }
            do {
                try validate(directory)
                let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isPackageKey, .isRegularFileKey], options: .skipsHiddenFiles)
                for url in items {
                    try Task.checkCancellation()
                    do {
                        let flags = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isPackageKey, .isRegularFileKey])
                        guard flags.isSymbolicLink != true, flags.isPackage != true else { continue }
                        if flags.isDirectory == true { stack.append(url); continue }
                        guard flags.isRegularFile == true, MetadataRecovery.supported(url) else { continue }
                        if let (id, match) = try inspect(url, ids: ids) { plan.matches[id, default: []].append(match) }
                    } catch {
                        plan.incomplete = true
                        plan.issues.append("\(url.lastPathComponent) · \(error.localizedDescription)")
                    }
                }
            } catch {
                plan.incomplete = true
                plan.issues.append("\(directory.lastPathComponent) · \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        return plan
    }

    func place(_ doc: HouseholdDocument, match: Match?, storage: DocumentStorageManager) async throws -> URL {
        let scopes = access()
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let source: URL
        let stamp: InboxFiles.Stamp
        let raw: String
        var temporary: URL?
        defer { if let temporary { try? fm.removeItem(at: temporary) } }
        guard doc.trashedAt == nil else { throw ArchiveError.missingRecord }
        if let match {
            source = match.url
            guard roots.contains(where: { contains($0, source) }) else { throw ArchiveError.unsafePath }
            try validate(source.deletingLastPathComponent())
            try current(source)
            guard let (_, check) = try inspect(source, ids: [doc.contentHash: doc.id]),
                  check.stamp == match.stamp, check.rawHash == match.rawHash,
                  check.sidecarHash == match.sidecarHash else { throw ArchiveError.changedSource }
            stamp = check.stamp
            raw = check.rawHash
        } else {
            let original = try await storage.localOriginal(for: doc)
            let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            temporary = folder
            let name = (doc.originalFilename as NSString).lastPathComponent
            guard !name.hasPrefix("."), !name.isEmpty else { throw ArchiveError.unsafePath }
            source = folder.appendingPathComponent(name)
            guard MetadataRecovery.supported(source) else { throw ArchiveError.unsupportedType }
            try ArchiveExporter.copyVerifying(original, to: source, sha256: doc.contentHash)
            stamp = try InboxFiles.Stamp(source)
            raw = doc.contentHash
        }
        try Task.checkCancellation()
        if useDefault && !fm.fileExists(atPath: output.path) {
            try fm.createDirectory(at: output, withIntermediateDirectories: false)
        }
        try validate(output)
        let destination = InboxFiles.Destination.processed(custom: output, archive: archive, document: doc, options: options)
        guard let result = try await InboxFiles.finish(source, stamp: stamp, matching: raw, destination: destination, refilingFrom: scan)
        else { throw ArchiveError.changedSource }
        if match?.embedded == true && options.storage == .sidecar {
            // A change in storage preference does not authorize stripping or replacing embedded metadata.
            return result
        }
        if match?.hasPacket == true && options.storage != .database {
            try await MetadataRecovery.refresh(result, from: doc, options: options)
        }
        return result
    }
}
