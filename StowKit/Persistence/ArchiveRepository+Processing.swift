import Foundation
import SwiftData

extension ArchiveRepository {
    typealias Job = ArchiveSchemaV2.ProcessingJobRecord
    typealias Page = ArchiveSchemaV2.PageTextRecord

    func document(_ id: UUID) throws -> HouseholdDocument? {
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first?.document
    }
    func processingJob(_ id: UUID) throws -> Job? {
        var descriptor = FetchDescriptor<Job>(predicate: #Predicate { $0.documentID == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
    func processingSnapshots() throws -> [UUID: ProcessingSnapshot] {
        Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Job>()).map { ($0.documentID, $0.snapshot) })
    }
    func nextProcessingJob() throws -> ProcessingSnapshot? {
        let queued = ProcessingState.queued.rawValue
        var descriptor = FetchDescriptor<Job>(predicate: #Predicate { $0.state == queued }, sortBy: [SortDescriptor(\.createdAt)])
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first?.snapshot
    }
    @discardableResult func setProcessingState(_ id: UUID, _ state: ProcessingState, error: String? = nil) throws -> ProcessingSnapshot {
        guard let job = try processingJob(id) else { throw ArchiveError.missingRecord }
        if state == .extractingText && job.state == ProcessingState.queued.rawValue { job.attempts += 1 }
        job.failedStage = state == .failed ? job.snapshot.state.label : nil
        job.lastError = error
        if state == .complete { try queueAnalysis(id); try queueTextUpload(id) }
        if state == .complete {
            try recordStep(id, "Text ready · \(job.completedPages) pages · \(job.ocrPages) OCR")
        } else if state == .failed {
            try recordStep(id, "Reading failed")
        }
        job.state = state.rawValue
        job.updatedAt = Date()
        markSearchChanged(id)
        try save()
        return job.snapshot
    }
    func setPageCount(_ id: UUID, count: Int) throws -> ProcessingSnapshot {
        guard count > 0, let job = try processingJob(id) else { throw ArchiveError.invalidDocument }
        if job.pageCount != 0 && job.pageCount != count {
            throw ProcessingError.pageCountChanged
        }
        guard job.completedPages <= count else { throw ProcessingError.invalidCheckpoint }
        job.pageCount = count
        job.updatedAt = Date()
        markSearchChanged(id)
        try save()
        return job.snapshot
    }
    /// Page text and the resume checkpoint are committed in the same database transaction.
    func savePage(_ id: UUID, index: Int, result: ExtractedPage) throws -> ProcessingSnapshot {
        guard let job = try processingJob(id), index == job.completedPages, index < job.pageCount else {
            throw ProcessingError.invalidCheckpoint
        }
        context.insert(Page(documentID: id, pageIndex: index, page: result))
        if result.readByModel { try noteModelRead(id, page: index) }
        job.completedPages = index + 1
        job.characterCount += result.text.count
        if result.method == .ocr { job.ocrPages += 1 }
        job.state = ProcessingState.extractingText.rawValue
        job.updatedAt = Date()
        markSearchChanged(id)
        try save()
        return job.snapshot
    }
    func retryProcessing(_ id: UUID, restart: Bool = false) throws -> ProcessingSnapshot {
        guard let job = try processingJob(id), let document = try document(id) else { throw ArchiveError.missingRecord }
        guard !job.snapshot.state.isActive else { return job.snapshot }
        if restart {
            try queueAnalysis(id, reset: true)
            let pages = try context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.documentID == id }))
            for page in pages { context.delete(page) }
            try replaceModelReadPages(id, indexes: [])
            job.completedPages = 0; job.pageCount = 0; job.characterCount = 0; job.ocrPages = 0
        }
        try recordStep(id, restart ? "Requested a fresh reading" : "Retried reading")
        job.state = document.trashedAt == nil ? ProcessingState.queued.rawValue : ProcessingState.paused.rawValue
        job.lastError = nil; job.failedStage = nil; job.updatedAt = Date()
        markSearchChanged(id)
        try save()
        return job.snapshot
    }
}

enum ProcessingError: LocalizedError {
    case lockedPDF, invalidCheckpoint, pageCountChanged, unreadablePage, missingOriginal
    var errorDescription: String? {
        switch self {
        case .lockedPDF: "This PDF is password-protected. Open a copy, save an unlocked PDF, and import that copy to extract its text."
        case .invalidCheckpoint: "The saved processing checkpoint is invalid. Use Extract Again to start over."
        case .pageCountChanged: "The PDF page count has changed. Use Extract Again to start over."
        case .unreadablePage: "This page could not be read. Your original remains archived; retry text extraction when it is available."
        case .missingOriginal: "The archived original is unavailable. Restore the original file from your backup, then retry."
        }
    }
}

extension ArchiveRepository {
    func processingOverview(ids: [UUID]) throws -> (snapshots: [UUID: ProcessingSnapshot], pending: Int) {
        let extracting = "extractingText", saving = "savingText", queued = "queued"
        let descriptor = FetchDescriptor<Job>(predicate: #Predicate { ids.contains($0.documentID) || $0.state == extracting || $0.state == saving })
        let snapshots = Dictionary(uniqueKeysWithValues: try context.fetch(descriptor).map { ($0.documentID, $0.snapshot) })
        let pending = try context.fetchCount(FetchDescriptor<Job>(predicate: #Predicate { $0.state == queued || $0.state == extracting || $0.state == saving }))
        return (snapshots, pending)
    }
}
