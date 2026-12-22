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
    precondition(SpokenCard.parse("So you picked the " + phrase + ", right?") == card)
    precondition(SpokenCard.parse(phrase, repeatRequired: true) == nil)
    precondition(SpokenCard.parse(phrase + "? OK, the " + phrase, repeatRequired: true) == card)
    precondition(SpokenCard.parse("Not the " + phrase) == nil)
    for other in SpokenCard.phrases where phrase != other {
        precondition(SpokenCard.parse(phrase + " " + other) == nil)
        precondition(SpokenCard.resolve(phrase, alternatives: ["you said " + other]) == nil)
    }
    let key = SpokenCard.resource(rank: card.rank, suit: card.suit)
    resources.insert(key)
    if !["5_of_spades","7_of_clubs","9_of_hearts"].contains(key) {
        precondition(FileManager.default.fileExists(atPath: "Cam/Deck/" + key + ".png"))
    }
}
precondition(resources.count == 52)
for utterance in ["seven of hearts or clubs", "seven no eight of clubs", "I didn't say ten of clubs", "ace of uh diamonds", "king of hearts no"] {
    precondition(SpokenCard.parse(utterance) == nil)
}
var session = CardConsensus()
precondition(session.observe("so seven of") == nil)
precondition(session.observe("so seven of hearts") != nil)
precondition(session.observe("so seven of diamonds") == nil)
precondition(session.observe("seven of hearts") == nil)
print("Natural speech, conflicting speakers, repeat and artwork checks passed")

let outline = [CGPoint(x:0,y:0), CGPoint(x:100,y:0), CGPoint(x:100,y:140), CGPoint(x:0,y:140)]
var evidence = RecentLock()
precondition(!evidence.record(outline, time: 0))
precondition(!evidence.record(outline, time: 0.04))
precondition(evidence.record(outline, time: 0.08))
var fast = PreviewGuard()
precondition(fast.next(armed: true, verified: false, time: 0.08, recentLock: true) == .black)
precondition(fast.next(armed: true, verified: true, time: 0.12, recentLock: true) == .live)
precondition(!evidence.record(outline, time: 0.5))
precondition(!evidence.record(outline, time: 0.54))
precondition(!evidence.record(outline.map { CGPoint(x: $0.x + 30, y: $0.y) }, time: 0.58))
precondition(!evidence.record(nil, time: 0.62))
print("Recent lock and verified first-frame checks passed")

var gate = RevealGate()
precondition(!gate.permits(audio: true, now: 10))
gate.presented(sequence: 1, live: true, visible: true, captured: 10, now: 10.02)
precondition(gate.permits(audio: true, now: 10.05))
gate.muteAudio(now: 10.05)
precondition(!gate.permits(audio: true, now: 10.10))
precondition(gate.permits(audio: false, now: 10.10))
for seq in 2...150 {
    let t = 10 + Double(seq)/30
    gate.presented(sequence: seq, live: false, visible: true, captured: t, now: t)
    if t >= 10.35 { precondition(!gate.permits(audio: true, now: t)) }
    precondition(gate.permits(audio: false, now: t))
}
gate.presented(sequence: 149, live: true, visible: true, captured: 15, now: 15)
precondition(!gate.permits(audio: true, now: 15))
gate.presented(sequence: 151, live: true, visible: true, captured: 15, now: 15)
precondition(gate.permits(audio: true, now: 15))
gate.changed(now: 15)
precondition(!gate.canReset(now: 15.4))
precondition(gate.canReset(now: 15.5))
precondition(!gate.permits(audio: false, now: 15.5))
gate.presented(sequence: 152, live: true, visible: true, captured: 15, now: 15.6)
precondition(!gate.permits(audio: true, now: 15.6))
gate.clearPicture()
precondition(!gate.permits(audio: false, now: 15.61))
for nativeFirst in [true, false] {
    for milliseconds in 1...400 {
        var button = ButtonFilter()
        precondition(button.press(native: nativeFirst, now: 1))
        precondition(!button.press(native: !nativeFirst, now: 1 + Double(milliseconds)/1000))
        for n in 1...30 { precondition(!button.press(native: false, now: 1.4 + Double(n)/10)) }
        button.release(now: 4.5)
        precondition(!button.press(native: false, now: 4.6))
        precondition(button.press(native: true, now: 5.2))
    }
}
print("Display, stale frame, held press and duplicate callback checks passed")

for name in SpokenCard.phrases {
    let card = SpokenCard(name)!
    precondition(SpokenCard.parse("It was the " + name + ", wasn't it?") == card)
    precondition(SpokenCard.parse("It wasn't the " + name) == nil)
    precondition(SpokenCard.resolve(name, alternatives: ["not the " + name]) == nil)
    var partial = CardConsensus()
    precondition(partial.observe("no " + name) == nil)
    precondition(partial.observe(name) == nil)
    for other in SpokenCard.phrases {
        var crowd = CrowdConfirmation()
        precondition(crowd.decide(card, repeated: false, now: 100) == .repeatName)
        let next = SpokenCard(other)!
        precondition(crowd.decide(next, repeated: false, now: 109) == (card == next ? .accept : .reject))
        precondition(crowd.decide(card, repeated: false, now: 110) == .repeatName)
        precondition(crowd.decide(card, repeated: false, now: 121) == .repeatName)
        precondition(crowd.decide(nil, repeated: false, now: 122) == .reject)
        precondition(crowd.decide(next, repeated: true, now: 123) == .accept)
    }
}
print("Conversation, two-hold crowd mode, cancellation and timeout checks passed")

var moving = PreviewGuard()
let distant = outline.map { CGPoint(x: $0.x + 300, y: $0.y) }
for i in 0..<5 {
    _ = moving.next(armed: true, verified: true, time: Double(i)/30, corners: outline)
}
precondition(moving.next(armed: true, verified: true, time: 0.17, corners: distant) == .frozen)
precondition(moving.next(armed: true, verified: true, time: 0.20, corners: outline) == .live)
precondition(moving.next(armed: true, verified: true, time: 0.23, corners: distant) == .frozen)
precondition(moving.next(armed: true, verified: true, time: 0.26, corners: distant) == .live)
precondition(moving.next(armed: true, verified: true, time: 0.29, corners: [outline[0],outline[2],outline[1],outline[3]]) == .frozen)
precondition(moving.next(armed: true, verified: true, time: 0.32, corners: Array(repeating: CGPoint(x: 0, y: 0), count: 4)) == .frozen)
precondition(moving.next(armed: false, verified: false, time: 0.35, corners: []) == .revealed)
print("Tracking jump, crossed corners and recovery checks passed")

// Vary block alignment, input rate and room noise deterministically.
func transientTrials(decaying: Bool) -> Int {
    var hits = 0
    for trial in 1...96 {
        var seed = UInt64(trial)
        let rate = trial % 2 == 0 ? 48000 : 44100
        let chunk = rate / 200
        let start = chunk * 70 + trial * 73 % chunk
        let noiseFloor = Float(trial % 4) * 0.002
        var detector = SnapClassifier()
        for block in 0..<115 {
            var samples = [Float](repeating: 0, count: chunk)
            for i in 0..<chunk {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let noise = Float(seed >> 40) / 8388608 - 1
                let t = Float(block * chunk + i - start) / Float(rate)
                samples[i] = noiseFloor * noise
                if t >= 0 && t < 0.06 {
                    samples[i] += (decaying ? 0.85 * exp(-950 * t) : 0.48) * noise
                }
            }
            if detector.process(samples, count: chunk, step: 1, seconds: Double(chunk)/Double(rate),
                                alpha: 0.753, sensitivity: 0.55, now: 100 + Double(block)/200) {
                hits += 1
            }
        }
    }
    return hits
}
precondition(transientTrials(decaying: true) == 96)
precondition(transientTrials(decaying: false) == 0)
print("Snap and sustained noise checks passed at 44.1 and 48 kHz")
