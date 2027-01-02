import Foundation

/// Narrows the current view, alongside the sidebar destination and the search text. Every part
/// is optional; an empty filter changes nothing. Date bounds are computed when a query runs, so a
/// saved "this year" stays this year.
struct LibraryFilter: Codable, Equatable, Hashable, Sendable {
    enum Period: Codable, Hashable, Sendable {
        case last30Days, thisYear, lastYear, year(Int), range(Date, Date)
        var label: String {
            switch self {
            case .last30Days: "Last 30 days"
            case .thisYear: "This year"
            case .lastYear: "Last year"
            case .year(let year): String(year)
            case .range(let start, let end): "\(start.formatted(date: .numeric, time: .omitted)) – \(end.formatted(date: .numeric, time: .omitted))"
            }
        }
        func bounds(now: Date = Date(), calendar: Calendar = .current) -> (Date, Date) {
            let year = calendar.component(.year, from: now)
            func start(_ y: Int) -> Date { calendar.date(from: DateComponents(year: y, month: 1, day: 1))! }
            switch self {
            case .last30Days: return (calendar.date(byAdding: .day, value: -30, to: calendar.startOfDay(for: now))!, calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!)
            case .thisYear: return (start(year), start(year + 1))
            case .lastYear: return (start(year - 1), start(year))
            case .range(let from, let through):
                let end = calendar.startOfDay(for: through)
                return (calendar.startOfDay(for: from), calendar.date(byAdding: .day, value: 1, to: end) ?? end)
            case .year(let y): return (start(y), start(y + 1))
            }
        }
    }
    enum Upcoming: String, Codable, Hashable, Sendable, CaseIterable {
        case overdue, dueSoon, expiringSoon, soon
        var label: String {
            switch self {
            case .overdue: "Overdue"
            case .dueSoon: "Due in the next 30 days"
            case .expiringSoon: "Expiring in the next 90 days"
            case .soon: "Upcoming (overdue, or due or expiring within 90 days)"
            }
        }
    }
    var tag: String?
    var entity: String?
    var sender: String?
    var type: String?
    var period: Period?
    var upcoming: Upcoming?
    var noCollection = false
    var minimumCents: Int64?
    var maximumCents: Int64?
    var fieldName: String?
    var fieldValue: String?
    var relatedTerms: Bool?
    var semantic: Bool?

    var isEmpty: Bool { self == LibraryFilter() }
    /// Human-readable parts, each with a way to remove it, for the filter bar.
    var parts: [(label: String, remove: (inout LibraryFilter) -> Void)] {
        var result: [(String, (inout LibraryFilter) -> Void)] = []
        if let tag { result.append(("Tag: \(tag)", { $0.tag = nil })) }
        if let entity { result.append(("About: \(entity)", { $0.entity = nil })) }
        if let sender { result.append(("From: \(sender)", { $0.sender = nil })) }
        if let type { result.append(("Type: \(type)", { $0.type = nil })) }
        if let period { result.append((period.label, { $0.period = nil })) }
        if let upcoming { result.append((upcoming.label, { $0.upcoming = nil })) }
        if let minimumCents { result.append(("≥ " + SearchAmount.label(minimumCents), { $0.minimumCents = nil })) }
        if let maximumCents { result.append(("≤ " + SearchAmount.label(maximumCents), { $0.maximumCents = nil })) }
        if let fieldName { result.append((fieldName + (fieldValue.map { " = " + $0 } ?? ""), { $0.fieldName = nil; $0.fieldValue = nil })) }
        if semantic == true { result.append(("Similar meanings", { $0.semantic = nil })) }
        if relatedTerms == true { result.append(("Related words", { $0.relatedTerms = nil })) }
        if noCollection { result.append(("Not in a collection", { $0.noCollection = false })) }
        return result
    }
}

/// A named search: destination, search text, and filter, kept per Mac like filing rules.
struct SavedView: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var destination: LibraryDestination
    var query: String
    var filter: LibraryFilter
    var everywhere: Bool? = nil
}

/// The choices the filter menus offer, most used first.
struct LibraryFacets: Equatable, Sendable {
    var tags: [(name: String, count: Int)] = []
    var entities: [(name: String, count: Int)] = []
    var senders: [(name: String, count: Int)] = []
    var types: [(name: String, count: Int)] = []
    var years: [Int] = []
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tags.map(\.name) == rhs.tags.map(\.name) && lhs.tags.map(\.count) == rhs.tags.map(\.count)
            && lhs.entities.map(\.name) == rhs.entities.map(\.name) && lhs.entities.map(\.count) == rhs.entities.map(\.count)
            && lhs.senders.map(\.name) == rhs.senders.map(\.name) && lhs.types.map(\.name) == rhs.types.map(\.name) && lhs.years == rhs.years
    }
}

extension HouseholdDocument {
    /// Tags as a list, trimmed, without empties. Storage and sync keep the comma-separated text.
    var tagList: [String] { tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    /// "People & things" as a list: comma- or semicolon-separated, like tags. It syncs as text.
    var entityList: [String] { entities.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
}

/// What an entity is, from the product brief. Only a label and icon; kept per Mac.
enum EntityKind: String, Codable, CaseIterable, Sendable {
    case person, organization, property, vehicle, product, account, school, pet, other
    var label: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .person: "person"
        case .organization: "building.2"
        case .property: "house"
        case .vehicle: "car"
        case .product: "shippingbox"
        case .account: "creditcard"
        case .school: "graduationcap"
        case .pet: "pawprint"
        case .other: "circle.grid.2x2"
        }
    }
}

/// Only unambiguous US-style amounts. Never interpret a foreign currency as dollars.
enum SearchAmount {
    static func cents(_ source: String) -> Int64? {
        var s = source.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !s.isEmpty, s.count <= 40 else { return nil }
        if s.hasPrefix("USD") { s.removeFirst(3) }
        else if s.hasSuffix("USD") { s.removeLast(3) }
        s = s.trimmingCharacters(in: .whitespaces)
        let negative = s.hasPrefix("-")
        if negative { s.removeFirst() }
        if s.hasPrefix("$") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespaces)
        guard s.range(of: #"^(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil else { return nil }
        let parts = s.replacingOccurrences(of: ",", with: "").components(separatedBy: ".")
        guard let whole = Int64(parts[0]), whole <= (Int64.max - 99) / 100 else { return nil }
        let fraction = parts.count == 2 ? Int64((parts[1] + "0").prefix(2)) ?? 0 : 0
        return (negative ? -1 : 1) * (whole * 100 + fraction)
    }
    static func label(_ n: Int64) -> String {
        (n < 0 ? "-" : "") + "\(n.magnitude / 100)." + String(format: "%02d", Int(n.magnitude % 100))
    }
}

struct LocalFields {
    static let prefix = "custom-fields-v1/"
    static let cloudPrefix = "custom:"
    static func valid(_ name: String, _ value: String) -> Bool {
        !normalized(name).isEmpty && !normalized(value).isEmpty &&
        name.rangeOfCharacter(from: .controlCharacters) == nil &&
        name.utf8.count <= 128 && value.utf8.count <= 4096 && !value.contains("\0")
    }

    // Keep the user's spelling in the payload. Empty text means explicit removal.
    static func decode(_ key: String, _ field: SyncField) throws -> (String, String)? {
        let name = String(key.dropFirst(cloudPrefix.count))
        guard field.manual, name == normalized(name), !name.isEmpty, name.utf8.count <= 384,
              case .text(let raw) = field.value else { throw SyncRecoveryError.invalidPayload }
        if raw.isEmpty { return nil }
        guard let separator = raw.firstIndex(of: "\n") else { throw SyncRecoveryError.invalidPayload }
        let label = String(raw[..<separator]), value = String(raw[raw.index(after: separator)...])
        guard valid(label, value), normalized(label) == name else { throw SyncRecoveryError.invalidPayload }
        return (label, value)
    }
    static func key(_ id: UUID) -> String { prefix + id.uuidString }
    static func normalized(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}
