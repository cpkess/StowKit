import XCTest
import CryptoKit
@testable import StowKit

@MainActor final class InboxBatchTests: XCTestCase {
    private var root: URL!
    private var repository: ArchiveRepository!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StowKitInboxBatch-\(UUID())")
        repository = try ArchiveRepository(root: root)
    }
    override func tearDown() async throws { repository = nil; try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func insert(_ title: String, review: Bool = true, text: String = "Fictional statement",
                        method: ExtractionMethod = .embedded) throws -> HouseholdDocument {
        let bytes = Data("Fictional batch bytes \(title)".utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let id = UUID(), date = Date()
        var document = HouseholdDocument(id: id, archiveID: repository.archiveID, title: title, originalFilename: "\(title).pdf",
            documentDate: date, importedAt: date, modifiedAt: date, contentType: "com.adobe.pdf", contentHash: hash,
            fileSize: Int64(bytes.count), relativePath: "Originals/\(id.uuidString.prefix(2))/\(id).pdf")
        document.needsReview = review
        try repository.insert(document)
        _ = try repository.setPageCount(id, count: 1)
        _ = try repository.savePage(id, index: 0, result: .init(text: text, method: method))
        _ = try repository.setProcessingState(id, .complete)
        return try XCTUnwrap(repository.document(id))
    }
    private func suggest(_ document: HouseholdDocument, _ result: DocumentUnderstanding) throws {
        let analysis = try XCTUnwrap(repository.analysis(document.id)); analysis.state = "analyzing"
        try repository.finishAnalysis(document.id, revision: analysis.revision, result: result)
    }

    func testItemsAreEveryDocumentAwaitingReviewOutsideTrash() throws {
        let waiting = try insert("Waiting")
        try insert("Reviewed", review: false)
        var trashed = try insert("Trashed"); trashed.trashedAt = Date(); try repository.update(trashed)
        XCTAssertEqual(try repository.inboxBatchItems().map(\.id), [waiting.id])
    }
    func testSuggestForAllSkipsDocumentsAlreadyBeingRead() throws {
        let idle = try insert("Idle"), busy = try insert("Busy")
        try suggest(idle, DocumentUnderstanding(title: "Idle", confidence: 0.3))
        XCTAssertEqual(try repository.analysis(idle.id)?.state, "complete")
        let running = try XCTUnwrap(repository.analysis(busy.id)); running.state = "analyzing"; try repository.save()
        let before = running.revision
        XCTAssertEqual(try repository.requestAnalyses([idle.id, busy.id]), 1)
        XCTAssertEqual(try repository.analysis(idle.id)?.state, "queued")
        XCTAssertEqual(try repository.analysis(busy.id)?.revision, before, "an analysis in flight isn't restarted")
    }
    func testAcceptingWithAChosenCollectionOverridesTheSuggestion() throws {
        let document = try insert("Bill")
        try suggest(document, DocumentUnderstanding(title: "Electric bill", collection: "Home", correspondent: "", summary: "A bill.", confidence: 0.3))
        try repository.acceptSuggestion(document.id, collection: "Financial")
        let accepted = try XCTUnwrap(repository.document(document.id))
        XCTAssertEqual(accepted.collections, ["Financial"])
        XCTAssertEqual(accepted.title, "Electric bill")
        XCTAssertFalse(accepted.needsReview)
        XCTAssertTrue(try XCTUnwrap(repository.analysis(document.id)).protectedFields.contains("collections"), "the owner's choice is protected")
        XCTAssertTrue(try repository.inboxBatchItems().isEmpty)
    }
    func testAcceptingWithoutASuggestionOrWithAnUnknownCollection() throws {
        let plain = try insert("Plain")
        try repository.acceptSuggestion(plain.id, collection: "Medical")
        XCTAssertEqual(try repository.document(plain.id)?.collections, ["Medical"])
        let other = try insert("Other")
        try repository.acceptSuggestion(other.id, collection: "Deleted Collection")
        let accepted = try XCTUnwrap(repository.document(other.id))
        XCTAssertTrue(accepted.collections.isEmpty)
        XCTAssertFalse(accepted.needsReview)
    }
    func testUseSuggestionsStillAcceptsTheSuggestedCollection() throws {
        let document = try insert("Policy")
        try suggest(document, DocumentUnderstanding(title: "Policy", collection: "Insurance", confidence: 0.3))
        try repository.acceptAnalysis(document.id)
        XCTAssertEqual(try repository.document(document.id)?.collections, ["Insurance"])
    }

    func testInboxAcceptanceKeepsEditsAndClearedFieldsWhileCompletingReview() throws {
        var document = try insert("Bill")
        document.title = "Owner's title"
        document.collections = ["Insurance"]
        document.amount = "$5"
        document.dueDate = document.importedAt
        document.tags = "check"
        document.needsReview = false
        try repository.update(document)
        document.collections = []
        document.tags = ""
        document.dueDate = nil
        document.needsReview = true
        try repository.update(document)
        try suggest(document, DocumentUnderstanding(title: "Another title", collection: "Financial",
            correspondent: "Power Company", tags: ["payment"], confidence: 0.4, dueOn: "2026-10-01", amount: "$8"))

        let item = try XCTUnwrap(repository.inboxBatchItems().first)
        XCTAssertFalse(item.canPreselect)
        XCTAssertEqual(item.suggestedCollection, "")
        let preview = UnderstandingPolicy.reviewed(item.document, suggestion: try XCTUnwrap(item.suggestion),
                                                   protected: item.protectedFields)
        XCTAssertEqual(preview.title, document.title)
        XCTAssertEqual(preview.amount, "$5")
        XCTAssertEqual(preview.correspondent, "Power Company")
        XCTAssertNil(preview.dueDate)
        XCTAssertTrue(preview.tags.isEmpty)
        XCTAssertTrue(preview.collections.isEmpty)
        XCTAssertFalse(preview.needsReview)
        XCTAssertTrue(try XCTUnwrap(repository.document(document.id)).needsReview, "Preview must not commit changes")

        try repository.acceptSuggestion(document.id, collection: nil)
        var accepted = try XCTUnwrap(repository.document(document.id))
        accepted.modifiedAt = preview.modifiedAt
        XCTAssertEqual(accepted, preview)
        XCTAssertTrue(try repository.inboxBatchItems().isEmpty)
    }

    func testBatchCollectionChoiceKeepsEditsMadeAfterOpeningTheSheet() throws {
        var document = try insert("Policy")
        try suggest(document, DocumentUnderstanding(title: "Car insurance", collection: "Insurance", confidence: 0.4))
        let before = try XCTUnwrap(repository.inboxBatchItems().first)
        document.title = "My policy"
        try repository.update(document)
        let after = try XCTUnwrap(repository.inboxBatchItems().first)
        XCTAssertNotEqual(before, after)
        try repository.acceptSuggestion(document.id, collection: "Vehicles")
        let accepted = try XCTUnwrap(repository.document(document.id))
        XCTAssertEqual(accepted.title, document.title)
        XCTAssertEqual(accepted.collections, ["Vehicles"])
        XCTAssertFalse(accepted.needsReview)
    }

    func testOnlyConfidentUneditedSuggestionsFromEmbeddedTextStartChecked() throws {
        // Simulate suggestions already in the archive, including high-confidence scans
        // saved before the text-quality safeguard was introduced.
        let plain = try insert("Plain"), scan = try insert("Scan", method: .ocr)
        var edited = try insert("Edited")
        edited.amount = "$1"
        try repository.update(edited)
        let uncertain = try insert("Uncertain"), unknown = try insert("Unknown"), pending = try insert("Pending")
        for document in [plain, scan, edited, uncertain, unknown, pending] {
            let result = DocumentUnderstanding(title: "Receipt", collection: document.id == unknown.id ? "Removed" : "Receipts",
                                               confidence: document.id == uncertain.id ? 0.64 : 0.95)
            let analysis = try XCTUnwrap(repository.analysis(document.id))
            analysis.state = document.id == pending.id ? "analyzing" : "complete"
            analysis.resultData = try JSONEncoder().encode(result)
        }
        try repository.save()
        let items = try repository.inboxBatchItems()
        XCTAssertEqual(items.filter(\.canPreselect).map(\.id), [plain.id])
        XCTAssertNil(items.first { $0.id == pending.id }?.suggestion, "Don't offer stale results during analysis")
        XCTAssertEqual(items.first { $0.id == unknown.id }?.suggestedCollection, "")
    }

    func testOnlyExplicitInspectorOverrideReplacesEditedTitle() throws {
        var document = try insert("Policy")
        document.title = "My title"
        try repository.update(document)
        try suggest(document, DocumentUnderstanding(title: "Suggested title", collection: "Insurance", confidence: 0.4))
        try repository.acceptSuggestion(document.id, collection: nil)
        XCTAssertEqual(try repository.document(document.id)?.title, "My title")
        XCTAssertEqual(try repository.document(document.id)?.collections, ["Insurance"])
        try repository.acceptAnalysis(document.id)
        XCTAssertEqual(try repository.document(document.id)?.title, "Suggested title")
    }
}
