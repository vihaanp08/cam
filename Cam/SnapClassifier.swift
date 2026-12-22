import Foundation

struct SnapClassifier {
    private(set) var level: Float = 0
    // Audio-thread state.
    private var floorLevel: Float = 0.002
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0
    private var lastTrigger: Double = 0
    /// Recent block levels (a ring, about a quarter of a second), and room to sort a copy of them.
    private var history = [Float](repeating: 0, count: 96)
    private var historyCount = 0
    private var historyNext = 0
    private var sorted = [Float](repeating: 0, count: 96)

    // A candidate waiting to be confirmed: a snap dies away within a few tens of milliseconds,
    // voices, music, knocks and rustling don't. The loudest block of the onset is the snap;
    // what comes after that is its tail.
    // A long noise can end on a sharp partial buffer. Remember its earlier
    // energy even after the original candidate has already been rejected.
    private var sustainedUntil = -Double.infinity
    private var loudDuration = 0.0
    private var pendingRMS: Float = 0
    private var pendingAge: Double = -1        // seconds since the candidate, -1 = none
    private var pendingTail: Float = 0         // loudest block after the onset

    /// Median of the recent block levels (the background).
    private mutating func background() -> Float {
        guard historyCount > 0 else { return floorLevel }
        for k in 0..<historyCount { sorted[k] = history[k] }
        // (insertion sort: a few dozen numbers, no allocation on the audio thread)
        var i = 1
        while i < historyCount {
            let v = sorted[i]
            var j = i - 1
            while j >= 0 && sorted[j] > v {
                sorted[j + 1] = sorted[j]
                j -= 1
            }
            sorted[j + 1] = v
            i += 1
        }
        return sorted[historyCount / 2]
    }

    mutating func process(_ ch: UnsafePointer<Float>, count n: Int, step: Int, seconds blockSeconds: Double, alpha a: Float, sensitivity: Double, now: Double) -> Bool {
        guard n > 0 else { return false }

        var peak: Float = 0
        var energy: Float = 0, fullEnergy: Float = 0
        var pin = hpPrevIn, pout = hpPrevOut
        var i = 0
        while i < n {
            let x = ch[i * step]
            let y = a * (pout + x - pin)
            pin = x; pout = y
            let ay = abs(y)
            if ay > peak { peak = ay }
            energy += y * y
            fullEnergy += x * x
            i += 1
        }
        hpPrevIn = pin; hpPrevOut = pout
        let rms = sqrt(energy / Float(n))
        let fullRMS = sqrt(fullEnergy / Float(n))

        // Background: median of the last quarter second.
        let bg = background()
        let window = min(history.count, max(8, Int(0.25 / max(blockSeconds, 1e-4))))
        history[historyNext] = rms
        historyNext = (historyNext + 1) % window
        historyCount = min(historyCount + 1, window)
        floorLevel = 0.995 * floorLevel + 0.005 * rms

        let s = Float(min(max(sensitivity, 0), 1))
        let jump: Float = 22 - 12 * s            // how far above the background (22x ... 10x)
        let absMin: Float = 0.12 - 0.07 * s      // minimum high-passed peak
        let crest = rms > 0 ? peak / rms : 0     // impulsiveness

        level = min(1, peak / max(absMin * 2, 1e-4))

        let onsetAllowed = now >= sustainedUntil
        if rms > max(0.012, 5 * bg) {
            loudDuration += blockSeconds
            if loudDuration >= 0.010 { sustainedUntil = now + 0.025 }
        } else {
            loudDuration = 0
        }

        // Confirm or reject a waiting candidate (30 ms after it: the reveal follows the snap that
        // much later, where it waited 60 ms before).
        if pendingAge >= 0 {
            pendingAge += blockSeconds
            if pendingAge <= (Tuning.guardedTriggers ? 0.006 : 0.010) {
                pendingRMS = max(pendingRMS, rms)
            } else {
                pendingTail = max(pendingTail, rms)
            }
            if pendingTail > 0.35 * pendingRMS {
                pendingAge = -1                  // still loud: not a snap
            } else if pendingAge >= 0.03 {
                pendingAge = -1
                lastTrigger = now
                return true
            }
            return false
        }

        let sharp = peak > absMin && rms > jump * max(bg, 0.0005) && crest > 2.4
        // Snaps are mostly high-pitched; knocks, bumps and voices are mostly low.
        let bright = fullRMS > 0 && rms / fullRMS > 0.45
        // A single discontinuity can have a high crest without sustained acoustic energy.
        let realBurst = !Tuning.guardedTriggers || (historyCount >= 8 && energy > 3 * peak * peak)
        if realBurst, sharp, bright, onsetAllowed || !Tuning.guardedTriggers, now - lastTrigger > 0.8 {
            pendingRMS = rms
            pendingAge = 0
            pendingTail = 0
        }
        return false
    }
}
