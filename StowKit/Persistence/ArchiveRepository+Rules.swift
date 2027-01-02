import Foundation
import SwiftData

/// Filing rules are kept per Mac, as JSON in a checkpoint row, so they need no schema change.
/// They don't sync: an unknown record type would stall sync on a Mac running 1.2.0 or earlier.
extension ArchiveRepository {
    private static let rulesKey = "filing-rules-v1"

    func filingRules() throws -> [FilingRule] { try storedJSON(Self.rulesKey) ?? [] }
    func saveFilingRules(_ rules: [FilingRule]) throws { try storeJSON(rules, Self.rulesKey) }
    /// The text read from a document, up to a limit, in page order.
    func pageText(_ id: UUID, limit: Int) throws -> String {
        var text = ""
        let pages = FetchDescriptor<Page>(predicate: #Predicate { $0.documentID == id }, sortBy: [SortDescriptor(\.pageIndex)])
        for page in try context.fetch(pages) {
            text += page.text + "\n"
            if text.count >= limit { break }
        }
        return text
    }
    func filingRuleInput(_ document: HouseholdDocument) throws -> FilingRuleInput {
        let id = document.id
        var text = ""
        let pages = FetchDescriptor<Page>(predicate: #Predicate { $0.documentID == id }, sortBy: [SortDescriptor(\.pageIndex)])
        for page in try context.fetch(pages) {
            text += page.text + "\n"
            if text.count >= FilingRuleInput.textLimit { break }
        }
        return FilingRuleInput(title: document.title, sender: document.correspondent, filename: document.originalFilename, text: text, documentType: document.documentType)
    }
    /// Called inside suggestion and bulk transactions; saving is the caller's job.
    func applyFilingRules(to document: HouseholdDocument, before: HouseholdDocument, protected: Set<String>) throws -> (HouseholdDocument, [String]) {
        let rules = try filingRules()
        guard !rules.isEmpty else { return (document, []) }
        return FilingRules.apply(rules, to: document, before: before, input: try filingRuleInput(document),
                                 protected: protected, collections: Set(try collections().map(\.name)))
    }
    /// Runs the rules over every document not in Trash. Only unprotected fields change, and a
    /// collection is only ever added here, never taken away.
    @discardableResult
    func applyFilingRulesToAll() throws -> Int {
        var changed = 0
        do {
            for record in try context.fetch(FetchDescriptor<Record>()) {
                let document = record.document
                guard document.trashedAt == nil, try canAutoFile(document.id) else { continue }
                let protected = Set(try analysis(document.id)?.protectedFields ?? UnderstandingPolicy.fields)
                var (edited, applied) = try applyFilingRules(to: document, before: document, protected: protected)
                guard !applied.isEmpty, edited != document else { continue }
                edited.modifiedAt = Date()
                record.updateMetadata(from: edited)
                markSearchChanged(document.id)
                try journalDocument(edited)
                changed += 1
            }
            try save()
        } catch { context.rollback(); throw error }
        return changed
    }

    // MARK: Saved views, stored the same way

    private static let savedViewsKey = "saved-views-v1"
    func savedViews() throws -> [SavedView] { try storedJSON(Self.savedViewsKey) ?? [] }
    func saveSavedViews(_ views: [SavedView]) throws { try storeJSON(views, Self.savedViewsKey) }

    // MARK: Entity kinds, stored the same way (lowercased name → kind)

    private static let entityKindsKey = "entity-kinds-v1"
    func entityKinds() throws -> [String: EntityKind] { try storedJSON(Self.entityKindsKey) ?? [:] }
    func saveEntityKinds(_ kinds: [String: EntityKind]) throws { try storeJSON(kinds, Self.entityKindsKey) }

    // MARK: Reminders already added from this Mac ("<document id>:<due|expires>" → reminder id)

    private static let remindersKey = "reminders-v1"
    func addedReminders() throws -> [String: String] { try storedJSON(Self.remindersKey) ?? [:] }
    func saveAddedReminders(_ reminders: [String: String]) throws { try storeJSON(reminders, Self.remindersKey) }

    // MARK: Pages Apple Intelligence read from the image, per document

    private static let modelReadKey = "model-read-pages-v1"
    /// Document ID to the page indexes a model read. Also carried in synced text blobs.
    func modelReadPages() throws -> [String: [Int]] { try storedJSON(Self.modelReadKey) ?? [:] }
    func wasReadByModel(_ id: UUID) -> Bool { ((try? modelReadPages())?[id.uuidString]?.isEmpty == false) }
    /// Called inside the transaction that saves the page, so the note and the text commit together.
    func noteModelRead(_ id: UUID, page: Int) throws {
        var pages = try modelReadPages()
        var indexes = pages[id.uuidString] ?? []
        guard !indexes.contains(page) else { return }
        indexes.append(page)
        pages[id.uuidString] = indexes.sorted()
        try writeJSON(pages, Self.modelReadKey)
    }
    /// Update in the same transaction as the page replacement or extraction reset.
    func replaceModelReadPages(_ id: UUID, indexes: [Int]) throws {
        var pages = try modelReadPages()
        guard pages[id.uuidString, default: []] != indexes else { return }
        pages[id.uuidString] = indexes.isEmpty ? nil : indexes
        try writeJSON(pages, Self.modelReadKey)
    }

    /// Per-Mac settings kept as JSON in a checkpoint row: no schema change, not synced.
    private func storedJSON<T: Decodable>(_ key: String) throws -> T? {
        guard let row = try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })).first,
              let data = row.value.data(using: .utf8), !data.isEmpty else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func storeJSON<T: Encodable>(_ value: T, _ key: String) throws {
        do { try writeJSON(value, key); try save() }
        catch { context.rollback(); throw error }
    }
    /// The write without the save, for callers already inside a transaction.
    private func writeJSON<T: Encodable>(_ value: T, _ key: String) throws {
        let text = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        if let row = try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })).first { row.value = text }
        else { context.insert(Checkpoint(key, value: text)) }
    }

    // MARK: Tags across the archive

    /// Renames a tag on every document outside Trash ("" removes it), matching without case. It is
    /// the owner's edit, so it goes through `update`: protected from suggestions and synced.
    @discardableResult
    func renameTag(_ old: String, to new: String) throws -> Int {
        try renameListItem(old, to: new, in: \.tagList) { $0.tags = $1 }
    }
    /// The same for a person or thing in "People & things".
    @discardableResult
    func renameEntity(_ old: String, to new: String) throws -> Int {
        try renameListItem(old, to: new, in: \.entityList) { $0.entities = $1 }
    }
    private func renameListItem(_ old: String, to new: String, in list: KeyPath<HouseholdDocument, [String]>,
                                write: (inout HouseholdDocument, String) -> Void) throws -> Int {
        let key = old.trimmingCharacters(in: .whitespaces).lowercased()
        let replacement = new.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: ";", with: " ")
        guard !key.isEmpty else { return 0 }
        var changed = 0
        for record in try context.fetch(FetchDescriptor<Record>()) {
            var document = record.document
            guard document.trashedAt == nil, document[keyPath: list].contains(where: { $0.lowercased() == key }) else { continue }
            var items: [String] = []
            for item in document[keyPath: list] {
                let value = item.lowercased() == key ? replacement : item
                if !value.isEmpty, !items.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { items.append(value) }
            }
            write(&document, items.joined(separator: ", "))
            document.modifiedAt = Date()
            try update(document)
            changed += 1
        }
        return changed
    }
}

struct FilingIdea: Identifiable, Equatable {
    struct Key: Hashable, Codable {
        let sender: String
        let type: String
        let collection: String
    }
    let id: Key
    let sender: String
    let type: String
    let examples: [HouseholdDocument]
    let matches: Int

    var rule: FilingRule {
        FilingRule(name: "\(sender) → \(id.collection)", field: .sender, algorithm: .exact,
                   terms: sender, collection: id.collection, markReviewed: false,
                   requiredType: type.isEmpty ? nil : type)
    }
}

extension ArchiveRepository {
    private static let ignoredIdeasKey = "ignored-filing-ideas-v1"
    private static let choicePrefix = "manual-filing-v1/"

    // One local marker per document, saved in the same transaction as the edit.
    // Do not retain a second copy of any sender, title or document text.
    func noteFilingChoice(_ doc: HouseholdDocument) throws {
        let key = Self.choicePrefix + doc.id.uuidString
        let row = try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })).first
        if doc.collections.count == 1, let collection = doc.collections.first {
            if let row { row.value = collection }
            else { context.insert(Checkpoint(key, value: collection)) }
        } else if let row { context.delete(row) }
    }

    func filingIdeas(includeHistory: Bool) throws -> [FilingIdea] {
        let ignored: Set<FilingIdea.Key> = try storedJSON(Self.ignoredIdeasKey) ?? []
        let rules = try filingRules()
        let allowed = Set(try collections().map(\.name))
        let prefix = Self.choicePrefix
        let markers = try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key.starts(with: prefix) }))
        var choices = [UUID: String]()
        for row in markers {
            if let id = UUID(uuidString: String(row.key.dropFirst(prefix.count))) { choices[id] = row.value }
        }
        if includeHistory {
            for job in try context.fetch(FetchDescriptor<Analysis>()) where job.protectedFields.contains("collections") {
                if choices[job.documentID] == nil { choices[job.documentID] = "" }
            }
        }
        guard choices.count >= 3 else { return [] }
        let live = try documents().filter { $0.trashedAt == nil && !$0.correspondent.isEmpty }
        let groups = Dictionary(grouping: live) { FilingRules.normalized($0.correspondent) }
        var ideas = [FilingIdea]()
        for (sender, docs) in groups where sender.count >= 3 && sender.contains(where: \.isLetter) {
            let examples = docs.filter { doc in
                guard let choice = choices[doc.id] else { return false }
                return choice.isEmpty ? !doc.needsReview : doc.collections.contains(choice)
            }
            for (type, records) in Dictionary(grouping: examples, by: { FilingRules.normalized($0.documentType) }) {
                // A sender-only rule would also match every typed record.
                guard (!type.isEmpty || examples.count == records.count), records.count >= 3, let first = records.min(by: { $0.id.uuidString < $1.id.uuidString }),
                      let target = first.collections.first, allowed.contains(target),
                      (type.isEmpty ? examples : records).allSatisfy({ $0.collections == [target] }) else { continue }
                let key = FilingIdea.Key(sender: sender, type: type, collection: target)
                guard !ignored.contains(key), !rules.contains(where: {
                    $0.field == .sender && $0.algorithm == .exact && FilingRules.normalized($0.terms) == sender &&
                    ($0.requiredType == nil || FilingRules.normalized($0.requiredType ?? "") == type) && !$0.collection.isEmpty
                }) else { continue }
                let count = docs.filter { type.isEmpty || FilingRules.normalized($0.documentType) == type }.count
                ideas.append(FilingIdea(id: key, sender: first.correspondent, type: type.isEmpty ? "" : first.documentType,
                    examples: records.sorted { $0.id.uuidString < $1.id.uuidString }, matches: count))
            }
        }
        return ideas.sorted { ($0.id.sender, $0.id.type) < ($1.id.sender, $1.id.type) }
    }

    func decideIdea(_ idea: FilingIdea, approve: Bool, includeHistory: Bool) throws -> [FilingRule] {
        guard try filingIdeas(includeHistory: includeHistory).contains(idea) else { throw ArchiveError.changedSource }
        var rules = try filingRules()
        if approve {
            rules.append(idea.rule)
            try saveFilingRules(rules)
        } else {
            var ignored: Set<FilingIdea.Key> = try storedJSON(Self.ignoredIdeasKey) ?? []
            ignored.insert(idea.id)
            try storeJSON(ignored, Self.ignoredIdeasKey)
        }
        return rules
    }
}

extension ArchiveRepository {
    func customFields(_ id: UUID) throws -> [String: String] { try storedJSON(LocalFields.key(id)) ?? [:] }
    func hasLocalFields() throws -> Bool {
        let prefix = LocalFields.prefix
        return try context.fetchCount(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key.starts(with: prefix) })) > 0
    }
    func removeFields(_ id: UUID) throws {
        let key = LocalFields.key(id)
        for row in try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })) { context.delete(row) }
    }
    func replaceFields(_ fields: [String: String], for id: UUID) throws {
        if fields.isEmpty { try removeFields(id) }
        else { try writeJSON(fields, LocalFields.key(id)) }
        markSearchChanged(id)
    }
    func saveCustomFields(_ fields: [String: String], for id: UUID) throws {
        guard let doc = try document(id), doc.trashedAt == nil else { throw ArchiveError.missingRecord }
        guard fields.count <= 64, Set(fields.keys.map(LocalFields.normalized)).count == fields.count,
              fields.allSatisfy({ LocalFields.valid($0.key, $0.value) }) else {
            throw NSError(domain: "StowKit.Fields", code: 1, userInfo: [NSLocalizedDescriptionKey: "Use up to 64 unique fields, with names up to 128 bytes and values up to 4096 bytes."])
        }
        do {
            try replaceFields(fields, for: id)
            try journalDocument(doc, custom: fields)
            try save()
        } catch { context.rollback(); throw error }
    }
}

struct ProcessingHistory: Codable, Sendable {
    struct Event: Identifiable, Codable, Sendable {
        var id = UUID()
        var date = Date()
        let label: String
    }
    var events: [Event] = []
    var before: HouseholdDocument?
    var after: HouseholdDocument?
    static func key(_ id: UUID) -> String { "processing-history-v1/" + id.uuidString }

    mutating func add(_ label: String) {
        events.insert(Event(label: label), at: 0)
        events = Array(events.prefix(30))
    }
}

extension ArchiveRepository {
    func history(_ id: UUID) throws -> ProcessingHistory {
        try storedJSON(ProcessingHistory.key(id)) ?? ProcessingHistory()
    }

    func recordStep(_ id: UUID, _ label: String) throws {
        var log = try history(id)
        log.add(label)
        try writeJSON(log, ProcessingHistory.key(id))
    }

    func recordFiling(before: HouseholdDocument, after: HouseholdDocument, provider: String) throws {
        var log = try history(after.id)
        var comparable = after
        comparable.modifiedAt = before.modifiedAt
        if comparable != before {
            log.before = before
            log.after = after
            log.add("Updated details with \(provider)")
        } else {
            if log.after == before { log.after = after }
            log.add("Reviewed with \(provider) · No changes")
        }
        try writeJSON(log, ProcessingHistory.key(after.id))
    }

    func undoFiling(_ id: UUID, event: UUID) throws {
        let key = ProcessingHistory.key(id)
        var log = try history(id)
        guard log.events.first?.id == event, var previous = log.before, let expected = log.after,
              previous.id == id, expected.id == id, previous.archiveID == archiveID,
              previous.contentHash == expected.contentHash, expected.trashedAt == nil,
              try document(id) == expected, try openConflictRecords("document:\(id)").isEmpty else {
            throw NSError(domain: "StowKit.History", code: 1, userInfo: [NSLocalizedDescriptionKey: "Details have changed. Reopen History to review the latest version."])
        }
        previous.modifiedAt = Date()
        log.before = nil; log.after = nil
        log.add("Undid automatic filing")
        do {
            try writeJSON(log, key)
            try update(previous)
        } catch { context.rollback(); throw error }
    }

    func restoreHistory(_ events: [ProcessingHistory.Event], for id: UUID) throws {
        var history = ProcessingHistory(events: events)
        history.add("Restored from backup")
        try writeJSON(history, ProcessingHistory.key(id))
    }

    func clearHistory(_ id: UUID) throws {
        let key = ProcessingHistory.key(id)
        for row in try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })) { context.delete(row) }
    }
}
