import Foundation

struct SpokenCard: Equatable {
    let rank: Int
    let suit: Int
    static let ranks = "ace two three four five six seven eight nine ten jack queen king".split(separator: " ").map(String.init)
    static let suits = ["spades", "hearts", "clubs", "diamonds"]
    static let phrases = ranks.flatMap { rank in suits.map { rank + " of " + $0 } }

    init?(_ text: String) {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard words.count == 3, words[1] == "of",
              let i = Self.suits.firstIndex(of: words[2]) else { return nil }
        suit = i
        if let r = Self.ranks.firstIndex(of: words[0]) { rank = r + 1 }
        else if let r = Int(words[0]), (2...10).contains(r) { rank = r }
        else { return nil }
    }
}

extension SpokenCard {
    static func resource(rank: Int, suit: Int) -> String {
        let value = (2...10).contains(rank) ? String(rank) : ranks[rank - 1]
        return value + "_of_" + suits[suit]
    }

    // Find contiguous card names, never assemble a rank and suit across chatter.
    private static func mentions(_ words: [String]) -> [SpokenCard] {
        guard words.count >= 3 else { return [] }
        return (2..<words.count).compactMap { i in
            guard words[i-1] == "of", suits.contains(words[i]) else { return nil }
            return SpokenCard(words[(i-2)...i].joined(separator: " "))
        }
    }

    private static func tokens(_ text: String) -> [String] {
        var words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // A trailing question tag confirms the preceding phrase. A negative before
        // the name, or an explicit correction anywhere, must still block it.
        for tag in [["wasn","t","it"], ["isn","t","it"], ["wasnt","it"], ["isnt","it"]] {
            if words.suffix(tag.count).elementsEqual(tag) {
                words.removeLast(tag.count)
                break
            }
        }
        return words
    }

    static func parse(_ text: String, repeatRequired: Bool = false) -> SpokenCard? {
        let words = tokens(text)
        let names = mentions(words)
        guard let first = names.first, names.allSatisfy({ $0 == first }),
              !repeatRequired || names.count >= 2 else { return nil }
        // Reject corrections, disjunctions and extra card fragments even if
        // only one speaker's entire rank-and-suit phrase survived.
        let unsafe = ["not","no","never","wrong","instead","or","except","wasn","isn","don","didn","wasnt","isnt","dont","didnt","mean","sorry","wait",
                      "scratch","cancel","changed","change","forget","neither",
                      "avoid","negative","incorrect","another","joker","maybe","possibly",
                      "heart","club","spade","diamond"]
        guard !words.contains(where: unsafe.contains),
              words.filter({ suits.contains($0) }).count == names.count,
              words.filter({ ranks.contains($0) || Int($0) != nil }).count == names.count else { return nil }
        return first
    }

    static func resolve(_ best: String, alternatives: [String], repeatRequired: Bool = false) -> SpokenCard? {
        guard let card = parse(best, repeatRequired: repeatRequired) else { return nil }
        for text in alternatives {
            let names = mentions(tokens(text))
            if !names.isEmpty && parse(text) != card { return nil }
        }
        return card
    }

    fileprivate static func containsCorrection(_ text: String) -> Bool {
        let words = tokens(text)
        let markers = ["not", "no", "never", "wrong", "instead", "except", "sorry", "cancel", "scratch", "wait"]
        return words.contains(where: markers.contains)
    }

    fileprivate static func observed(_ text: String) -> [SpokenCard] { mentions(tokens(text)) }
}

// An earlier complete name must agree with the final one, even when iOS
// revises a partial transcript and silently drops the first speaker.
struct CardConsensus {
    private var first: SpokenCard?
    private(set) var conflict = false

    mutating func observe(_ text: String) -> SpokenCard? {
        let observed = SpokenCard.observed(text)
        if !observed.isEmpty && SpokenCard.containsCorrection(text) { conflict = true }
        for card in observed {
            if let first, first != card { conflict = true }
            else { first = card }
        }
        return conflict ? nil : SpokenCard.parse(text)
    }
}

/// A second hold can finish a crowd confirmation. Only final, unambiguous
/// recognitions count, never two partial results from the same utterance.
struct CrowdConfirmation {
    enum Decision: Equatable { case accept, repeatName, reject }
    private var first: SpokenCard?
    private var expires = -Double.infinity

    mutating func decide(_ card: SpokenCard?, repeated: Bool, now: Double) -> Decision {
        guard let card else { self = CrowdConfirmation(); return .reject }
        if let first, now <= expires {
            self = CrowdConfirmation()
            return first == card ? .accept : .reject
        }
        if repeated { self = CrowdConfirmation(); return .accept }
        first = card
        expires = now + 10
        return .repeatName
    }
}
