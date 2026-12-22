import Foundation

/// Tunable numbers gathered in one place, so the test harness can try other values against the
/// same footage. The app always runs with these defaults.
enum Tuning {
    static var repairTilt = true
    static var guardJumps = true
    static var guardedTriggers = true
    static var fastOpening = true
    static var softFingerMask = true
    static var dimAnalysis = true
    static var initialColour = true
    static var distantCards = true
    static var protectedPreview = true
    // Smoothing of the card's outline: a One Euro filter on each corner coordinate.
    /// Hz. Lower = steadier while the card is held still.
    static var smoothMinCutoff = 1.0
    /// Higher = less lag while the card moves. (0.5 measured best of 0.12 to 0.5: less lag in swipes
    /// and tilts, and less jitter when still too)
    static var smoothBeta = 0.5
    /// Hz. How quickly the filter notices the card has started (or stopped) moving. (at 1 Hz it took
    /// several frames to notice a fast move, and the fake trailed the card by up to 15 px meanwhile)
    static var smoothDCutoff = 4.0

    // Starting the fake on a card
    /// Frames in a row a newly found card must be tracked before the fake is painted on it. Only
    /// while the picture runs behind the camera (the head start), which hides the wait: the fake is
    /// then painted back onto the earlier frames too, so it still appears with the card.
    static var confirmFrames = 2
    /// A card coming into view is taken by where its corner index is, long before most of it is in
    /// the picture (CardTracker `completions`). (a switch, to compare in the test harness)
    static var entryByIndex = true
    /// A side with the card's paper and printing carrying on past it (a court card's printed frame
    /// taken for its edge) is moved out to the edge, and such outlines lose to the whole card.
    static var printingGuard = true
    /// With the card's picture known, a card held so close that it runs off two edges of the picture
    /// is found from its one corner in view (CardTracker `cornerFits`).
    static var cornerSearch = true
    /// A card going out of the picture too fast to follow carries on the way it was going, for the
    /// few frames it takes to leave, while that lands on its own printing (FramePipeline).
    static var exitCarryOn = true
    /// With the card's picture known and nothing found matching it, the picture itself is looked for
    /// anywhere in the frame, at any size (CardTracker `pictureSearch`).
    static var pictureSearch = true
    /// Colours on and round the card are read under the light measured on the card itself (a lamp
    /// can light it orange while the room looks white), and its border is judged against its own
    /// colour (CardTracker `PaperReader.gain`, Compositor).
    static var cardWhiteBalance = true
    /// The fake's light follows a sudden change in the real light (switched on or off, exposure, colour)
    /// on the same frame, instead of fading over to it (Compositor).
    static var fastLight = true
    /// The light across the card is read along its four edges and carried across between them, so a
    /// shadow falling across the card falls across the fake too (Compositor).
    static var edgeLight = true
    /// A card's border read the right distance in from each side at a steep angle (4% of its longest
    /// side in can land on the printing when it is narrow one way) (PlanarTracker.cardScore).
    static var evenInset = false
    /// The followed card's border judged even along each side against its own neighbours, so a
    /// shadow or a lamp to one side doesn't count against it (PlanarTracker.cardScore).
    static var evenLocalTrack = true
    /// The same for candidates found by detection.
    static var evenLocalDetect = false
    /// The card's picture read as its printing over the paper around it, so a shadow over part of the
    /// card doesn't stop it matching (CardTracker.samplePicture).
    static var shadowMatch = true
    /// Printing past one end of a side (an index cut off at a steep angle, a thumb over the middle)
    /// moves that side out to the card's edge (CardTracker.printingPast).
    static var bandPast = false
    /// The card's picture can be taken at a steep angle, with a little more leeway on its
    /// proportions while both corner indices show clearly (CardTracker).
    static var tiltLearn = true
    /// A shadow with a straight edge across the card is found where its edge crosses the border and
    /// laid over the fake with a sharp edge (Compositor.findShadow).
    static var shadowLine = true
    /// Pips and paper are found on a card in its own shadow (held up against a bright window), not
    /// only on a well-lit one (InkFinder).
    static var dimInk = true
    /// Washed-out red printing (pale brick red on a card in its own shadow) counts as ink
    /// (CardTracker.paleRed).
    static var paleInk = true
    /// The same washed-out red also counts when reading the corner indices and checking a tracked
    /// card's printing (off: it made the tracker drop a held card).
    static var paleTrack = false
    /// The card's picture is only taken once the card has held still for a few frames, not while
    /// it is still sweeping into view (CardTracker).
    static var steadyLearn = true
    /// When washed-out red counts while finding a card: 0 never, 1 always, 2 until the card's
    /// picture is taken, 3 only after 30 frames with no card, 4 only before the first lock.
    static var paleMode = 4
    /// The wider printing search (Tuning.dimInk, washed-out red) only runs on frames where the
    /// usual one finds nothing, so finding a card in ordinary light costs what it used to (InkFinder).
    static var inkFallback = true
    /// Never the real card before the snap: a card the tracker briefly loses keeps its fake a few
    /// frames longer, found again right after it needs no fresh confirmation, and while it stays
    /// lost the picture holds on the last frame with the fake on it (FramePipeline). Set from
    /// Settings ("Never show real card before snap", on by default); off, everything is as before.
    static var tiltHold = true
    /// The cut-outs for fingers over the card only change once the reading has held for a few
    /// frames (Compositor): no blocks blinking over the fake in dim or uneven light.
    static var steadyFingers = true
    /// How sure a cell must be before it counts as finger (Compositor; lower: the cut-out appears
    /// sooner, so the fake isn't drawn over a finger coming onto the card).
    static var fingerOnLevel: Float = 0.6
    /// Softening of the finger's own outline in the cut-out, in card pixels (Compositor): higher,
    /// a smoother edge with fewer single pixels flickering along it.
    static var fingerEdgeBlur = 2.5
    /// The hold (tiltHold) treats a card as leaving the picture only once less than this much of it
    /// is inside (a card held close to the camera often runs a little past the edge).
    static var leavingInside = 0.6
    /// The hold keeps the fake while the card's picture still matches this well where it was.
    static var holdMatch: Float = 0.5
    /// A shape with a corner index plainly in it (inked, the blank paper just past it) counts as a
    /// card face even when its other index is too faint to read: finding the card again after a
    /// fast or tilted move no longer waits for both indices (CardTracker).
    static var indexProof = true
    /// The light on a card that is plainly the card (its picture matches, or both corner indices
    /// show) is learned whatever its colour, a red or purple party light as well as a lamp or
    /// daylight, and the border read as paper under it (CardTracker, Compositor). Off: only the
    /// colours of ordinary lights (lamp to shade) are learned, so under a coloured light the
    /// card's paper looked like skin and the fake came off.
    static var colouredLight = true
    /// Once the fake is on the card it stays until the snap: on a frame where the card can't be
    /// found, the fake is left where it last was (FramePipeline) instead of the real card showing.
    /// For at most `keepSeconds` without the card being found again.
    static var keepUntilSnap = true
    static var keepSeconds = 6.0
}

/// A one-frame jump to another rectangle should never move a live projection.
/// Keep the accepted outline as a reference until a second measurement agrees.
struct OutlineContinuity {
    private var accepted: [CGPoint] = []
    private var pending: [CGPoint] = []
    private var lastTime = -Double.infinity

    private func similar(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        guard a.count == 4 else { return false }
        func span(_ p: [CGPoint]) -> CGFloat {
            max(hypot(p[0].x - p[2].x, p[0].y - p[2].y),
                hypot(p[1].x - p[3].x, p[1].y - p[3].y))
        }
        let small = min(span(a), span(b)), large = max(span(a), span(b))
        guard small > 0, large < 1.75 * small else { return false }
        return zip(a,b).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < 0.48 * large }
    }

    mutating func accept(_ p: [CGPoint], time: Double) -> Bool {
        guard p.count == 4, p.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            pending = []
            return false
        }
        var sign: CGFloat = 0
        for i in 0..<4 {
            let a = p[i], b = p[(i+1)%4], c = p[(i+2)%4]
            let cross = (b.x-a.x)*(c.y-b.y) - (b.y-a.y)*(c.x-b.x)
            guard abs(cross) > 1, sign == 0 || sign * cross > 0 else {
                pending = []
                return false
            }
            sign = cross
        }
        defer { lastTime = time }
        if time > lastTime, time - lastTime < 0.24, !accepted.isEmpty,
           !similar(accepted, p), !similar(pending, p) {
            pending = p
            return false
        }
        pending = []
        accepted = p
        return true
    }

    mutating func miss() { pending = [] }
}

/// Decides what may reach the screen. Only a new, verified overlay refreshes the timer.
struct PreviewGuard {
    enum Action: String { case live, black, fade, frozen, revealed }
    private var outline = OutlineContinuity()
    private var consecutive = 0
    private var lastVerified: Double?
    private var previousTime: Double?
    private(set) var fadeFrames = 0

    mutating func next(armed: Bool, verified: Bool, time: Double, warm: Bool = false, recentLock: Bool = false, corners: [CGPoint]? = nil) -> Action {
        guard armed else {
            self = PreviewGuard()
            return .revealed
        }
        if let last = lastVerified, time < last || time - last >= Tuning.keepSeconds {
            self = PreviewGuard()
        }
        if let previous = previousTime, time <= previous || time - previous > 0.4 {
            consecutive = 0
        }
        previousTime = time
        var verified = verified
        if !verified { outline.miss() }
        if verified, Tuning.guardJumps, let corners { verified = outline.accept(corners, time: time) }
        consecutive = verified ? consecutive + 1 : 0
        if verified && (lastVerified.map { time - $0 < 0.25 } == true || consecutive >= 3 || recentLock) {
            if lastVerified == nil { fadeFrames = warm || recentLock ? 0 : 3 }
            lastVerified = time
            fadeFrames = max(0, fadeFrames - 1)
            return fadeFrames > 0 ? .fade : .live
        }
        return lastVerified == nil ? .black : .frozen
    }
}

/// Counts only recent, consecutive observations of the same outline. Never stores pixels.
struct RecentLock {
    private var previous: [CGPoint] = []
    private var lastTime = -Double.infinity
    private var count = 0

    mutating func record(_ points: [CGPoint]?, time: Double) -> Bool {
        guard let p = points, p.count == 4 else { self = RecentLock(); return false }
        let width = hypot(p[0].x - p[1].x, p[0].y - p[1].y)
        let follows = previous.count == 4 && time > lastTime && time - lastTime <= 0.16 &&
            zip(previous, p).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < width * 0.08 }
        count = follows ? min(count + 1, 3) : 1
        previous = p
        lastTime = time
        return count >= 3
    }
}

/// Protected by CameraEngine's lock. A processed image is not proof the audience has seen it.
struct RevealGate {
    private var latestSequence = -1
    private var lastLive = -Double.infinity
    private var lastVisible = -Double.infinity
    private var muteUntil = -Double.infinity
    private var nextChange = -Double.infinity

    mutating func clearPicture() {
        lastLive = -.infinity
        lastVisible = -.infinity
    }

    mutating func presented(sequence: Int, live: Bool, visible: Bool, captured: Double, now: Double) {
        guard sequence > latestSequence else { return }
        latestSequence = sequence
        guard visible, captured <= now else { clearPicture(); return }
        lastVisible = now
        if live { lastLive = captured }
    }

    mutating func muteAudio(now: Double) { muteUntil = max(muteUntil, now + 0.28) }

    func permits(audio: Bool, now: Double) -> Bool {
        guard now >= nextChange, now - lastVisible < 0.4 else { return false }
        return !audio || (now >= muteUntil && now - lastLive < 0.35)
    }

    func canReset(now: Double) -> Bool { now >= nextChange }

    mutating func changed(now: Double) {
        clearPicture()
        nextChange = now + 0.42
        muteAudio(now: now)
    }
}

/// Keep one held button or a burst of repeated system notifications to one action.
struct ButtonFilter {
    private var lastEvent = -Double.infinity
    private var down = false
    mutating func release(now: Double) {
        if down { lastEvent = now }
        down = false
    }
    mutating func press(native: Bool, now: Double) -> Bool {
        let accept = !down && now - lastEvent > 0.42
        lastEvent = now
        if native { down = true }
        return accept
    }
}
