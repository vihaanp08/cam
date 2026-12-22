import Foundation
var guardState = PreviewGuard()
func expect(_ t: Double, _ verified: Bool, _ action: PreviewGuard.Action, armed: Bool = true) {
    precondition(guardState.next(armed: armed, verified: verified, time: t) == action)
}
expect(0, false, .black)
expect(10, true, .black)
expect(10.1, false, .black)
expect(11, true, .black)
expect(11.1, true, .black)
expect(11.2, true, .fade)
expect(11.3, false, .frozen)
expect(11.4, true, .fade)
expect(11.5, true, .live)
expect(17.49, false, .frozen)
expect(17.5, false, .black)
expect(18, true, .black)
expect(18.1, true, .black)
expect(18.2, true, .fade)
expect(20.1, false, .revealed, armed: false)
expect(20.2, true, .black)
expect(20.2, true, .black)
expect(20.2, true, .black)
expect(20.3, true, .black)
expect(20.4, true, .fade)
expect(21, true, .frozen)
expect(21.1, false, .frozen)
expect(21.2, true, .frozen)
expect(21.3, true, .frozen)
expect(21.4, true, .fade)
expect(21.5, true, .live)
expect(0, true, .black)
print("Preview checks passed")

func detections(_ stimulus: (Int) -> Float) -> Int {
    var classifier = SnapClassifier()
    var count = 0
    for block in 0..<80 {
        let samples = (0..<240).map { stimulus((block - 40) * 240 + $0) }
        if classifier.process(samples, count: 240, step: 1, seconds: 0.005, alpha: 0.753,
                              sensitivity: 0.55, now: 10 + Double(block) * 0.005) { count += 1 }
    }
    return count
}
precondition(detections { _ in 0 } == 0)
precondition(detections { $0 == 0 ? 1 : 0 } == 0)
precondition(detections { $0 < 0 ? 0 : 0.6 * sin(Float($0) * 0.03) } == 0)
precondition(detections { $0 < 0 ? 0 : 0.6 * sin(Float($0) * 1.5) } == 0)
precondition(detections { (0..<28).contains($0) ? 0.8 * sin(Float($0) * 1.5) : 0 } == 1)
precondition(detections { $0 >= 0 && $0 % 240 < 28 ? 0.8 * sin(Float($0) * 1.5) : 0 } == 0)
print("Synthetic audio checks passed")

for (i, phrase) in SpokenCard.phrases.enumerated() {
    let card = SpokenCard(phrase.uppercased() + ".")
    precondition(card?.rank == i / 4 + 1 && card?.suit == i % 4)
}
precondition(SpokenCard("7 of clubs") == SpokenCard("seven of clubs"))
for text in ["seven", "queen of spades or ace of clubs", "of clubs", "11 of hearts", "king of hearts no", "two of diamonds two"] {
    precondition(SpokenCard(text) == nil)
}
print("Spoken card parser checks passed")

var warm = PreviewGuard()
for i in 0..<30 {
    precondition(warm.next(armed: true, verified: false, time: Double(i)/30, warm: true) == .black)
}
for i in 30...32 {
    precondition(warm.next(armed: true, verified: true, time: Double(i)/30, warm: true) == (i == 32 ? .live : .black))
}
precondition(warm.next(armed: true, verified: false, time: 1.1) == .frozen)
print("Warm reset checks passed")

var resources = Set<String>()
for phrase in SpokenCard.phrases {
    let card = SpokenCard(phrase)!
    precondition(SpokenCard.parse("Show " + phrase, cue: true) == card)
    precondition(SpokenCard.parse(phrase, cue: true) == nil)
    precondition(SpokenCard.parse("Show " + phrase + " please", cue: true) == nil)
    precondition(SpokenCard.resolve("show " + phrase, alternatives: [phrase], cue: true) == card)
    let key = SpokenCard.resource(rank: card.rank, suit: card.suit)
    resources.insert(key)
    if !["5_of_spades","7_of_clubs","9_of_hearts"].contains(key) {
        precondition(FileManager.default.fileExists(atPath: "Cam/Deck/" + key + ".png"))
    }
}
precondition(resources.count == 52)
precondition(SpokenCard.resolve("show 7 of hearts", alternatives: ["seven of clubs"], cue: true) == nil)
precondition(SpokenCard.resolve("show 7 of hearts", alternatives: ["show ten of hearts"], cue: true) == nil)
precondition(SpokenCard.resolve("show 7 of hearts queen of spades", alternatives: [], cue: true) == nil)
print("Cue, ambiguity and artwork checks passed")
