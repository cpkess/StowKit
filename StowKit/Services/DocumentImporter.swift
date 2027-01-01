import Foundation

struct ImportResult {
    let document: HouseholdDocument
    let isDuplicate: Bool
    var sourceHash: String?
}

@MainActor final class DocumentImporter {
    let repository: ArchiveRepository
    let storage: DocumentStorageManager
    init(repository: ArchiveRepository, storage: DocumentStorageManager) {
        self.repository = repository
        self.storage = storage
    }
    func importFile(_ source: URL) async throws -> ImportResult {
        try await repository.prepareDeletionIndex()
        let receipt = try await storage.stage(source)
        do {
            let result = try await commit(receipt)
            // A deletion may have arrived during the final file operation.
            try repository.requireImportable(hash: receipt.contentHash)
            return result
        } catch ArchiveRepository.DeletionError.previouslyDeleted {
            // This fresh attempt still has its source. Never discard a recovery receipt here.
            try await storage.discardRejectedImport(receipt)
            throw ArchiveRepository.DeletionError.previouslyDeleted
        }
    }
    func recover() async throws -> Int {
        let scan = try await storage.pendingReceipts()
        if !scan.receipts.isEmpty { try await repository.prepareDeletionIndex() }
        var count = 0
        var errors = scan.errors
        // A damaged recovery record must not prevent other valid imports from being committed.
        for receipt in scan.receipts {
            do { _ = try await commit(receipt); count += 1 }
            catch { errors.append("\(receipt.originalFilename): \(error.localizedDescription)") }
        }
        if !errors.isEmpty {
            throw NSError(domain: "StowKit.Recovery", code: 1, userInfo: [NSLocalizedDescriptionKey: errors.joined(separator: "\n")])
        }
        return count
    }
    private func commit(_ receipt: ImportReceipt) async throws -> ImportResult {
        try repository.requireImportable(hash: receipt.contentHash)
        if let existing = try repository.matching(hash: receipt.contentHash) {
            return try await duplicate(receipt, existing: existing)
        }
        try await storage.promote(receipt)
        // Another caller may have committed or deleted the same hash during promotion.
        try repository.requireImportable(hash: receipt.contentHash)
        if let existing = try repository.matching(hash: receipt.contentHash) {
            return try await duplicate(receipt, existing: existing)
        }
        var document = receipt.document(archiveID: repository.archiveID)
        receipt.metadata?.apply(to: &document)
        try repository.insert(document, recovered: receipt.metadata)
        // If cleanup fails, the committed document is still safe; replay will deduplicate it.
        try? await storage.finish(receipt)
        return ImportResult(document: document, isDuplicate: false, sourceHash: receipt.sourceHash)
    }
    private func duplicate(_ receipt: ImportReceipt, existing: HouseholdDocument) async throws -> ImportResult {
        let state = try repository.originalCloudState(existing.id)
        let verified = state?.cloudVerified == true
        // For remote-only records an installed original is evidence of a verified download.
        if state?.remote == true && !verified { _ = try await storage.localOriginal(for: existing) }
        try await storage.discardDuplicate(receipt, existing: existing, restoreVerifiedCopy: verified)
        return ImportResult(document: existing, isDuplicate: true, sourceHash: receipt.sourceHash)
    }
}
