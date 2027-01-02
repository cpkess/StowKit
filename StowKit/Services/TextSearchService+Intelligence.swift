import Foundation
import SwiftData

extension TextSearchService {
    func analysisInput(_ document: HouseholdDocument, collections: [String],
                       byteLimit: Int = UnderstandingInput.defaultByteLimit) throws -> UnderstandingInput {
        let context = ModelContext(modelContainer)
        let id = document.id
        var descriptor = FetchDescriptor<Page>(predicate: #Predicate { $0.documentID == id }, sortBy: [SortDescriptor(\.pageIndex)])
        let count = try context.fetchCount(descriptor)
        // Bound both database reads and the text we assemble, even for a book-sized PDF.
        var truncated = count > 32
        descriptor.fetchLimit = truncated ? 24 : 32
        var pages = try context.fetch(descriptor)
        if truncated {
            descriptor.fetchOffset = count - 8
            descriptor.fetchLimit = 8
            pages.append(contentsOf: try context.fetch(descriptor))
        }
        var parts: [String] = []
        for page in pages {
            try Task.checkCancellation()
            if count > 32 && parts.count == 24 { parts.append("[…]") }
            if page.text.utf8.count > byteLimit { truncated = true }
            parts.append(UnderstandingInput.excerpt(page.text, byteLimit: byteLimit))
        }
        return UnderstandingInput(document: document, text: parts.joined(separator: "\n"),
                                  collections: collections, truncated: truncated).limited(to: byteLimit)
    }
    func recoverAnalysisQueue() throws {
        typealias Analysis = ArchiveSchemaV4.AnalysisRecord
        typealias Marker = ArchiveSchemaV3.MaintenanceRecord
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let key = "analysis-backfill-v4"
        if try context.fetch(FetchDescriptor<Marker>(predicate: #Predicate { $0.key == key })).isEmpty {
            var offset = 0
            while true {
                let batch = ModelContext(modelContainer)
                batch.autosaveEnabled = false
                var descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\.importedAt), SortDescriptor(\.id)])
                descriptor.fetchOffset = offset; descriptor.fetchLimit = 128
                let records = try batch.fetch(descriptor)
                if records.isEmpty { break }
                let ids = records.map(\.id)
                let known = Set(try batch.fetch(FetchDescriptor<Analysis>(predicate: #Predicate { ids.contains($0.documentID) })).map(\.documentID))
                let complete = "complete"
                let ready = Set(try batch.fetch(FetchDescriptor<Job>(predicate: #Predicate { ids.contains($0.documentID) && $0.state == complete })).map(\.documentID))
                for record in records where !known.contains(record.id) {
                    batch.insert(Analysis(record.id, state: record.trashedAt != nil ? "paused" : (ready.contains(record.id) ? "queued" : "waitingText"), protected: UnderstandingPolicy.fields))
                }
                try batch.save(); offset += records.count
            }
            context.insert(Marker(key)); try context.save()
        }
        let active = "analyzing"
        for job in try context.fetch(FetchDescriptor<Analysis>(predicate: #Predicate { $0.state == active })) {
            job.state = "queued"; job.revision += 1
        }
        try context.save()
    }
}

struct SimilarPair: Identifiable, Sendable {
    let first: HouseholdDocument
    let second: HouseholdDocument
    let overlap: Int
    let differentNumbers: Bool
    var id: String { first.id.uuidString + second.id.uuidString }
}

struct SimilarReport: Sendable {
    var pairs: [SimilarPair] = []
    var skipped = 0
    var limited = false
}

extension TextSearchService {
    /// Compare a bounded sample of three-word phrases. Hashes only live for this run.
    /// Cap common boilerplate postings so a folder of similar forms stays tractable.
    func similarDocuments() async throws -> SimilarReport {
        let context = ModelContext(modelContainer)
        var report = SimilarReport()
        var postings: [UInt64: [Int]] = [:]
        var samples: [(doc: HouseholdDocument, phraseCount: Int, numbers: Set<Int>)] = []
        let query = FetchDescriptor<Record>(predicate: #Predicate { $0.trashedAt == nil },
                                            sortBy: [SortDescriptor(\.importedAt, order: .reverse)])
        let records = try context.fetch(query)
        for (index, record) in records.enumerated() {
            try Task.checkCancellation()
            if index % 32 == 0 { await Task.yield() }
            let doc = record.document
            let input = try analysisInput(doc, collections: [], byteLimit: 16_384)
            let words = TextNormalization.searchKey(input.text).split { !$0.isLetter && !$0.isNumber }
            guard words.count >= 16 else { report.skipped += 1; continue }
            // Stable sampling across launches. This fingerprint only ranks phrases for review.
            let fingerprints = words.map { word in
                word.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
            }
            var all = Set<UInt64>()
            for i in 2..<fingerprints.count {
                let pair = (fingerprints[i-2] &* 1099511628211) ^ fingerprints[i-1]
                all.insert((pair &* 1099511628211) ^ fingerprints[i])
            }
            guard all.count >= 12 else { report.skipped += 1; continue }
            let phrases = Set(all.sorted().prefix(96))
            let numbers = Set(words.lazy.filter { $0.contains(where: \.isNumber) }.map(\.hashValue).prefix(128))
            var hits = [Int: Int]()
            for phrase in phrases {
                for position in postings[phrase] ?? [] { hits[position, default: 0] += 1 }
                if postings[phrase, default: []].count < 128 {
                    postings[phrase, default: []].append(samples.count)
                } else { report.limited = true }
            }
            for (position, count) in hits.sorted(by: { $0.key < $1.key }) {
                let other = samples[position]
                let overlap = 100 * count / max(phrases.count, other.phraseCount)
                guard overlap >= 76, other.doc.contentHash != doc.contentHash else { continue }
                report.pairs.append(.init(first: other.doc, second: doc, overlap: overlap,
                                          differentNumbers: other.numbers != numbers))
                if report.pairs.count == 200 { report.limited = true; break }
            }
            if report.pairs.count == 200 { break }
            samples.append((doc, phrases.count, numbers))
        }
        report.pairs.sort { $0.overlap > $1.overlap }
        return report
    }
}
