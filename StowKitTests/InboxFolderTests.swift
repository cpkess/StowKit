import XCTest
import AppKit
import CoreGraphics
import CoreText
@testable import StowKit

@MainActor final class InboxFolderTests: XCTestCase {
    private var base: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var inbox: URL { base.appendingPathComponent("Inbox") }
    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("StowKitInboxFolder-\(UUID())")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Inbox"), withIntermediateDirectories: true)
        // Never UserDefaults.standard: the test host shares the app's container and settings.
        suite = "StowKitInboxFolderTests-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }
    @discardableResult
    private func pdf(_ name: String, shade: CGFloat = 0.3, text: String? = nil) throws -> URL {
        let url = inbox.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(url: url as CFURL)), mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(gray: shade, alpha: 1)); context.fill(CGRect(x: 54, y: 600, width: 504, height: 40))
        if let text {
            let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font]))
            context.textPosition = CGPoint(x: 54, y: 540)
            CTLineDraw(line, context)
            let second = CTLineCreateWithAttributedString(NSAttributedString(string: "Please keep this page with your home records for this year.",
                attributes: [.init(kCTFontAttributeName as String): font]))
            context.textPosition = CGPoint(x: 54, y: 505)
            CTLineDraw(second, context)
        }
        context.endPDFPage(); context.closePDF()
        return url
    }
    private func folder(archive: String = "Archive", onImported: @escaping (ImportResult) -> Void = { _ in })
        async throws -> (InboxFolder, ArchiveRepository) {
        let root = base.appendingPathComponent(archive)
        let storage = DocumentStorageManager(root: root)
        try await storage.prepare()
        let repository = try ArchiveRepository(root: root)
        let folder = InboxFolder(importer: DocumentImporter(repository: repository, storage: storage), defaults: defaults,
                                 onImported: onImported)
        if folder.url == nil { folder.configure(FilingOptions(storage: .database, byCollection: false)) }
        return (folder, repository)
    }

    func testMailScriptsCompileWithoutReadingMail() throws {
        for source in [MailIntake.script, MailIntake.messageScript(42)] {
            var error: NSDictionary?
            let code = try XCTUnwrap(NSAppleScript(source: source))
            XCTAssertTrue(code.compileAndReturnError(&error), "\(String(describing: error))")
        }
    }

    func testMailAttachmentRetriesAndFolderImport() async throws {
        let url = try pdf("Example.pdf")
        let bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let message = """
        From: fictional@example.invalid
        Content-Type: multipart/mixed;
         boundary="Example-42"

        --Example-42
        Content-Type: text/plain

        Fictional statement
        --Example-42
        Content-Type: image/png
        Content-Disposition: inline
        Content-Transfer-Encoding: base64

        ZmFrZQ==
        --Example-42
        Content-Type: application/pdf
        Content-Disposition: attachment; filename="../../untrusted.pdf"
        Content-Transfer-Encoding: base64

        \(bytes.base64EncodedString(options: .lineLength64Characters))
        --Example-42--
        """
        let attachments = try MailIntake.attachments(message.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(attachments.count, 1)
        let item = try XCTUnwrap(attachments.first)
        XCTAssertFalse(item.name.contains("/"))
        XCTAssertEqual(item.data, bytes)
        // Mail commonly marks a one-page PDF as inline, just like a signature image.
        let inline = message.replacingOccurrences(of: "attachment; filename=", with: "inline; filename=")
        XCTAssertEqual(try MailIntake.attachments(inline).map(\.data), [bytes])
        try MailIntake.stage(item, in: inbox)
        try MailIntake.stage(item, in: inbox)
        XCTAssertEqual(try InboxFiles.candidates(in: inbox).count, 1)
        let (watcher, archive) = try await folder()
        try watcher.use(inbox)
        watcher.stop()
        XCTAssertFalse(watcher.mailEnabled)
        await watcher.scan()
        XCTAssertEqual(try archive.documentCount(), 1)
        XCTAssertNotNil(try archive.matching(hash: item.fingerprint))
        XCTAssertThrowsError(try MailIntake.attachments(message.replacingOccurrences(of: "--Example-42--", with: "")))
        XCTAssertThrowsError(try MailIntake.attachments(message.replacingOccurrences(of: "base64", with: "unsupported")))
    }

    func testBackgroundImportThroughFilingAndFullTextSearchWithoutAWindow() async throws {
        let store = LibraryStore(root: base.appendingPathComponent("Archive"), isolatedDefaults: defaults)
        await store.start()
        XCTAssertTrue(store.canConfigureFolder)
        store.saveRule(FilingRule(name: "Fictional policy", field: .text, terms: "Firgrove", collection: "Insurance", tags: "house"))
        store.navigate(to: .favorites)
        let source = try pdf("new-scan.pdf", text: "Firgrove Insurance policy renewal for the fictional household")
        let bytes = try Data(contentsOf: source)
        try store.useInboxFolder(inbox, options: FilingOptions(storage: .sidecar))
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while ContinuousClock.now < deadline {
            if store.recentDocuments.first?.tagList.contains("house") == true, store.inboxFolder?.scanning == false { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.destination, .favorites, "An arrival must not steal the current view.")
        XCTAssertEqual(store.inboxFolder?.issues, [:])
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("Processed/Insurance/new-scan.pdf")), bytes)
        let sidecar = inbox.appendingPathComponent("Processed/Insurance/new-scan.pdf.xmp")
        XCTAssertEqual(try PortableMetadata.readSidecar(sidecar).1.collections, ["Insurance"])
        store.showOverview()
        store.search = "firgrove"
        await store.waitForSearch()
        XCTAssertEqual(store.totalResults, 1)
        XCTAssertEqual(store.documents.first?.id, store.inboxFolder?.lastArrival?.id)
        XCTAssertEqual(store.documents.first?.collections, ["Insurance"])
        XCTAssertEqual(store.documents.first?.needsReview, false)
        XCTAssertTrue(store.documents.first?.tagList.contains("house") == true)
        XCTAssertEqual(store.processing.values.first?.state, .complete)
        if let provider = store.analysis.values.first?.result?.provider { print("STOWKIT_FOLDER_PROVIDER: \(provider)") }
        await store.shutdownForSwitch()
    }

    func testSavedFolderStartsOnRelaunchAndWaitsForWriteAccess() async throws {
        let (first, _) = try await folder()
        try first.use(inbox)
        first.stop()
        let source = try pdf("waiting.pdf", text: "Firgrove Insurance policy renewal for the fictional household")
        let store = LibraryStore(root: base.appendingPathComponent("Archive"), isolatedDefaults: defaults)
        store.cloudReadOnly = true
        store.beginOpening()
        let opened = ContinuousClock.now.advanced(by: .seconds(10))
        while store.inboxFolder == nil && ContinuousClock.now < opened { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(store.inboxFolderURL)
        XCTAssertFalse(store.canReceiveFiles)
        XCTAssertFalse(store.inboxFolder?.scanning ?? true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        store.cloudReadOnly = false
        let arrived = ContinuousClock.now.advanced(by: .seconds(15))
        while store.inboxFolder?.lastArrival == nil && ContinuousClock.now < arrived { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(store.inboxFolder?.lastArrival?.name, "waiting.pdf")
        await store.shutdownForSwitch()
        XCTAssertFalse(store.canReceiveFiles)
    }

    func testCandidatesAreSupportedTopLevelDocumentsOnly() throws {
        try pdf("b-scan.pdf"); try pdf("a-scan.PDF")
        try Data("x".utf8).write(to: inbox.appendingPathComponent("notes.txt"))
        try Data("x".utf8).write(to: inbox.appendingPathComponent(".partial.pdf"))
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: inbox.appendingPathComponent("Sub/nested.pdf"))
        XCTAssertEqual(try InboxFolder.candidates(in: inbox).map(\.lastPathComponent), ["a-scan.PDF", "b-scan.pdf"])
    }
    func testScanPreservesSourcesAndDuplicatesInProcessed() async throws {
        let bytes = try Data(contentsOf: try pdf("first.pdf", shade: 0.2))
        let (folder, repository) = try await folder()
        try folder.use(inbox)
        folder.stop()
        await folder.scan()
        XCTAssertEqual(try repository.documentCount(), 1)
        XCTAssertTrue(try InboxFolder.candidates(in: inbox).isEmpty, "An imported file leaves the inbox")
        XCTAssertTrue(folder.status.contains("imported 1"), folder.status)
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("Processed/first.pdf")), bytes)

        try bytes.write(to: inbox.appendingPathComponent("first.pdf"))
        await folder.scan()
        XCTAssertEqual(try repository.documentCount(), 1, "Identical bytes are not imported twice")
        XCTAssertTrue(try InboxFolder.candidates(in: inbox).isEmpty)
        let copies = try InboxFolder.candidates(in: inbox.appendingPathComponent("Processed"))
        XCTAssertEqual(copies.count, 2)
        for url in copies { XCTAssertEqual(try Data(contentsOf: url), bytes) }
        XCTAssertEqual(folder.lastArrival?.duplicate, true)
    }
    private func makeOutput(_ name: String = "Filed") throws -> URL {
        let output = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    func testCustomDestinationSurvivesRelaunchAndDoesNotOverwriteCopies() async throws {
        let output = try makeOutput()
        let (first, _) = try await folder()
        try first.use(inbox, processed: output)
        first.stop()
        let bytes = try Data(contentsOf: pdf("scan.pdf"))
        let (reopened, repo) = try await folder()
        XCTAssertEqual(reopened.processedFolder?.standardizedFileURL.path, output.standardizedFileURL.path)
        await reopened.scan()
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("scan.pdf")), bytes)
        try bytes.write(to: inbox.appendingPathComponent("scan.pdf"))
        await reopened.scan()
        XCTAssertTrue(reopened.issues.isEmpty)
        XCTAssertEqual(try repo.documentCount(), 1)
        let copies = try InboxFiles.candidates(in: output)
        XCTAssertEqual(copies.count, 2)
        for copy in copies { XCTAssertEqual(try Data(contentsOf: copy), bytes) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Processed").path))
    }

    func testChangeAndResetOnlyAffectFutureMovesAndRespectPause() async throws {
        let (watcher, _) = try await folder()
        let output = try makeOutput()
        try watcher.use(inbox)
        watcher.setPaused(true)
        try watcher.setProcessedFolder(output)
        let file = try pdf("before.pdf")
        await watcher.scan()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        watcher.setPaused(false)
        watcher.stop()
        await watcher.scan()
        try watcher.setProcessedFolder(nil)
        watcher.stop()
        let (again, _) = try await folder()
        XCTAssertNil(again.customProcessedFolder)
        try pdf("after.pdf", shade: 0.8)
        await again.scan()
        XCTAssertEqual(try InboxFiles.candidates(in: output).map(\.lastPathComponent), ["before.pdf"])
        XCTAssertEqual(try InboxFiles.candidates(in: inbox.appendingPathComponent("Processed")).map(\.lastPathComponent), ["after.pdf"])
    }

    func testUnsafeDestinationsLeaveTheExistingChoiceAlone() async throws {
        let (watcher, _) = try await folder()
        let output = try makeOutput()
        try watcher.use(inbox, processed: output)
        watcher.stop()
        let link = base.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inbox)
        for target in [inbox, link, base.appendingPathComponent("Archive/Originals"), base.appendingPathComponent("Missing")] {
            XCTAssertThrowsError(try watcher.setProcessedFolder(target))
        }
        XCTAssertThrowsError(try watcher.use(output, processed: output))
        XCTAssertEqual(watcher.url, inbox)
        XCTAssertEqual(watcher.processedFolder, output)
        let (other, _) = try await folder(archive: "Other")
        XCTAssertNil(other.customProcessedFolder)
        watcher.stopUsing()
        let (again, _) = try await folder()
        XCTAssertNil(again.customProcessedFolder)
        XCTAssertFalse(again.needsProcessedReconnect)
    }

    func testUnavailableDestinationKeepsTheSourceAndCanBeRepaired() async throws {
        let output = try makeOutput()
        let (first, _) = try await folder()
        try first.use(inbox, processed: output)
        first.stop()
        try FileManager.default.removeItem(at: output)
        let file = try pdf("waiting.pdf")
        let bytes = try Data(contentsOf: file)
        let (watcher, repo) = try await folder()
        await watcher.scan()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try repo.documentCount(), 1)
        XCTAssertTrue(watcher.issues["waiting.pdf"]?.contains("Archived") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Processed").path))
        let repaired = try makeOutput("Recovered")
        try watcher.setProcessedFolder(repaired)
        watcher.stop()
        await watcher.scan()
        XCTAssertTrue(watcher.issues.isEmpty)
        XCTAssertEqual(try repo.documentCount(), 1)
        XCTAssertEqual(try Data(contentsOf: repaired.appendingPathComponent("waiting.pdf")), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testBrokenProcessedBookmarkNeverFallsBackToDefault() async throws {
        let (watcher, repo) = try await folder()
        try watcher.use(inbox)
        watcher.stop()
        defaults.set(Data("invalid".utf8), forKey: "\(InboxFolder.bookmarkKey).\(repo.archiveID).processed")
        let (again, _) = try await folder()
        XCTAssertTrue(again.needsProcessedReconnect)
        XCTAssertNil(again.processedFolder)
        let file = try pdf("waiting.pdf")
        await again.scan()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(again.issues["waiting.pdf"])
        try again.setProcessedFolder(nil)
        again.stop()
        await again.scan()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Processed/waiting.pdf").path))
    }

    func testFailedFileIsLeftInPlaceWithAnExplanation() async throws {
        let empty = inbox.appendingPathComponent("empty.pdf")
        try Data().write(to: empty)
        let (folder, repository) = try await folder()
        try folder.use(inbox)
        folder.stop()
        await folder.scan()
        XCTAssertEqual(try repository.documentCount(), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty.path), "A failed file stays for the owner")
        XCTAssertNotNil(folder.issues["empty.pdf"])
    }
    func testLegacyBookmarkNeedsExplicitReconnectionAndPauseBelongsToOneArchive() async throws {
        defaults.set(try inbox.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
                     forKey: InboxFolder.bookmarkKey)
        let (first, _) = try await folder()
        XCTAssertTrue(first.needsReconnect)
        XCTAssertNil(first.url)
        try first.use(inbox)
        first.setPaused(true)
        let (again, repository) = try await folder()
        XCTAssertTrue(again.paused)
        XCTAssertFalse(again.needsReconnect)
        try pdf("waiting.pdf")
        await again.scan(retry: true)
        XCTAssertEqual(try repository.documentCount(), 0)
        let (other, _) = try await folder(archive: "Household")
        XCTAssertNil(other.url)
        XCTAssertFalse(other.paused)
        XCTAssertFalse(other.needsReconnect)
    }

    func testPreviewSkipsLinksAndRejectsTheArchive() async throws {
        let source = try pdf("real.pdf")
        try FileManager.default.createSymbolicLink(at: inbox.appendingPathComponent("alias.pdf"), withDestinationURL: source)
        let count = try await InboxFiles.preview(inbox, archive: base.appendingPathComponent("Archive"))
        XCTAssertEqual(count, 1)
        do {
            _ = try await InboxFiles.preview(inbox, archive: base)
            XCTFail("Must not watch the managed archive")
        } catch ArchiveError.unsafePath {}
    }

    func testReplacementDuringImportIsNeverMovedWithTheFirstDocument() async throws {
        let source = try pdf("scan.pdf")
        let replacement = Data("next upload in progress".utf8)
        let (folder, repository) = try await folder { _ in
            do { try replacement.write(to: source, options: .atomic) } catch { XCTFail(error.localizedDescription) }
        }
        try folder.use(inbox)
        folder.stop()
        await folder.scan()
        XCTAssertEqual(try repository.documentCount(), 1)
        XCTAssertEqual(try Data(contentsOf: source), replacement)
        XCTAssertNotNil(folder.issues["scan.pdf"])
    }

    func testFailedMoveStillSchedulesProcessingAndRetryClearsIssue() async throws {
        let source = try pdf("scan.pdf")
        let block = inbox.appendingPathComponent("Processed")
        try Data().write(to: block)
        var events: [Bool] = []
        let (folder, repository) = try await folder { events.append($0.isDuplicate) }
        try folder.use(inbox)
        folder.stop()
        await folder.scan()
        XCTAssertEqual(events, [false])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(folder.issues["scan.pdf"]?.contains("Archived") == true)
        try FileManager.default.removeItem(at: block)
        await folder.scan(retry: true)
        XCTAssertEqual(events, [false, true])
        XCTAssertEqual(try repository.documentCount(), 1)
        XCTAssertTrue(folder.issues.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testDuplicateInTrashStaysInPlace() async throws {
        let source = try pdf("scan.pdf")
        let bytes = try Data(contentsOf: source)
        let (folder, repository) = try await folder()
        try folder.use(inbox)
        folder.stop()
        await folder.scan()
        let id = try XCTUnwrap(folder.lastArrival?.id)
        var document = try XCTUnwrap(repository.document(id))
        document.trashedAt = Date()
        try repository.update(document)
        try bytes.write(to: source)
        await folder.scan()
        XCTAssertTrue(folder.issues["scan.pdf"]?.contains("Trash") == true)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testFolderIsRememberedAcrossLaunches() async throws {
        let (first, _) = try await folder()
        try first.use(inbox)
        first.stop()
        let (second, _) = try await folder()
        XCTAssertEqual(second.url?.standardizedFileURL.path, inbox.standardizedFileURL.path)
        second.stopUsing()
        let (third, _) = try await folder()
        XCTAssertNil(third.url)
    }
}
