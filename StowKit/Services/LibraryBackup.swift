import Foundation
import SwiftData
import SQLite3
import CryptoKit

enum BackupFailure: LocalizedError {
    case snapshot, incomplete, damaged, destination, untrusted, changed
    var errorDescription: String? {
        switch self {
        case .snapshot: "Couldn’t take a consistent snapshot. Try again when the library is idle."
        case .incomplete: "Select a finished StowKit backup folder. An export or interrupted backup cannot be restored."
        case .damaged: "A file or its metadata failed verification. The active library is unchanged."
        case .destination: "Choose a backup folder outside the library, scan folder and processed files."
        case .untrusted: "The backup contains unsupported records or links. Restore stopped."
        case .changed: "The backup changed after preview. Select it again."
        }
    }
}

struct BackupManifest: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let id: UUID
        let digest: String
    }
    let version: Int
    let created: Date
    let source: UUID
    let collections: [LibraryCollection]
    let rules: [FilingRule]
    let views: [SavedView]
    let kinds: [String: EntityKind]
    let entries: [Entry]
    let trashed: Int
}

struct BackupPreview: Sendable {
    let folder: URL
    let manifest: BackupManifest
    let digest: String
}

private struct BackupRecord: Codable, Sendable {
    let document: HouseholdDocument
    let fields: [String: String]
    let protected: [String]
    let events: [ProcessingHistory.Event]
    let pages: [CloudTextPage]
    let pageCount: Int
    let complete: Bool
}

extension ArchiveRepository {
    fileprivate func backupRecord(_ document: HouseholdDocument, modelPages: [Int]) throws -> BackupRecord {
        let id = document.id
        let job = try processingJob(id)
        let pages = try context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.documentID == id },
                                                             sortBy: [SortDescriptor(\.pageIndex)]))
        let marked = Set(modelPages)
        return BackupRecord(document: document, fields: try customFields(id),
            protected: try analysis(id)?.protectedFields ?? UnderstandingPolicy.fields,
            events: try history(id).events,
            pages: pages.map { CloudTextPage(index: $0.pageIndex, text: $0.text,
                method: ExtractionMethod(rawValue: $0.method) ?? .ocr, readByModel: marked.contains($0.pageIndex)) },
            pageCount: max(job?.pageCount ?? 0, pages.count), complete: job?.state == ProcessingState.complete.rawValue)
    }

    fileprivate func restoreRecord(_ value: BackupRecord) throws {
        let d = value.document
        let doc = HouseholdDocument(id: d.id, archiveID: archiveID, title: d.title, originalFilename: d.originalFilename,
            correspondent: d.correspondent, documentDate: d.documentDate, importedAt: d.importedAt,
            modifiedAt: d.modifiedAt, summary: d.summary, collections: d.collections, tags: d.tags, entities: d.entities,
            favorite: d.favorite, needsReview: d.needsReview, trashedAt: d.trashedAt, contentType: d.contentType,
            contentHash: d.contentHash, fileSize: d.fileSize, relativePath: d.relativePath, documentType: d.documentType,
            amount: d.amount, dueDate: d.dueDate, expiresAt: d.expiresAt)
        guard try matching(hash: doc.contentHash) == nil else { throw BackupFailure.damaged }
        context.insert(Record(doc))
        context.insert(Analysis(doc.id, state: value.complete ? "complete" : "waitingText", protected: value.protected))
        let job = Job(documentID: doc.id, paused: doc.trashedAt != nil)
        job.pageCount = value.pageCount
        job.completedPages = value.pages.count
        job.state = value.complete ? ProcessingState.complete.rawValue : ProcessingState.paused.rawValue
        context.insert(job)
        for page in value.pages {
            context.insert(Page(documentID: doc.id, pageIndex: page.index, page: .init(text: page.text, method: page.method)))
            job.characterCount += page.text.count
            if page.method == .ocr { job.ocrPages += 1 }
        }
        try replaceModelReadPages(doc.id, indexes: value.pages.filter { $0.readByModel == true }.map(\.index))
        if !value.fields.isEmpty { try replaceFields(value.fields, for: doc.id) }
        try restoreHistory(value.events, for: doc.id)
        markSearchChanged(doc.id)
        try journalDocument(doc, custom: value.fields)
        try save()
    }

    fileprivate func restoreSettings(_ manifest: BackupManifest) throws {
        for collection in manifest.collections { context.insert(ArchiveSchemaV1.CollectionRecord(collection)) }
        try save()
        try saveFilingRules(manifest.rules)
        try saveSavedViews(manifest.views)
        try saveEntityKinds(manifest.kinds)
        // Do not run a legacy filename migration against restored metadata.
        context.insert(Checkpoint("automatic-metadata-v1", value: "done"))
        try save()
    }
}

/// Only allowlisted archive data goes into the backup. SwiftData, cloud bindings, bookmarks
/// and access tokens never leave the app container. Each published directory is immutable.
actor LibraryBackup {
    typealias Progress = @Sendable (Int, Int) async -> Void
    private let fm = FileManager.default
    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func snapshot(_ source: URL, into target: URL) throws {
        var input: OpaquePointer?, output: OpaquePointer?
        defer { sqlite3_close(input); sqlite3_close(output) }
        guard sqlite3_open_v2(source.path, &input, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(target.path, &output, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let copy = sqlite3_backup_init(output, "main", input, "main") else { throw BackupFailure.snapshot }
        let code = sqlite3_backup_step(copy, -1)
        guard sqlite3_backup_finish(copy) == SQLITE_OK, code == SQLITE_DONE else { throw BackupFailure.snapshot }
    }

    static func inside(_ url: URL, _ other: URL) -> Bool {
        let a = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let b = other.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return a.count >= b.count && zip(a,b).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    private func folder(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func create(storage: DocumentStorageManager, in parent: URL, excluded: [URL] = [],
                progress: Progress = { _,_ in }) async throws -> URL {
        guard !([storage.root] + excluded).contains(where: { Self.inside(parent, $0) }) else { throw BackupFailure.destination }
        let scratch = fm.temporaryDirectory.appendingPathComponent("Snapshot-\(UUID()).noindex")
        try folder(scratch)
        defer { try? fm.removeItem(at: scratch) }
        try snapshot(storage.root.appendingPathComponent("Library.store"), into: scratch.appendingPathComponent("Library.store"))
        let repo = try await ArchiveRepository(root: scratch)
        let docs = try await repo.documents()
        let archiveID = repo.archiveID
        let rules = try await repo.filingRules()
        let views = try await repo.savedViews()
        let kinds = try await repo.entityKinds()
        let modelPages = try await repo.modelReadPages()
        let date = Date()
        let name = "StowKit Backup " + date.ISO8601Format().replacingOccurrences(of: ":", with: "-") + " " + UUID().uuidString.prefix(8)
        let stage = parent.appendingPathComponent(name + ".partial")
        let final = parent.appendingPathComponent(name)
        try folder(stage)
        defer { if fm.fileExists(atPath: stage.path) { try? fm.removeItem(at: stage) } }
        var entries = [BackupManifest.Entry]()
        for (i, doc) in docs.enumerated() {
            await progress(i, docs.count)
            try Task.checkCancellation()
            let value = try await repo.backupRecord(doc, modelPages: modelPages[doc.id.uuidString] ?? [])
            let data = try JSONEncoder().encode(value)
            let entry = BackupManifest.Entry(id: doc.id, digest: digest(data))
            try validate(value, id: doc.id, source: archiveID)
            let original = try await storage.localOriginal(for: doc)
            let bytes = stage.appendingPathComponent("\(doc.id).original")
            let metadata = stage.appendingPathComponent("\(doc.id).json")
            try ArchiveExporter.copyVerifying(original, to: bytes, sha256: doc.contentHash)
            try data.write(to: metadata, options: .atomic)
            guard try await storage.hash(bytes) == doc.contentHash,
                  try digest(Data(contentsOf: metadata)) == entry.digest else { throw BackupFailure.damaged }
            entries.append(entry)
        }
        try Task.checkCancellation()
        let manifest = try await BackupManifest(version: 1, created: date, source: archiveID,
            collections: repo.collections(), rules: rules, views: views, kinds: kinds,
            entries: entries, trashed: docs.filter { $0.trashedAt != nil }.count)
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: stage.appendingPathComponent("Backup.json"), options: .atomic)
        try Data(digest(data).utf8).write(to: stage.appendingPathComponent("Complete.sha256"), options: .atomic)
        try Task.checkCancellation()
        guard try Data(contentsOf: stage.appendingPathComponent("Backup.json")) == data,
              try Data(contentsOf: stage.appendingPathComponent("Complete.sha256")) == Data(digest(data).utf8) else {
            throw BackupFailure.damaged
        }
        try fm.moveItem(at: stage, to: final)
        return final
    }

    private func file(_ folder: URL, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BackupFailure.untrusted }
        return url
    }

    func preview(_ folder: URL) throws -> BackupPreview {
        guard !folder.lastPathComponent.hasSuffix(".partial"),
              fm.fileExists(atPath: folder.appendingPathComponent("Complete.sha256").path) else { throw BackupFailure.incomplete }
        let data = try Data(contentsOf: file(folder, "Backup.json"))
        let hash = digest(data)
        guard try Data(contentsOf: file(folder, "Complete.sha256")) == Data(hash.utf8) else { throw BackupFailure.damaged }
        let m = try JSONDecoder().decode(BackupManifest.self, from: data)
        guard m.version == 1, (0...m.entries.count).contains(m.trashed),
              Set(m.entries.map(\.id)).count == m.entries.count, Set(m.collections.map(\.name)).count == m.collections.count,
              Set(m.views.map(\.id)).count == m.views.count, Set(m.rules.map(\.id)).count == m.rules.count else { throw BackupFailure.untrusted }
        return BackupPreview(folder: folder, manifest: m, digest: hash)
    }

    private func validate(_ record: BackupRecord, id: UUID, source: UUID) throws {
        let doc = record.document
        let ext = (doc.relativePath as NSString).pathExtension
        guard doc.id == id, doc.archiveID == source, doc.fileSize >= 0, doc.contentHash.count == 64,
              ["pdf","jpg","jpeg","png","heic","heif"].contains(ext.lowercased()),
              doc.relativePath == "Originals/\(id.uuidString.prefix(2))/\(id).\(ext)",
              ["com.adobe.pdf","public.jpeg","public.png","public.heic"].contains(doc.contentType),
              record.pageCount >= record.pages.count, record.events.count <= 30,
              Set(record.events.map(\.id)).count == record.events.count,
              record.pages.enumerated().allSatisfy({ $0.offset == $0.element.index }),
              Set(record.fields.keys.map(LocalFields.normalized)).count == record.fields.count,
              record.fields.allSatisfy({ LocalFields.valid($0.key, $0.value) }) else { throw BackupFailure.untrusted }
    }

    /// The destination is a new private library. Never open a SwiftData store supplied by the backup.
    func restore(_ selected: BackupPreview, under parent: URL, progress: Progress = { _,_ in }) async throws -> URL {
        let preview = try self.preview(selected.folder)
        guard preview.digest == selected.digest else { throw BackupFailure.changed }
        let m = preview.manifest
        let root = parent.appendingPathComponent(UUID().uuidString)
        try folder(root)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: root) } }
        let storage = DocumentStorageManager(root: root)
        try await storage.prepare()
        let repo = try await ArchiveRepository(root: root, joiningArchiveID: UUID())
        try await repo.restoreSettings(m)
        var trashed = 0
        for (i, entry) in m.entries.enumerated() {
            await progress(i, m.entries.count)
            try Task.checkCancellation()
            let data = try Data(contentsOf: file(preview.folder, "\(entry.id).json"))
            guard digest(data) == entry.digest else { throw BackupFailure.damaged }
            let value = try JSONDecoder().decode(BackupRecord.self, from: data)
            try validate(value, id: entry.id, source: m.source)
            if value.document.trashedAt != nil { trashed += 1 }
            let url = try storage.originalURL(for: value.document.relativePath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let source = try file(preview.folder, "\(entry.id).original")
            guard Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1) == value.document.fileSize else { throw BackupFailure.damaged }
            try ArchiveExporter.copyVerifying(source, to: url, sha256: value.document.contentHash)
            guard try await storage.hash(url) == value.document.contentHash else { throw BackupFailure.damaged }
            try await repo.restoreRecord(value)
        }
        try Task.checkCancellation()
        guard trashed == m.trashed, try await repo.documentCount() == m.entries.count,
              try await repo.savedViews() == m.views, try await repo.filingRules() == m.rules else { throw BackupFailure.damaged }
        try Data(selected.digest.utf8).write(to: root.appendingPathComponent("Restore.complete"), options: .atomic)
        finished = true
        return root
    }
}

struct LibraryHealth: Sendable {
    var verified = 0
    var remote = 0
    var issues = [String]()
}

extension ArchiveRepository {
    func cloudOriginalIDs() throws -> Set<UUID> {
        let rows = try context.fetch(FetchDescriptor<ArchiveSchemaV7.OriginalState>())
        return Set(rows.filter { $0.remote || $0.cloudVerified }.map(\.documentID))
    }
}

extension LibraryBackup {
    func health(_ documents: [HouseholdDocument], cloud: Set<UUID>, storage: DocumentStorageManager,
                progress: Progress = { _,_ in }) async throws -> LibraryHealth {
        var report = LibraryHealth()
        for (i, doc) in documents.enumerated() {
            await progress(i, documents.count)
            try Task.checkCancellation()
            do {
                let url = try storage.originalURL(for: doc.relativePath)
                if !fm.fileExists(atPath: url.path) {
                    if cloud.contains(doc.id) { report.remote += 1 }
                    else { report.issues.append("Missing · \(doc.title)") }
                    continue
                }
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true,
                      Int64(values.fileSize ?? -1) == doc.fileSize,
                      try await storage.hash(url) == doc.contentHash else {
                    report.issues.append("Changed · \(doc.title)")
                    continue
                }
                report.verified += 1
            } catch { report.issues.append("Unreadable · \(doc.title)") }
        }
        try Task.checkCancellation()
        return report
    }
}
