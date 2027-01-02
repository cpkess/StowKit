import XCTest
import CryptoKit
@testable import StowKit

@MainActor final class ExportTests: XCTestCase {
    private var root: URL!
    private var repository: ArchiveRepository!
    private var storage: DocumentStorageManager!
    private var reader: TextSearchService!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StowKitExport-\(UUID())")
        storage = DocumentStorageManager(root: root.appendingPathComponent("Archive"))
        try await storage.prepare()
        repository = try ArchiveRepository(root: root.appendingPathComponent("Archive"))
        let container = repository.container
        reader = await Task.detached { TextSearchService(modelContainer: container) }.value
    }
    override func tearDown() async throws { repository = nil; try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func add(_ title: String, collections: Set<String> = [], text: String? = nil, date: String = "2026-09-17",
                     bytes: String? = nil, trashed: Bool = false) throws -> HouseholdDocument {
        let data = Data((bytes ?? "Fictional export original \(title) \(UUID())").utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let id = UUID()
        let day = try XCTUnwrap(ISO8601DateFormatter().date(from: date + "T12:00:00Z"))
        var document = HouseholdDocument(id: id, archiveID: repository.archiveID, title: title, originalFilename: "scan.pdf",
            documentDate: day, importedAt: day, modifiedAt: day, contentType: "com.adobe.pdf", contentHash: hash,
            fileSize: Int64(data.count), relativePath: "Originals/\(id.uuidString.prefix(2))/\(id).pdf")
        document.collections = collections; document.correspondent = "Fictional Sender"; document.tags = "one, two"
        let url = try storage.originalURL(for: document.relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try repository.insert(document)
        if let text {
            _ = try repository.setPageCount(id, count: 1)
            _ = try repository.savePage(id, index: 0, result: .init(text: text, method: .embedded))
        }
        if trashed { document.trashedAt = Date(); try repository.update(document) }
        return try XCTUnwrap(repository.document(id))
    }
    private func export() async throws -> ExportResult {
        let documents = try repository.documents().filter { $0.trashedAt == nil }
        return try await ArchiveExporter(storage: storage, reader: reader).export(documents, into: root, progress: { _, _ in })
    }

    func testFilingUndoPersistsAndProtectsNewerEdits() throws {
        let doc = try add("Scan", text: "Inspection")
        try repository.setProcessingState(doc.id, .complete)
        let job = try XCTUnwrap(repository.analysis(doc.id))
        job.state = "analyzing"
        try repository.finishAnalysis(doc.id, revision: job.revision,
                                      result: DocumentUnderstanding(title: "Inspection", collection: "Vehicles", confidence: 1))
        let event = try XCTUnwrap(repository.history(doc.id).events.first)
        let reopened = try ArchiveRepository(root: storage.root)
        XCTAssertEqual(try reopened.document(doc.id)?.title, "Inspection")
        try reopened.undoFiling(doc.id, event: event.id)
        XCTAssertEqual(try reopened.document(doc.id)?.title, doc.title)
        XCTAssertEqual(try reopened.document(doc.id)?.collections, doc.collections)
        XCTAssertTrue(try XCTUnwrap(reopened.analysis(doc.id)).protectedFields.contains("title"))
        XCTAssertThrowsError(try reopened.undoFiling(doc.id, event: event.id))

        let second = try add("Unfiled")
        let analysis = try XCTUnwrap(repository.analysis(second.id))
        analysis.state = "analyzing"
        try repository.finishAnalysis(second.id, revision: analysis.revision,
                                      result: DocumentUnderstanding(title: "Automatic", confidence: 1))
        let secondEvent = try XCTUnwrap(repository.history(second.id).events.first)
        var manual = try XCTUnwrap(repository.document(second.id))
        manual.title = "Final"
        try repository.update(manual)
        XCTAssertThrowsError(try repository.undoFiling(second.id, event: secondEvent.id))
        XCTAssertEqual(try repository.document(second.id)?.title, "Final")
    }

    func testRestoredLibraryOpensWithoutIntakeOrSync() async throws {
        let doc = try add("Local copy")
        let backup = LibraryBackup()
        let folder = try await backup.create(storage: storage, in: root)
        let preview = try await backup.preview(folder)
        let parent = BackupController.restores
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let restored = try await backup.restore(preview, under: parent)
        defer { try? FileManager.default.removeItem(at: restored) }
        let library = LibraryStore(root: restored, isolatedDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        await library.start()
        XCTAssertTrue(library.isRestoredCopy)
        XCTAssertTrue(library.isReady)
        XCTAssertFalse(library.cloudEnabled)
        XCTAssertNil(library.inboxFolder)
        XCTAssertEqual(library.backups.interval, .off)
        XCTAssertEqual(library.statistics.documents, 1)
        let copy = try ArchiveRepository(root: restored)
        XCTAssertEqual(try copy.processingJob(doc.id)?.state, "paused")
        await library.shutdownForSwitch()
    }

    func testBackupRejectsLinkedOriginal() async throws {
        let doc = try add("Linked")
        let backup = LibraryBackup()
        let folder = try await backup.create(storage: storage, in: root)
        let preview = try await backup.preview(folder)
        let original = folder.appendingPathComponent("\(doc.id).original")
        try FileManager.default.removeItem(at: original)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: storage.originalURL(for: doc.relativePath))
        do { _ = try await backup.restore(preview, under: root); XCTFail() } catch BackupFailure.untrusted {}
    }

    func testScheduledBackupCatchesUpOnceAcrossRestart() async throws {
        let doc = try add("Utility bill")
        let folder = root.appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = UUID().uuidString
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let key = "backup.\(repository.archiveID)."
        settings.set(try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
                     forKey: key + "folder")
        settings.set(BackupInterval.daily.rawValue, forKey: key + "interval")
        let library = LibraryStore(root: storage.root, processingEnabled: false, isolatedDefaults: settings)
        await library.start()
        for _ in 0..<2 {
            let controller = BackupController()
            controller.start(library, archiveID: repository.archiveID, defaults: settings, schedule: true)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                if controller.lastSuccess != nil && !controller.busy { break }
            }
            await controller.stop()
            XCTAssertNotNil(controller.lastSuccess, controller.failure)
            XCTAssertEqual(controller.failure, "")
        }
        let folders = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 1)
        let preview = try await LibraryBackup().preview(XCTUnwrap(folders.first))
        XCTAssertEqual(preview.manifest.entries.first?.id, doc.id)
        await library.shutdownForSwitch()
    }

    func testBackupScheduleAndHealth() async throws {
        let now = Date()
        XCTAssertFalse(BackupInterval.off.due(last: nil, now: now))
        XCTAssertTrue(BackupInterval.daily.due(last: nil, now: now))
        XCTAssertTrue(BackupInterval.daily.due(last: now.addingTimeInterval(-86400), now: now))
        XCTAssertFalse(BackupInterval.weekly.due(last: now.addingTimeInterval(-86400), now: now))
        XCTAssertTrue(BackupInterval.weekly.due(last: now.addingTimeInterval(-604800), now: now))
        let good = try add("Good"), broken = try add("Changed", bytes: "123"), missing = try add("Missing"), remote = try add("Remote")
        try Data("321".utf8).write(to: storage.originalURL(for: broken.relativePath))
        for doc in [missing, remote] { try FileManager.default.removeItem(at: storage.originalURL(for: doc.relativePath)) }
        let report = try await LibraryBackup().health([good, broken, missing, remote], cloud: [remote.id], storage: storage)
        XCTAssertEqual(report.verified, 1)
        XCTAssertEqual(report.remote, 1)
        XCTAssertEqual(report.issues, ["Changed · Changed", "Missing · Missing"])
    }

    func testBackupCancellationLeavesPriorCopyIntact() async throws {
        try add("One")
        try add("Two")
        let backup = LibraryBackup()
        let valid = try await backup.create(storage: storage, in: root)
        let task = Task {
            try await backup.create(storage: storage, in: root) { i, _ in
                if i == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        let folders = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("StowKit Backup") }
        XCTAssertEqual(folders, [valid.lastPathComponent])
        let preview = try await backup.preview(valid)
        let restoreTask = Task {
            try await backup.restore(preview, under: root) { i, _ in
                if i == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        do { _ = try await restoreTask.value; XCTFail() } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), before)
        _ = try await backup.restore(preview, under: root)
    }

    func testIndependentBackupRoundTrip() async throws {
        let backup = LibraryBackup()
        let doc = try add("Original", collections: ["Home"], text: "Orchard certificate")
        var changed = doc
        changed.title = "Manual title"
        changed.amount = "$90.50"
        try repository.update(changed)
        try repository.saveCustomFields(["Reference": "0007"], for: doc.id)
        try repository.replaceModelReadPages(doc.id, indexes: [0])
        try repository.setProcessingState(doc.id, .complete)
        let deleted = try add("Discarded", trashed: true)
        let views = [SavedView(name: "Orders", destination: .recent, query: "", filter: .init(fieldName: "Reference"))]
        let rules = [FilingRule(name: "Sort", terms: "apple", collection: "Home")]
        try repository.saveSavedViews(views)
        try repository.saveFilingRules(rules)
        try repository.saveEntityKinds(["car": .vehicle])
        let folder = try await backup.create(storage: storage, in: root)
        let preview = try await backup.preview(folder)
        XCTAssertEqual(preview.manifest.trashed, 1)
        let target = try await backup.restore(preview, under: root)
        let copy = try ArchiveRepository(root: target)
        XCTAssertNotEqual(copy.archiveID, repository.archiveID)
        XCTAssertNil(try copy.cloudBinding())
        XCTAssertEqual(try copy.savedViews(), views)
        XCTAssertEqual(try copy.filingRules(), rules)
        XCTAssertEqual(try copy.entityKinds(), ["car": .vehicle])
        XCTAssertEqual(try copy.collections(), try repository.collections())
        XCTAssertEqual(try copy.customFields(doc.id), ["Reference":"0007"])
        XCTAssertTrue(copy.wasReadByModel(doc.id))
        XCTAssertEqual(try copy.history(doc.id).events.count, 2)
        XCTAssertNil(try copy.history(doc.id).before)
        XCTAssertEqual(try copy.analysis(doc.id)?.protectedFields, try repository.analysis(doc.id)?.protectedFields)
        XCTAssertEqual(try copy.document(doc.id)?.title, changed.title)
        XCTAssertNotNil(try copy.document(deleted.id)?.trashedAt)
        let recovered = DocumentStorageManager(root:target)
        let hash = try await recovered.hash(recovered.originalURL(for: doc.relativePath))
        XCTAssertEqual(hash, doc.contentHash)
        let container = copy.container
        let search = await Task.detached { TextSearchService(modelContainer: container) }.value
        try await search.configure(root: target, archiveID: copy.archiveID)
        let result = try await search.search("Orchard", destination: .recent, filter: views[0].filter, newestFirst: true)
        XCTAssertEqual(result.hits.first?.document.id, doc.id)
    }

    func testDamagedBackupDoesNotPublishRestore() async throws {
        let doc = try add("Receipt")
        let backup = LibraryBackup()
        let folder = try await backup.create(storage: storage, in: root)
        let preview = try await backup.preview(folder)
        let target = root.appendingPathComponent("Restores")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("\(doc.id).original")
        try Data(repeating: 1, count: Int(doc.fileSize)).write(to: url)
        do { _ = try await backup.restore(preview, under: target); XCTFail("Corrupt original accepted") } catch ExportError.mismatch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("Backup.json"))
        do { _ = try await backup.preview(folder); XCTFail("Corrupt manifest accepted") } catch BackupFailure.damaged {}
        XCTAssertEqual(try repository.document(doc.id), doc)
    }

    func testBackupRejectsPartialAndFailsClosed() async throws {
        let doc = try add("Missing")
        let backup = LibraryBackup()
        try FileManager.default.removeItem(at: storage.originalURL(for: doc.relativePath))
        do { _ = try await backup.create(storage: storage, in: root); XCTFail() } catch OriginalAccessError.missing {}
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("StowKit Backup") })
        do { _ = try await backup.preview(root.appendingPathComponent("Broken.partial")); XCTFail() } catch BackupFailure.incomplete {}
        do { _ = try await backup.create(storage: storage, in: storage.root); XCTFail() } catch BackupFailure.destination {}
    }

    func testCustomFieldsInManifest() async throws {
        let doc = try add("Insurance")
        let fields = ["Policy": "000123", "Reference": "é, 42"]
        try repository.saveCustomFields(fields, for: doc.id)
        let result = try await export()
        let data = try Data(contentsOf: result.folder.appendingPathComponent("manifest.json"))
        XCTAssertEqual(try JSONDecoder().decode([ExportRecord].self, from: data).first?.customFields, fields)
    }

    func testExportIsPlainFilesVerifiedAgainstTheirOriginals() async throws {
        try add("Property tax receipt", collections: ["Taxes"], text: "Wood County Treasurer receipt")
        try add("Kitchen proposal", collections: ["Home", "Financial"])
        try add("Loose note")
        try add("Thrown away", trashed: true)
        let result = try await export()
        XCTAssertEqual(result.exported, 3)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(result.folder.lastPathComponent.hasSuffix(".partial"))
        let documents = result.folder.appendingPathComponent("Documents")
        for path in ["Taxes/2026-09-17 Property tax receipt.pdf", "Financial/2026-09-17 Kitchen proposal.pdf", "Unfiled/2026-09-17 Loose note.pdf"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: documents.appendingPathComponent(path).path), path)
        }
        let text = try String(contentsOf: result.folder.appendingPathComponent("Text/Taxes/2026-09-17 Property tax receipt.txt"), encoding: .utf8)
        XCTAssertEqual(text, "Wood County Treasurer receipt")
        let records = try JSONDecoder().decode([ExportRecord].self, from: Data(contentsOf: result.folder.appendingPathComponent("manifest.json")))
        XCTAssertEqual(records.count, 3)
        let kitchen = try XCTUnwrap(records.first { $0.title == "Kitchen proposal" })
        XCTAssertEqual(kitchen.collections, ["Financial", "Home"], "the manifest keeps every collection")
        XCTAssertEqual(kitchen.tags, ["one", "two"])
        for record in records {
            let data = try Data(contentsOf: result.folder.appendingPathComponent(record.file))
            XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), record.sha256, "byte-identical original")
        }
        XCTAssertFalse(records.contains { $0.title == "Thrown away" })
        let csv = try String(contentsOf: result.folder.appendingPathComponent("manifest.csv"), encoding: .utf8)
        XCTAssertTrue(csv.hasPrefix("Title,Date,Sender,Type,Amount,Due,Expires,Collections,Tags,Summary,File,SHA-256,Needs Review\n"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.folder.appendingPathComponent("README.txt").path))
    }
    func testACorruptedOriginalIsReportedAndLeftOut() async throws {
        let good = try add("Good")
        let bad = try add("Bad")
        // Same size, different bytes: the size check on opening an original passes, so only the
        // export's own fingerprint check can catch it.
        let url = try storage.originalURL(for: bad.relativePath)
        try Data(String(repeating: "x", count: Int(bad.fileSize)).utf8).write(to: url)
        let result = try await export()
        XCTAssertEqual(result.exported, 1)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.failures[0].hasPrefix("Bad:"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.folder.appendingPathComponent("Documents/Unfiled/2026-09-17 Bad.pdf").path),
                       "a copy that fails verification is removed")
        XCTAssertTrue(try String(contentsOf: result.folder.appendingPathComponent("README.txt"), encoding: .utf8).contains("Bad:"))
        _ = good
    }
    func testNamesAreSafeAndClashesAreNumbered() throws {
        var taken = Set<String>()
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        func doc(_ title: String) -> HouseholdDocument {
            HouseholdDocument(id: UUID(), archiveID: UUID(), title: title, originalFilename: "a.PDF", documentDate: date, importedAt: date,
                modifiedAt: date, contentType: "com.adobe.pdf", contentHash: "", fileSize: 1, relativePath: "")
        }
        let first = ArchiveExporter.relativePath(for: doc("Bill: March/April"), taken: &taken)
        let second = ArchiveExporter.relativePath(for: doc("Bill: March/April"), taken: &taken)
        XCTAssertTrue(first.hasPrefix("Unfiled/") && first.hasSuffix(" Bill March April.pdf"), first)
        XCTAssertTrue(second.hasSuffix(" Bill March April (2).pdf"), second)
        XCTAssertEqual(ArchiveExporter.safe(" ../.. "), "Untitled")
    }
    func testCSVQuotesAwkwardValues() {
        let record = ExportRecord(id: UUID(), title: "Smith, \"J\"", file: "f", textFile: nil, originalFilename: "o", contentType: "c",
            sha256: "h", fileSize: 1, documentDate: "2026-01-01", importedAt: "", sender: "", collections: [], tags: [],
            summary: "Line one\nline two", peopleAndThings: "", favorite: false, needsReview: true)
        let csv = ArchiveExporter.csv([record])
        XCTAssertTrue(csv.contains("\"Smith, \"\"J\"\"\""))
        XCTAssertTrue(csv.contains("\"Line one\nline two\""))
    }
}
