import Foundation
import SwiftData

/// One Inbox document as the batch organizer shows it.
struct InboxBatchItem: Identifiable, Equatable, Sendable {
    let document: HouseholdDocument
    let state: String
    let suggestion: DocumentUnderstanding?
    let protectedFields: Set<String>
    let reliableText: Bool
    var id: UUID { document.id }
    var working: Bool { ["queued", "analyzing", "waitingText"].contains(state) }
    var suggestedCollection: String { protectedFields.contains("collections") ? "" : suggestion?.collection ?? "" }
    var canPreselect: Bool {
        guard state == "complete", reliableText, protectedFields.isEmpty, let suggestion,
              !suggestion.title.isEmpty, !suggestedCollection.isEmpty else { return false }
        return suggestion.confidence >= UnderstandingPolicy.automaticThreshold && suggestion.note.isEmpty
    }
}

/// Preview and save use the same policy. Reviewing is always intentional, even if the owner
/// previously returned the document to Inbox. Other manual changes, including clears, survive.
extension UnderstandingPolicy {
    static func reviewed(_ document: HouseholdDocument, suggestion: DocumentUnderstanding,
                         protected: Set<String>) -> HouseholdDocument {
        merge(suggestion, into: document, protected: protected.subtracting(["review"]), explicit: true)
    }
}

extension ArchiveRepository {
    /// Every document awaiting review, not just the loaded page of the list.
    func inboxBatchItems() throws -> [InboxBatchItem] {
        let records = try context.fetch(FetchDescriptor<Record>(predicate: #Predicate { $0.needsReview && $0.trashedAt == nil },
                                                                sortBy: [SortDescriptor(\.importedAt, order: .reverse)]))
        guard !records.isEmpty else { return [] }
        let ids = records.map(\.id)
        let analyses = try context.fetch(FetchDescriptor<Analysis>(predicate: #Predicate { ids.contains($0.documentID) }))
        let byID = Dictionary(uniqueKeysWithValues: analyses.map { ($0.documentID, $0) })
        let processing = try processingOverview(ids: ids).snapshots
        let names = Set(try collections().map(\.name))
        return records.map { record in
            let analysis = byID[record.id]
            let text = processing[record.id]
            let state = text?.state == .failed ? "readFailed" : analysis?.state ?? ""
            var suggestion = state == "complete" ? analysis?.snapshot.result : nil
            if let name = suggestion?.collection, !names.contains(name) { suggestion?.collection = "" }
            // Old suggestions can carry high confidence even on a barely legible scan.
            // Require a manual check for scans without reading page text on the main actor.
            let reliable = text?.state == .complete && text?.ocrPages == 0 && (text?.characterCount ?? 0) > 0
            return InboxBatchItem(document: record.document, state: state, suggestion: suggestion,
                                  protectedFields: Set(analysis?.protectedFields ?? []), reliableText: reliable)
        }
    }
    /// Queues fresh suggestions; documents already being read are left alone. Returns how many.
    @discardableResult
    func requestAnalyses(_ ids: [UUID]) throws -> Int {
        var queued = 0
        for id in ids {
            guard let record = try analysis(id), !["queued", "analyzing"].contains(record.state) else { continue }
            try requestAnalysis(id); queued += 1
        }
        return queued
    }
    /// A nil collection uses the suggestion. An empty string adds nothing. Only the detailed
    /// inspector, which explicitly warns about replacing edits, opts into that behavior.
    func acceptSuggestion(_ id: UUID, collection: String?, replaceEdits: Bool = false) throws {
        guard let document = try document(id), document.trashedAt == nil else { return }
        let job = try analysis(id)
        let protected = Set(job?.protectedFields ?? [])
        var result = (job?.state == "complete" || replaceEdits ? job?.snapshot.result : nil) ?? DocumentUnderstanding()
        let name = collection ?? result.collection
        result.collection = try collections().contains { $0.name == name } ? name : ""
        var reviewed = UnderstandingPolicy.reviewed(document, suggestion: result, protected: replaceEdits ? [] : protected)
        reviewed.modifiedAt = Date()
        if let job {
            var fields = protected
            fields.insert("review")
            if !result.title.isEmpty { fields.insert("title") }
            if !result.summary.isEmpty { fields.insert("summary") }
            if !result.correspondent.isEmpty { fields.insert("correspondent") }
            if !result.collection.isEmpty { fields.insert("collections") }
            if !result.tags.isEmpty { fields.insert("tags") }
            if !result.documentType.isEmpty { fields.insert("documentType") }
            if result.amount != nil { fields.insert("amount") }
            if result.dueOn != nil { fields.insert("dueDate") }
            if result.expiresOn != nil { fields.insert("expiresAt") }
            if result.issuedOn != nil { fields.insert("documentDate") }
            if result.entities != nil { fields.insert("entities") }
            job.protectedFields = fields.sorted()
        }
        try update(reviewed, manualFiling: collection != nil && !replaceEdits && collection != job?.snapshot.result?.collection)
    }
}
