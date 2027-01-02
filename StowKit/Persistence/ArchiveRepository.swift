import Foundation
import SwiftData

/// Only small metadata transactions run on the main actor. File I/O belongs to storage.
@MainActor final class ArchiveRepository {
    typealias Record = ArchiveSchemaV9.DocumentRecord
    let container: ModelContainer
    let archiveID: UUID
    let context: ModelContext

    init(root: URL, joiningArchiveID: UUID? = nil) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: ArchiveSchemaV9.self)
        let configuration = ModelConfiguration("StowKit", schema: schema,
            url: root.appendingPathComponent("Library.store"), cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, migrationPlan: ArchiveMigrationPlan.self, configurations: [configuration])
        context = ModelContext(container)
        context.autosaveEnabled = false
        if let archive = try context.fetch(FetchDescriptor<ArchiveSchemaV1.ArchiveRecord>()).first {
            if let joiningArchiveID, archive.id != joiningArchiveID { throw SyncRecoveryError.invalidPayload }
            archiveID = archive.id
        } else {
            let archive = ArchiveSchemaV1.ArchiveRecord()
            if let joiningArchiveID { archive.id = joiningArchiveID }
            archiveID = archive.id
            context.insert(archive)
            if joiningArchiveID == nil {
                for collection in LibraryCollection.defaults { context.insert(ArchiveSchemaV1.CollectionRecord(collection)) }
            }
            try context.save()
        }
    }

    func documentCount() throws -> Int { try context.fetchCount(FetchDescriptor<Record>()) }
    func documents() throws -> [HouseholdDocument] {
        try context.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.importedAt, order: .reverse)])).map(\.document)
    }
    func collections() throws -> [LibraryCollection] {
        let records = try context.fetch(FetchDescriptor<ArchiveSchemaV1.CollectionRecord>())
        let defaultOrder = LibraryCollection.defaults.map(\.name)
        return records.map { LibraryCollection(name: $0.name, symbol: $0.symbol) }.sorted {
            let lhs = defaultOrder.firstIndex(of: $0.name) ?? Int.max
            let rhs = defaultOrder.firstIndex(of: $1.name) ?? Int.max
            return lhs == rhs ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : lhs < rhs
        }
    }
    func matching(hash: String) throws -> HouseholdDocument? {
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.contentHash == hash })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first?.document
    }
    func insert(_ document: HouseholdDocument, recovered: PortableMetadata? = nil) throws {
        // Explicit duplicate handling avoids SwiftData's unique-attribute upsert changing metadata.
        guard try matching(hash: document.contentHash) == nil else { throw ArchiveError.duplicate }
        let analysis = ArchiveSchemaV4.AnalysisRecord(document.id)
        if let recovered, recovered.hash == document.contentHash, recovered.hasDetails {
            var names = Set(try collections().map { $0.name.lowercased() })
            for name in document.collections.sorted() where names.insert(name.lowercased()).inserted {
                context.insert(ArchiveSchemaV1.CollectionRecord(LibraryCollection(name: name, symbol: "folder")))
            }
            analysis.protectedFields = ["title", "correspondent", "collections", "documentDate", "tags",
                                        "amount", "documentType", "review", "expiresAt", "dueDate"]
            if recovered.fields["Summary"] != nil { analysis.protectedFields += ["summary", "entities"] }
        }
        context.insert(Record(document))
        context.insert(analysis)
        context.insert(ArchiveSchemaV2.ProcessingJobRecord(documentID: document.id, paused: document.trashedAt != nil))
        markSearchChanged(document.id)
        do { try journalDocument(document); try save() }
        catch { context.rollback(); throw error }
    }
    func update(_ document: HouseholdDocument, manualFiling: Bool = false) throws {
        let id = document.id
        let descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
        guard let record = try context.fetch(descriptor).first else { throw ArchiveError.missingRecord }
        if manualFiling, record.document.collections != document.collections {
            do { try noteFilingChoice(document) }
            catch { context.rollback(); throw error }
        }
        try protectManualChanges(from: record.document, to: document)
        record.updateMetadata(from: document)
        if let job = try processingJob(document.id) {
            if document.trashedAt != nil && (job.state == ProcessingState.queued.rawValue || job.snapshot.state.isActive) {
                job.state = ProcessingState.paused.rawValue
                job.updatedAt = Date()
            } else if document.trashedAt == nil && job.state == ProcessingState.paused.rawValue {
                job.state = ProcessingState.queued.rawValue
                job.updatedAt = Date()
            }
        }
        markSearchChanged(document.id)
        do { try journalDocument(document); try save() }
        catch { context.rollback(); throw error }
    }
    func addCollection(_ name: String) throws -> LibraryCollection {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !(try collections()).contains(where: { $0.name.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) else {
            throw ArchiveError.invalidCollection
        }
        let collection = LibraryCollection(name: trimmed, symbol: "folder")
        context.insert(ArchiveSchemaV1.CollectionRecord(collection))
        do { try journalCollection(collection); try save() }
        catch { context.rollback(); throw error }
        return collection
    }
    var onDocumentEdits: (([UUID]) -> Void)?
    func save() throws {
        // Observe only committed edits, including bulk changes, rules and cloud merges.
        let ids = onDocumentEdits == nil ? [] : context.changedModelsArray.compactMap { ($0 as? Record)?.id }
        do {
            try context.save()
            if !ids.isEmpty { onDocumentEdits?(ids) }
        }
        catch { context.rollback(); throw error }
    }
}

enum ArchiveError: LocalizedError {
    case duplicate, missingRecord, invalidCollection, unsupportedType, invalidDocument, changedSource, unsafePath, recoveryMismatch
    var errorDescription: String? {
        switch self {
        case .duplicate: "This document is already in the archive."
        case .missingRecord: "This document's metadata could not be found."
        case .invalidCollection: "Enter a unique collection name."
        case .unsupportedType: "Choose a PDF, JPEG, PNG, or HEIC file."
        case .invalidDocument: "The file is empty, damaged, or does not match its file type."
        case .changedSource: "The source changed while it was being copied. Please try again when it has finished saving."
        case .unsafePath: "The archive file path is invalid."
        case .recoveryMismatch: "An interrupted import could not be verified. Its recovery files have been retained."
        }
    }
}
