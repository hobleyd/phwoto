import Foundation

/// Something that can be searched for: an album, a thing in a photo, a place, a date or a kind of photo.
struct SearchTerm: Hashable, Sendable {
    /// In the order they are preferred when the same text is more than one kind.
    enum Kind: Int, Sendable { case album, place, label, date, type }
    var text: String
    var kind: Kind
}

extension SearchTerm.Kind {
    var symbol: String {
        switch self {
        case .album: "rectangle.stack"
        case .place: "mappin.and.ellipse"
        case .label: "magnifyingglass"
        case .date: "calendar"
        case .type: "photo"
        }
    }

    var name: String {
        switch self {
        case .album: "album"
        case .place: "place"
        case .label: "in the photo"
        case .date: "date"
        case .type: "photo type"
        }
    }
}

struct SearchSuggestion: Hashable, Sendable {
    /// The whole search text to use if this is chosen.
    var search: String
    var kind: SearchTerm.Kind
    var count: Int
}

/// "1 photo" or "2 photos".
func photoCount(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }

extension PhotoStore {
    func searchTerms() -> [SearchTerm] {
        var terms = albumNames().map { SearchTerm(text: $0, kind: .album) }
        terms += placeNames().map { SearchTerm(text: $0, kind: .place) }
        terms += commonLabels(limit: .max).map { SearchTerm(text: $0, kind: .label) }
        let calendar = Calendar(identifier: .gregorian)
        if let (oldest, newest) = dateRange() {
            // Newest first, and the index uses the device's language for months.
            terms += (calendar.component(.year, from: oldest)...calendar.component(.year, from: newest)).reversed()
                .map { SearchTerm(text: String($0), kind: .date) }
            let months = DateFormatter()
            terms += (months.monthSymbols ?? []).map { SearchTerm(text: $0, kind: .date) }
        }
        terms += ["favourite", "screenshot", "panorama", "live", "portrait"].map { SearchTerm(text: $0, kind: .type) }

        var seen: Set<String> = []
        return terms.filter { seen.insert(Self.folded($0.text)).inserted }
    }

    /// Completes what is being typed. Earlier words are kept, so "dog hol" can become "dog Holiday".
    /// Only suggests searches that find something.
    func suggestions(for typed: String, from terms: [SearchTerm], limit: Int = 8) -> [SearchSuggestion] {
        let typed = String(typed.drop(while: \.isWhitespace))
        guard !typed.isEmpty else { return [] }
        // Each place a term could start, longest first: "new york d", "york d", "d".
        let starts = typed.indices.filter { !typed[$0].isWhitespace && ($0 == typed.startIndex || typed[typed.index(before: $0)].isWhitespace) }
        let tails = starts.map { (head: String(typed[..<$0]), text: Self.folded(String(typed[$0...]))) }

        var candidates: [(search: String, kind: SearchTerm.Kind, rank: Int)] = []
        for term in terms {
            let text = Self.folded(term.text)
            for (index, tail) in tails.enumerated() {
                let isPrefix = text.hasPrefix(tail.text)
                guard isPrefix || text.contains(" " + tail.text) else { continue }
                candidates.append((tail.head + term.text, term.kind, index * 2 + (isPrefix ? 0 : 1)))
                break
            }
        }
        // Counting runs a search each, so only the most promising are counted.
        let promising = candidates.enumerated()
            .sorted { ($0.element.rank, $0.element.kind.rawValue, $0.offset) < ($1.element.rank, $1.element.kind.rawValue, $1.offset) }
            .prefix(40)
        var found: [SearchSuggestion] = []
        for (_, candidate) in promising where found.count < limit {
            let count = count(PhotoFilter(search: candidate.search))
            if count > 0 { found.append(SearchSuggestion(search: candidate.search, kind: candidate.kind, count: count)) }
        }
        return found
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
