import Foundation
import SwiftData

/// Permanent deletion. Moving to Trash stays the recoverable step; this is the only path that
/// removes a document everywhere. Local rows go in one transaction with a content-free tombstone
/// (`journalTombstone`); files and iCloud content are cleaned up afterwards from durable lists
/// kept in the checkpoint table, so a crash between steps leaves work to finish, never orphans.
extension ArchiveRepository {
    enum DeletionError: LocalizedError {
        case notInTrash, previouslyDeleted
        var errorDescription: String? {
            switch self {
            case .notInTrash: "Only documents in Trash can be deleted permanently."
            case .previouslyDeleted: "An identical document was permanently deleted from this archive. StowKit can’t import the same file again. Keep the source file."
            }
        }
    }
    private static let filePurge = "purge-files:"
    private static let cloudPurge = "purge-cloud:"
    private static let deletedHash = "deleted-original:"

    /// Older tombstones are keyed by a local UUID, so their hash cannot be looked up directly.
    /// Read the journal once off the main actor. New deletions update the index in the same save.
    func prepareDeletionIndex() async throws {
        let key = "deleted-original-index-v1"
        guard try checkpointValue(key) == nil else { return }
        let store = container
        let hashes = try await Task.detached {
            let reader = ModelContext(store)
            var hashes = Set<String>()
            let marker = Data("\"deleted\"".utf8)
            try reader.enumerate(FetchDescriptor<ArchiveSchemaV5.SyncRecord>(), batchSize: 128) { row in
                guard row.key.hasPrefix("document:"), row.payload.range(of: marker) != nil else { return }
                let metadata = try JSONDecoder().decode(SyncMetadata.self, from: row.payload)
                if metadata.isTombstone, case .text(let hash) = metadata.fields["contentHash"]?.value {
                    hashes.insert(hash)
                }
            }
            return hashes
        }.value
        do {
            for hash in hashes { try setCheckpoint(Self.deletedHash + hash, "deleted") }
            try setCheckpoint(key, "done")
            try save()
        } catch { context.rollback(); throw error }
    }

    func requireImportable(hash: String) throws {
        if try hasDeletionMarker(hash: hash) { throw DeletionError.previouslyDeleted }
    }
    func hasDeletionMarker(hash: String) throws -> Bool {
        try checkpointValue(Self.deletedHash + hash) != nil
    }

    /// Delete documents that are in Trash, here and — once synced — from iCloud and every Mac.
    func permanentlyDelete(_ ids: [UUID]) throws {
        do {
            for id in ids {
                guard let document = try document(id) else { continue }
                guard document.trashedAt != nil else { throw DeletionError.notInTrash }
                let textEmpty = (try processingJob(id)?.snapshot.characterCount ?? 0) == 0
                try journalTombstone(documentID: id, contentHash: document.contentHash)
                try setCheckpoint(Self.deletedHash + document.contentHash, "deleted")
                try removeLocalRecords(document)
                // Waits for the tombstone to reach iCloud before its content is deleted there.
                try setCheckpoint(Self.cloudPurge + document.contentHash, "waiting|" + (textEmpty ? "keep-text" : "text"))
            }
            try save()
        } catch { context.rollback(); throw error }
    }

    /// A tombstone arrived from iCloud: remove this Mac's copy and drop any unsent edits to it.
    /// Throws when the payload is not a well-formed tombstone for this archive.
    func applyIncomingTombstone(_ wire: SyncMetadata) throws {
        guard wire.formatVersion == 1, wire.archiveID == archiveID, wire.isTombstone,
              case .text(let hash) = wire.fields["contentHash"]?.value,
              hash.count == 64, hash == hash.lowercased(), hash.allSatisfy(\.isHexDigit),
              case .text(let identity) = wire.fields["id"]?.value,
              identity == CloudDocumentIdentity.id(archive: archiveID, hash: hash).uuidString,
              wire.recordKey == "document:\(identity)" else { throw SyncRecoveryError.invalidPayload }
        // A new Mac can receive a deletion without ever seeing the original document.
        try setCheckpoint(Self.deletedHash + hash, "deleted")
        guard let document = try matching(hash: hash) else {
            try removePendingTextDownload(hash)
            return
        }
        let key = "document:\(document.id.uuidString)"
        try removeLocalRecords(document)
        // Replace any pending local edit with the tombstone and mark it sent: the deletion wins.
        let payload = try JSONEncoder().encode(SyncMetadata(archiveID: archiveID, recordKey: key, fields: wire.fields))
        if let record = try syncRecord(key) { record.payload = payload; record.pending = false }
        else { let record = SyncRecord(key: key, operationID: UUID(), payload: payload); record.pending = false; context.insert(record) }
        for conflict in try openConflictRecords(key) { conflict.status = "superseded" }
    }

    /// Called once iCloud has accepted a tombstone, making its content safe to delete there.
    func tombstoneAccepted(_ metadata: SyncMetadata) throws {
        guard metadata.isTombstone, case .text(let hash) = metadata.fields["contentHash"]?.value,
              let value = try checkpointValue(Self.cloudPurge + hash), value.hasPrefix("waiting|") else { return }
        try setCheckpoint(Self.cloudPurge + hash, "ready|" + value.dropFirst("waiting|".count))
    }
    private func removePendingTextDownload(_ hash: String) throws {
        for row in try context.fetch(FetchDescriptor<TextDownload>(predicate: #Predicate { $0.sourceHash == hash })) {
            context.delete(row)
        }
    }
    func pendingFilePurges() throws -> [(id: UUID, relativePath: String)] {
        try checkpoints(prefix: Self.filePurge).compactMap { key, value in
            UUID(uuidString: String(key.dropFirst(Self.filePurge.count))).map { ($0, value) }
        }
    }
    func pendingCloudPurges() throws -> [(hash: String, keepText: Bool)] {
        try checkpoints(prefix: Self.cloudPurge).compactMap { key, value in
            guard value.hasPrefix("ready|") else { return nil }
            return (String(key.dropFirst(Self.cloudPurge.count)), value.hasSuffix("keep-text"))
        }
    }
    func completeFilePurge(_ id: UUID) throws { try clearCheckpoint(Self.filePurge + id.uuidString) }
    func completeCloudPurge(_ hash: String) throws { try clearCheckpoint(Self.cloudPurge + hash) }

    private func removeLocalRecords(_ document: HouseholdDocument) throws {
        let id = document.id, hash = document.contentHash
        try clearHistory(id)
        try removeFields(id)
        for record in try context.fetch(FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })) { context.delete(record) }
        if let analysis = try analysis(id) { context.delete(analysis) }
        if let job = try processingJob(id) { context.delete(job) }
        for page in try context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.documentID == id })) { context.delete(page) }
        try replaceModelReadPages(id, indexes: [])
        if let state = try originalCloudState(id) { context.delete(state) }
        for row in try context.fetch(FetchDescriptor<ArchiveSchemaV7.Membership>(predicate: #Predicate { $0.documentID == id })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<ArchiveSchemaV7.TextUpload>(predicate: #Predicate { $0.documentID == id })) { context.delete(row) }
        try removePendingTextDownload(hash)
        for conflict in try openConflictRecords("document:\(id.uuidString)") { conflict.status = "superseded" }
        markSearchChanged(id)
        try setCheckpoint(Self.filePurge + id.uuidString, document.relativePath)
    }

    private func checkpointValue(_ key: String) throws -> String? {
        try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })).first?.value
    }
    private func setCheckpoint(_ key: String, _ value: String) throws {
        if let row = try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })).first { row.value = value }
        else { context.insert(Checkpoint(key, value: value)) }
    }
    private func clearCheckpoint(_ key: String) throws {
        for row in try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key == key })) { context.delete(row) }
        try save()
    }
    private func checkpoints(prefix: String) throws -> [(String, String)] {
        try context.fetch(FetchDescriptor<Checkpoint>(predicate: #Predicate { $0.key.starts(with: prefix) }))
            .filter { !$0.value.isEmpty }.map { ($0.key, $0.value) }
    }
}
