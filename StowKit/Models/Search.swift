import Foundation
import NaturalLanguage

struct SearchHit: Sendable {
    let document: HouseholdDocument
    let snippet: String
}
struct SearchPage: Sendable {
    var hits: [SearchHit]
    let total: Int
    let statistics: LibraryStatistics
}
struct LibraryStatistics: Equatable, Sendable {
    var documents = 0
    var inbox = 0
    var trash = 0
    var bytes: Int64 = 0
}

/// A name with how many documents carry it, for the home page's collections.
struct NamedCount: Identifiable, Equatable, Sendable {
    let name: String
    let count: Int
    var id: String { name }
}

/// What the home page shows at a glance. Every count comes from the same filters the sidebar and
/// filter bar use, so a number always matches the documents behind it.
struct HomeOverview: Equatable, Sendable {
    var statistics = LibraryStatistics()
    var overdue = 0
    var dueSoon = 0
    var expiringSoon = 0
    var unfiled = 0
    var collections: [NamedCount] = []
    /// Documents outside Trash: what the library shows.
    var active: Int { max(statistics.documents - statistics.trash, 0) }
    var needsAttention: Bool { statistics.inbox > 0 || overdue > 0 || dueSoon > 0 || expiringSoon > 0 || unfiled > 0 }
}

/// Treat all user input as literal words. Quoted groups are phrases; unquoted words are prefixes.
/// SQL and FTS operators are never accepted from user input.
enum SearchQuery {
    private static let filler: Set<String> = ["a", "an", "and", "for", "the", "did", "to", "my", "is", "on", "of", "how", "when", "what", "where", "much", "i", "was", "me", "find", "show", "pay", "paid", "in", "from", "with"]

    static func semanticQuery(_ input: String) -> (phrase: String, candidates: String)? {
        guard input.count <= 240, !input.contains("\""), !input.contains(where: \.isNumber) else { return nil }
        let words = input.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            .filter { !filler.contains($0) && $0.count > 1 }
        guard (2...8).contains(words.count) else { return nil }
        return (words.joined(separator: " "), words.map { clause($0, related: true) }.joined(separator: " OR "))
    }

    private static let vocabulary = [
        ["vehicle", "car", "automobile", "auto"], ["repair", "repairs", "maintenance", "servicing", "fix"],
        ["bill", "invoice", "statement"], ["dental", "dentist", "orthodontic"],
        ["home", "house", "residence"], ["tuition", "school", "education"],
        ["warranty", "guarantee"], ["prescription", "pharmacy", "medication"]
    ]
    private static func clause(_ word: String, related: Bool) -> String {
        let exact = "\"\(word)\"*"
        guard related, word.count >= 3, word.allSatisfy(\.isLetter) else { return exact }
        let key = word.lowercased()
        var alternatives = vocabulary.first(where: { $0.contains(key) }) ?? []
        if alternatives.isEmpty, let embedding = NLEmbedding.wordEmbedding(for: .english) {
            alternatives = embedding.neighbors(for: key, maximumCount: 3).compactMap { neighbor, distance in
                distance < 0.4 && neighbor.allSatisfy(\.isLetter) ? neighbor : nil
            }
        }
        let terms = [exact] + alternatives.filter { $0 != key }.map { "\"\($0)\"" }
        return terms.count == 1 ? exact : "(" + terms.joined(separator: " OR ") + ")"
    }
    static func expression(_ input: String, related: Bool = false) -> String? {
        var clauses: [String] = []
        var phrase = false
        for part in input.components(separatedBy: "\"") {
            let words = part.components(separatedBy: CharacterSet.alphanumerics.union(.nonBaseCharacters).inverted).filter { !$0.isEmpty }
            if phrase, !words.isEmpty { clauses.append("\"" + words.joined(separator: " ") + "\"") }
            else {
                for word in words { clauses.append(clause(word, related: related && clauses.count < 8)) }
            }
            phrase.toggle()
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: " AND ")
    }
}
