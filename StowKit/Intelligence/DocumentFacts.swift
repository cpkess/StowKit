import Foundation

/// Dates and amounts a suggestion may use. The model proposes them; nothing is accepted unless the
/// document's own text supports it, the same principle as `evidenceSupported` for collections.
enum DocumentFacts {
    /// Every calendar day macOS's date detector finds in the text, as "yyyy-MM-dd".
    static func detectedDays(in text: String) -> Set<String> {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return [] }
        var days = Set<String>()
        detector.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
            if let date = match?.date { days.insert(dayString(date)) }
        }
        return days
    }
    /// A proposed "yyyy-MM-dd" is kept only if it is a real day the detector also found in the text.
    static func supportedDay(_ proposed: String?, among days: Set<String>) -> String? {
        guard let proposed = proposed?.trimmingCharacters(in: .whitespaces), date(proposed) != nil, days.contains(proposed) else { return nil }
        return proposed
    }
    /// Compare complete numbers, allowing grouped thousands. A substring check would accept
    /// "$72.96" as a verified amount on a bill for "$3,972.96".
    private static let number = try? NSRegularExpression(pattern: #"\d+(?:[.,]\d+|[ \u00A0\u202F]\d{3}(?!\d))*"#)
    static func supportedAmount(_ proposed: String?, in text: String) -> String? {
        guard let number, let proposed = proposed?.trimmingCharacters(in: .whitespaces), proposed.count <= 40,
              proposed.range(of: #"^(?:\p{Sc}|[A-Z]{3})?\s*\d[\d.,\s]*(?:\p{Sc}|[A-Z]{3})?$"#, options: .regularExpression) != nil else { return nil }
        func normalized(_ value: String) -> String {
            value.replacingOccurrences(of: #"(?<=\d)[, \u00A0\u202F](?=\d{3}(?!\d))"#, with: "", options: .regularExpression)
        }
        let figure = normalized(proposed.trimmingCharacters(in: CharacterSet.decimalDigits.inverted))
        let source = text as NSString
        for match in number.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            if normalized(source.substring(with: match.range)) == figure { return proposed }
        }
        return nil
    }
    /// For the built-in rules: a date that directly follows a label such as "Date:" or
    /// "Invoice date", the only place a date reliably is the document's own.
    static func labeledDay(in text: String) -> String? {
        // A bare "Date" must start a line, or "Due date" becomes the issue date.
        let labels = #"(?im)(?:\b(?:statement date|invoice date|issue date|date issued|bill date|date of service)|^\h*date)\b\s*[:\-]?\s*"#
        guard let regex = try? NSRegularExpression(pattern: labels),
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        let source = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let start = match.range.location + match.range.length
            let window = NSRange(location: start, length: min(40, source.length - start))
            if let found = detector.firstMatch(in: text, range: window), found.range.location <= start + 2, let date = found.date {
                return dayString(date)
            }
        }
        return nil
    }
    /// A name is kept only if its words appear together, in order, in the text (case and accents
    /// ignored). Short names are allowed, unlike collection evidence, but nothing invented is.
    static func named(_ name: String, in text: String) -> Bool {
        func words(_ value: String) -> [String] { TextNormalization.searchKey(value).split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        let wanted = words(name), source = words(text)
        guard !wanted.isEmpty, wanted.joined().count >= 2, source.count >= wanted.count else { return false }
        return (0...(source.count - wanted.count)).contains { source[$0..<($0 + wanted.count)].elementsEqual(wanted) }
    }
    static func date(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1900...2200).contains(parts[0]) else { return nil }
        var components = DateComponents(); components.year = parts[0]; components.month = parts[1]; components.day = parts[2]; components.hour = 12
        guard let date = Calendar.current.date(from: components), dayString(date) == day else { return nil }
        return date
    }
    static func dayString(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
