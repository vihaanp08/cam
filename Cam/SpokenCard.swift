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
