import Foundation

/// Earlier builds could open this Mac's own iCloud archive a second time, into
/// `CloudArchives/<account>/<archive ID>`. That copy is a cache of the same archive, so it is
/// removed, but only once it provably holds nothing the real archive lacks: no unsent edits and
/// no document whose bytes the real archive doesn't have.
@MainActor enum ArchiveCopies {
    static func duplicates(of archiveID: UUID, under base: URL) -> [URL] {
        let accounts = (try? FileManager.default.contentsOfDirectory(at: base.appendingPathComponent("CloudArchives"),
            includingPropertiesForKeys: nil)) ?? []
        return accounts.map { $0.appendingPathComponent(archiveID.uuidString) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Library.store").path) }
    }
    /// Returns the copies removed. A copy that still holds something unique is kept and reported.
    @discardableResult
    static func retire(duplicatesOf archive: ArchiveRepository, under base: URL) async -> (removed: [URL], kept: [URL]) {
        var removed: [URL] = [], kept: [URL] = []
        let storage = DocumentStorageManager(root: base)
        for copy in duplicates(of: archive.archiveID, under: base) {
            if (try? await isRedundant(copy, comparedWith: archive, storage: storage)) == true,
               !Task.isCancelled, (try? FileManager.default.removeItem(at: copy)) != nil {
                removed.append(copy)
            } else { kept.append(copy) }
        }
        return (removed, kept)
    }
    private static func isRedundant(_ copy: URL, comparedWith archive: ArchiveRepository,
                                    storage: DocumentStorageManager) async throws -> Bool {
        for folder in [copy, copy.deletingLastPathComponent(), copy.deletingLastPathComponent().deletingLastPathComponent()] {
            guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return false }
        }
        let other = try ArchiveRepository(root: copy, joiningArchiveID: archive.archiveID)
        // Pending uploads omit documents in conflict, and the rules and saved views never sync.
        guard try other.pendingSyncOperations(limit: 1).isEmpty, try other.openConflictRecords().isEmpty,
              try other.pendingTextUploads().isEmpty, try other.pendingFilePurges().isEmpty,
              try other.pendingCloudPurges().isEmpty, try other.filingRules().isEmpty,
              try !other.hasLocalFields(), try other.savedViews().isEmpty, try other.entityKinds().isEmpty, try other.addedReminders().isEmpty
        else { return false }
        let originals = Dictionary(try archive.documents().map { ($0.contentHash, $0) }, uniquingKeysWith: { first, _ in first })
        let documents = try other.documents()
        return try await storage.verifiesContents(of: copy, documents: documents, originals: originals)
    }
}

private extension DocumentStorageManager {
    func verifiesContents(of copy: URL, documents: [HouseholdDocument], originals: [String: HouseholdDocument]) throws -> Bool {
        let files = FileManager.default
        let folders = try Set(files.contentsOfDirectory(atPath: copy.path))
        for name in ["Staging", "Transfers"] where folders.contains(name) {
            guard try files.contentsOfDirectory(atPath: copy.appendingPathComponent(name).path).isEmpty else { return false }
        }
        var expected = [String: String]()
        for document in documents {
            try Task.checkCancellation()
            guard let current = originals[document.contentHash], current.fileSize == document.fileSize else { return false }
            let url = try originalURL(for: current.relativePath)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, Int64(values.fileSize ?? -1) == document.fileSize,
                  url.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().appendingPathComponent(current.relativePath).path,
                  try hash(url) == document.contentHash else { return false }
            expected[document.relativePath] = document.contentHash
        }
        // Also protect untracked files and originals whose bytes no longer match their records.
        if folders.contains("Originals") {
            let directory = copy.appendingPathComponent("Originals")
            for folder in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                for url in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    try Task.checkCancellation()
                    let relative = "Originals/\(folder.lastPathComponent)/\(url.lastPathComponent)"
                    guard let digest = expected[relative], try hash(url) == digest else { return false }
                }
            }
        }
        return true
    }
}
