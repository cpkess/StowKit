import Foundation

struct UnderstandingInput: Sendable {
    static let defaultByteLimit = 4_000
    let document: HouseholdDocument
    let text: String
    let collections: [String]
    let truncated: Bool

    /// Preserve the heading and the end of the document, where totals and deadlines often appear.
    /// Cut only at character boundaries, including when OCR returns decomposed accents.
    static func excerpt(_ text: String, byteLimit: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > byteLimit else { return text }
        let gap = "\n[…]\n"
        let available = byteLimit - gap.utf8.count
        guard available > 0 else { return "" }
        let tail = available / 3
        var end = bytes.index(bytes.startIndex, offsetBy: available - tail)
        var start = bytes.index(bytes.endIndex, offsetBy: -tail)
        while end.samePosition(in: text) == nil { bytes.formIndex(before: &end) }
        while start.samePosition(in: text) == nil { bytes.formIndex(after: &start) }
        return String(text[..<end]) + gap + text[start...]
    }

    func limited(to byteLimit: Int) -> UnderstandingInput {
        guard text.utf8.count > byteLimit else { return self }
        return UnderstandingInput(document: document, text: Self.excerpt(text, byteLimit: byteLimit),
                                  collections: collections, truncated: true)
    }
}
struct DocumentUnderstanding: Codable, Sendable, Equatable {
    var title = ""
    var documentType = ""
    var collection = ""
    var correspondent = ""
    var tags: [String] = []
    var summary = ""
    var evidence = ""
    var confidence = 0.0
    var provider = "Local rules"
    var note = ""
    /// Names of the filing rules that also applied. Optional so results saved before rules decode.
    var rules: [String]?
    /// "yyyy-MM-dd" days and an amount as written, each checked against the text by `validated`.
    /// Optional so results saved before 1.5 still decode.
    var issuedOn: String?
    var dueOn: String?
    var expiresOn: String?
    var amount: String?
    /// People, organizations, and things named in the document; each checked against the text.
    var entities: [String]?
}
protocol DocumentIntelligenceProvider: Sendable {
    var inputByteLimit: Int { get }
    func understand(_ input: UnderstandingInput) async throws -> DocumentUnderstanding
}

extension DocumentIntelligenceProvider {
    var inputByteLimit: Int { UnderstandingInput.defaultByteLimit }

    /// Keep date detection and evidence matching off the main actor, including for custom providers.
    func validatedUnderstanding(_ input: UnderstandingInput) async throws -> DocumentUnderstanding {
        let result = try await understand(input)
        try Task.checkCancellation()
        return UnderstandingPolicy.validated(result, input: input)
    }
}

/// Confidence is a conservative filing heuristic, never a model's claimed probability.
enum UnderstandingPolicy {
    static let automaticThreshold = 0.90
    static let filingThreshold = 0.65
    static let reviewCeiling = 0.64
    static let fields = ["title", "summary", "correspondent", "collections", "tags", "review",
                         "documentDate", "documentType", "amount", "dueDate", "expiresAt", "entities"]
    static func validated(_ proposal: DocumentUnderstanding, input: UnderstandingInput) -> DocumentUnderstanding {
        var result = proposal
        result.title = String(result.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        result.summary = String(result.summary.prefix(600))
        result.correspondent = String(result.correspondent.prefix(120))
        result.tags = Array(Set(result.tags.map { String($0.prefix(40)) }.filter { !$0.isEmpty })).sorted().prefix(8).map { $0 }
        result.documentType = String(result.documentType.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let days = DocumentFacts.detectedDays(in: input.text)
        result.issuedOn = DocumentFacts.supportedDay(result.issuedOn, among: days)
        result.dueOn = DocumentFacts.supportedDay(result.dueOn, among: days)
        result.expiresOn = DocumentFacts.supportedDay(result.expiresOn, among: days)
        result.amount = DocumentFacts.supportedAmount(result.amount, in: input.text)
        let named = (result.entities ?? []).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)) }
            .filter { DocumentFacts.named($0, in: input.text) }
        var seen = Set<String>()
        let unique = named.filter { seen.insert($0.lowercased()).inserted }.prefix(5)
        result.entities = unique.isEmpty ? nil : Array(unique)
        if !result.correspondent.isEmpty && !DocumentFacts.named(result.correspondent, in: input.text) { result.correspondent = "" }
        if !input.collections.contains(result.collection) || !evidenceSupported(result.evidence, by: input.text) {
            result.collection = ""; result.confidence = 0
        }
        if !result.confidence.isFinite { result.confidence = 0 }
        result.confidence = min(1, max(0, result.confidence))
        if input.truncated {
            result.confidence = min(result.confidence, reviewCeiling)
            let note = "Only excerpts were analyzed. Check the full document before filing."
            if !result.note.contains(note) { result.note = [result.note, note].filter { !$0.isEmpty }.joined(separator: " ") }
        }
        return result
    }
    /// The model backs its collection with a quote. Measured on the owner's documents
    /// (2026-09-21), every quoted word was in the document, but the model reflows quotes: it
    /// changes spacing and punctuation and joins words from separate lines, so an exact character
    /// match rejected 3 of 4 correct collections. Words are compared instead: in order, or, for a
    /// quote of three or more words, all present. A word the document lacks still fails it.
    static func evidenceSupported(_ evidence: String, by text: String) -> Bool {
        func words(_ value: String) -> [String] { TextNormalization.searchKey(value).split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        let quote = words(evidence)
        guard !quote.isEmpty, quote.joined().count >= 5 else { return false }
        let source = words(text)
        guard source.count >= quote.count else { return false }
        if (0...(source.count - quote.count)).contains(where: { source[$0..<($0 + quote.count)].elementsEqual(quote) }) { return true }
        let present = Set(source)
        return quote.count >= 3 && quote.allSatisfy(present.contains)
    }
    /// Filing automatically needs text worth trusting. Two lines off a scan, or a transcription a
    /// language model produced, can support a confident and wrong conclusion — a birth certificate
    /// read as "life insurance" — so those documents wait in Inbox for the owner instead.
    /// `scanned` matters: a PDF whose own text layer holds one line really is a one-line document,
    /// while a scan that produced one line was mostly missed.
    static func canFileAutomatically(text: String, readByModel: Bool, scanned: Bool) -> Bool {
        guard !readByModel else { return false }
        guard scanned else { return true }
        return !TextQuality.looksUnusable(text, minimumWords: TextQuality.scannedPageMinimumWords)
    }
    static func merge(_ result: DocumentUnderstanding, into document: HouseholdDocument, protected: Set<String>,
                      explicit: Bool = false, trustworthyText: Bool = true) -> HouseholdDocument {
        var edited = document
        // A second model checking a guessed transcription is not independent verification.
        // Keep even dates and amounts in the suggestion until the owner has checked the image.
        guard explicit || trustworthyText else {
            if !protected.contains("review") { edited.needsReview = true }
            return edited
        }
        // Dates and an amount were checked against the text in `validated`, so they are filled even
        // when filing is uncertain; the document stays in Inbox for review either way.
        if !protected.contains("amount"), let amount = result.amount { edited.amount = amount }
        if !protected.contains("dueDate"), let day = result.dueOn.flatMap(DocumentFacts.date) { edited.dueDate = day }
        if !protected.contains("expiresAt"), let day = result.expiresOn.flatMap(DocumentFacts.date) { edited.expiresAt = day }
        // Date edits weren't tracked before 1.5, so an automatic suggestion only replaces a date
        // that is still the import default (the import day). Accepting explicitly may replace any.
        if !protected.contains("documentDate"), let day = result.issuedOn.flatMap(DocumentFacts.date),
           explicit || Calendar.current.isDate(document.documentDate, inSameDayAs: document.importedAt) { edited.documentDate = day }
        guard explicit || result.confidence >= filingThreshold else {
            if !protected.contains("review") { edited.needsReview = true }
            return edited
        }
        if !protected.contains("title") && !result.title.isEmpty { edited.title = result.title }
        if !protected.contains("summary") && !result.summary.isEmpty { edited.summary = result.summary }
        if !protected.contains("correspondent") && !result.correspondent.isEmpty { edited.correspondent = result.correspondent }
        if !protected.contains("collections") && !result.collection.isEmpty { edited.collections.insert(result.collection) }
        if !protected.contains("tags") && !result.tags.isEmpty { edited.tags = result.tags.joined(separator: ", ") }
        if !protected.contains("documentType") && !result.documentType.isEmpty { edited.documentType = result.documentType }
        if !protected.contains("entities"), let named = result.entities {
            var list = edited.entityList
            for name in named where !list.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { list.append(name) }
            edited.entities = list.joined(separator: ", ")
        }
        if !protected.contains("review") { edited.needsReview = explicit ? false : result.confidence < filingThreshold }

        return edited
    }
}
