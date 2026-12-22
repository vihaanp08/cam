// Offline test harness for the card-change pipeline. Runs on macOS (GitHub Actions) with the
// same tracker / compositor / pipeline code as the app, and reports how well the fake card holds.
//
//   harness synth <framesDir> <fakeFace.png> <outPrefix> <analysisScale>
//   harness video <movie>     <fakeFace.png> <outPrefix> <analysisScale>
//
// Writes <outPrefix>.json (metrics), <outPrefix>.jpg (contact sheet) and, for videos,
// <outPrefix>.mp4 (the result with the fake card painted in).

import Foundation
import CoreImage
import CoreVideo
import CoreGraphics
import CoreText
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Shared helpers

let ciContext = CIContext(options: [
    .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
    .cacheIntermediates: false
])
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

func loadCGImage(_ path: String) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("cannot read \(path)") }
    return img
}

func makeBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVPixelBufferCGImageCompatibilityKey as String: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
    ]
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
    guard let b = pb else { fail("cannot make pixel buffer") }
    return b
}

func render(_ img: CIImage) -> CGImage? {
    ciContext.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: sRGB)
}

func writeJPEG(_ img: CGImage, _ path: String, quality: Double = 0.72) {
    guard let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                    UTType.jpeg.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(dst)
}

func writeJSON(_ obj: [String: Any], _ path: String) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    try! data.write(to: URL(fileURLWithPath: path))
}

func dist(_ a: CGPoint, _ b: CGPoint) -> Double { Double(hypot(a.x - b.x, a.y - b.y)) }

/// Mean corner distance, allowing for any corner labelling (rotation / reversed order).
func quadError(_ q: [CGPoint], _ g: [CGPoint]) -> Double {
    var best = Double.infinity
    for rev in [false, true] {
        let qq = rev ? Array(q.reversed()) : q
        for s in 0..<4 {
            var sum = 0.0
            for k in 0..<4 { sum += dist(qq[(k + s) % 4], g[k]) }
            best = min(best, sum / 4)
        }
    }
    return best
}

/// Homography taking the unit square's corners (0,0), (1,0), (1,1), (0,1) to q[0...3].
func unitHomography(_ q: [CGPoint]) -> [Double]? {
    let src: [(Double, Double)] = [(0, 0), (1, 0), (1, 1), (0, 1)]
    var A = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
    for k in 0..<4 {
        let (x, y) = src[k]; let u = Double(q[k].x), v = Double(q[k].y)
        A[2 * k] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u]
        A[2 * k + 1] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
    }
    for c in 0..<8 {
        var piv = c
        for r in c..<8 where abs(A[r][c]) > abs(A[piv][c]) { piv = r }
        guard abs(A[piv][c]) > 1e-12 else { return nil }
        A.swapAt(c, piv)
        for r in 0..<8 where r != c {
            let f = A[r][c] / A[c][c]
            if f != 0 { for k in c..<9 { A[r][k] -= f * A[c][k] } }
        }
    }
    var h = (0..<8).map { A[$0][8] / A[$0][$0] }
    h.append(1)
    return h
}

func applyH(_ h: [Double], _ x: Double, _ y: Double) -> (Double, Double) {
    let w = h[6] * x + h[7] * y + h[8]
    return ((h[0] * x + h[1] * y + h[2]) / w, (h[3] * x + h[4] * y + h[5]) / w)
}

func invertH(_ h: [Double]) -> [Double]? {
    let a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], i = h[7], j = h[8]
    let det = a * (e * j - f * i) - b * (d * j - f * g) + c * (d * i - e * g)
    guard abs(det) > 1e-15 else { return nil }
    return [(e * j - f * i) / det, (c * i - b * j) / det, (b * f - c * e) / det,
            (f * g - d * j) / det, (a * j - c * g) / det, (c * d - a * f) / det,
            (d * i - e * g) / det, (b * g - a * i) / det, (a * e - b * d) / det]
}

/// An image's RGBA8 pixels, top row first.
func pixels(_ img: CGImage) -> [UInt8] {
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    buf.withUnsafeMutableBytes { raw in
        if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                               space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }
    return buf
}

func percentile(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

func r2(_ x: Double) -> Double { (x * 100).rounded() / 100 }

/// One processed frame kept for the contact sheet.
struct Thumb {
    var index: Int
    var image: CGImage
    var label: String
    var tracked: [CGPoint]?   // top-left origin, full-frame pixels
    var truth: [CGPoint]?
    var frameSize: CGSize
}

func contactSheet(_ thumbs: [Thumb], columns: Int, cellWidth: CGFloat) -> CGImage? {
    guard let first = thumbs.first else { return nil }
    let aspect = first.frameSize.height / first.frameSize.width
    let cw = cellWidth, ch = (cellWidth * aspect).rounded()
    let rows = (thumbs.count + columns - 1) / columns
    let W = Int(cw) * columns, H = Int(ch + 18) * rows
    guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    for (n, t) in thumbs.enumerated() {
        let col = n % columns, row = n / columns
        let x0 = CGFloat(col) * cw
        let yTop = CGFloat(row) * (ch + 18)              // from the top
        let cell = CGRect(x: x0, y: CGFloat(H) - yTop - ch, width: cw, height: ch)
        ctx.draw(t.image, in: cell)
        let sx = cw / t.frameSize.width, sy = ch / t.frameSize.height
        func toCell(_ p: CGPoint) -> CGPoint { CGPoint(x: cell.minX + p.x * sx, y: cell.maxY - p.y * sy) }
        func poly(_ pts: [CGPoint], _ color: CGColor) {
            ctx.setStrokeColor(color); ctx.setLineWidth(1.5)
            ctx.beginPath(); ctx.move(to: toCell(pts[0]))
            for p in pts.dropFirst() { ctx.addLine(to: toCell(p)) }
            ctx.closePath(); ctx.strokePath()
        }
        if let g = t.truth { poly(g, CGColor(red: 0, green: 1, blue: 0, alpha: 0.9)) }
        if let q = t.tracked { poly(q, CGColor(red: 1, green: 0, blue: 1, alpha: 0.9)) }
        let attr = NSAttributedString(string: t.label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 10, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: x0 + 3, y: CGFloat(H) - yTop - ch - 13)
        CTLineDraw(line, ctx)
    }
    return ctx.makeImage()
}

// MARK: - Run

let args = CommandLine.arguments
guard args.count >= 6 else { fail("usage: harness synth|video <input> <fakeFace.png> <outPrefix> <analysisScale>") }
let mode = args[1], input = args[2], facePath = args[3], outPrefix = args[4]
let analysisScale = CGFloat(Double(args[5]) ?? 0.5)

let albedo = FramePipeline.makeAlbedo(loadCGImage(facePath)).normal
let pipe = FramePipeline(context: ciContext)
pipe.tracker.analysisScale = analysisScale
// (a real video is looked at in as much detail as the app looks at the camera: its long side at
// about 960 pixels, whatever size it was recorded or saved at)
if mode == "video" { pipe.tracker.analysisLongSide = 960 }
var cfg = RenderConfig()
cfg.mirror = false
// Video tests: re-shoot the clip as if the phone were held off level (degrees, swaying over time:
// forward/back, side to side, twist). 0 = as filmed.
var tiltPitch = 0.0, tiltYaw = 0.0, tiltRoll = 0.0
/// The frame as the camera would have seen it with the card at a swaying angle (see tiltPitch).
/// Where the tilted frame no longer reaches, its edge pixels carry on outward (a phone's picture
/// always fills the screen; a flat grey wedge would add hard straight edges no camera shows).
func tilted(_ img: CIImage, w: Double, h: Double, t: Double) -> CIImage {
    guard tiltPitch != 0 || tiltYaw != 0 || tiltRoll != 0 else { return img }
    let a = tiltPitch * .pi / 180 * sin(2 * .pi * t / 4.0)
    let b = tiltYaw * .pi / 180 * sin(2 * .pi * t / 5.3 + 1.0)
    let c = tiltRoll * .pi / 180 * sin(2 * .pi * t / 6.7 + 2.0)
    // The card (a plane) turned about the point at the middle of the picture: what the camera sees
    // when the phone isn't level and the card is still held above it. The principal point stays in
    // the middle and the focal length is the one the app assumes, as on the phone.
    let f = PlanarTracker.focalFraction * min(w, h)
    func mul(_ m: [[Double]], _ n: [[Double]]) -> [[Double]] {
        (0..<3).map { i in (0..<3).map { j in (0..<3).reduce(0.0) { $0 + m[i][$1] * n[$1][j] } } }
    }
    let K: [[Double]] = [[f, 0, w / 2], [0, f, h / 2], [0, 0, 1]]
    let Ki: [[Double]] = [[1 / f, 0, -w / (2 * f)], [0, 1 / f, -h / (2 * f)], [0, 0, 1]]
    let Rx: [[Double]] = [[1, 0, 0], [0, cos(a), -sin(a)], [0, sin(a), cos(a)]]
    let Ry: [[Double]] = [[cos(b), 0, sin(b)], [0, 1, 0], [-sin(b), 0, cos(b)]]
    let Rz: [[Double]] = [[cos(c), -sin(c), 0], [sin(c), cos(c), 0], [0, 0, 1]]
    let R = mul(Rz, mul(Ry, Rx))
    let M: [[Double]] = [[R[0][0], R[0][1], 0], [R[1][0], R[1][1], 0], [R[2][0], R[2][1], 1]]
    let H = mul(K, mul(M, Ki))
    // Each screen corner pulled back to where it comes from in the original picture (the inverse
    // turn), then that patch of the picture, its border pixels carried outward (clamped) where it
    // runs off the original, straightened onto the screen: exactly the turn H, and the screen is full.
    let det = H[0][0] * (H[1][1] * H[2][2] - H[1][2] * H[2][1]) - H[0][1] * (H[1][0] * H[2][2] - H[1][2] * H[2][0])
        + H[0][2] * (H[1][0] * H[2][1] - H[1][1] * H[2][0])
    let Hi: [[Double]] = [
        [(H[1][1] * H[2][2] - H[1][2] * H[2][1]) / det, (H[0][2] * H[2][1] - H[0][1] * H[2][2]) / det, (H[0][1] * H[1][2] - H[0][2] * H[1][1]) / det],
        [(H[1][2] * H[2][0] - H[1][0] * H[2][2]) / det, (H[0][0] * H[2][2] - H[0][2] * H[2][0]) / det, (H[0][2] * H[1][0] - H[0][0] * H[1][2]) / det],
        [(H[1][0] * H[2][1] - H[1][1] * H[2][0]) / det, (H[0][1] * H[2][0] - H[0][0] * H[2][1]) / det, (H[0][0] * H[1][1] - H[0][1] * H[1][0]) / det]]
    func back(_ x: Double, _ y: Double) -> CIVector {
        let X = Hi[0][0] * x + Hi[0][1] * y + Hi[0][2], Y = Hi[1][0] * x + Hi[1][1] * y + Hi[1][2]
        let Z = Hi[2][0] * x + Hi[2][1] * y + Hi[2][2]
        return CIVector(x: CGFloat(X / Z), y: CGFloat(Y / Z))
    }
    // (CIImage's y runs up, the matrix's down: the same kind of tilt either way, mirrored)
    let frame = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
    let straight = img.clampedToExtent().applyingFilter("CIPerspectiveCorrection", parameters: [
        "inputTopLeft": back(0, h), "inputTopRight": back(w, h),
        "inputBottomLeft": back(0, 0), "inputBottomRight": back(w, 0)])
    let se = straight.extent
    guard se.width.isFinite, se.height.isFinite, se.width > 1, se.height > 1 else {
        print("tilt: straightened extent \(se), falling back to the original frame")
        return img
    }
    let filled = straight
        .transformed(by: CGAffineTransform(translationX: -se.minX, y: -se.minY))
        .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / se.width, y: CGFloat(h) / se.height))
    return filled.cropped(to: frame)
}

// Video tests: re-shoot the clip as if the light changed while filming. Every `lightPeriod` seconds
// the light on the scene switches between full and `lightStep` of it (a lamp switched, a hand's
// shadow, walking under a different light), suddenly; with `lightTint` the dimmer light is also
// coloured (1 = a strong red cast, like a red lamp; with `lightHue` 1, purple, like a party light).
// The camera's exposure then pulls the brightness most of the way back over about a third of a
// second, and its white balance a little of the colour back more slowly, as a phone's do. With
// `lightPhase` 1 the clip starts under the dimmer light (the app opened under it). 0 = as filmed.
var lightStep = 0.0, lightTint = 0.0, lightPeriod = 2.0, lightPhase = 0.0, lightHue = 0.0
func relit(_ img: CIImage, t: Double) -> CIImage {
    guard lightStep > 0 || lightTint != 0 else { return img }
    let step = lightStep > 0 ? lightStep : 1
    let tt = t + lightPhase * lightPeriod
    let k = Int(floor(tt / lightPeriod)), since = tt - Double(k) * lightPeriod
    let dim = k % 2 == 1
    // scene light now and before the last switch
    let now = dim ? step : 1.0, before = k == 0 ? 1.0 : (dim ? 1.0 : step)
    // exposure: aims to undo 80% of the change (in stops), getting there with a 0.35 s time constant
    func target(_ l: Double) -> Double { pow(1 / l, 0.8) }
    let e = target(now) + (target(before) - target(now)) * exp(-since / 0.35)
    let g = max(0.05, now * e)
    // colour: the dim light's tint, white balance taking back 40% of it with a 0.8 s time constant
    let cast = dim ? lightTint * (1 - 0.4 * (1 - exp(-since / 0.8))) : 0
    let hue = lightHue >= 0.5 ? (0.35, -0.4, 0.25) : (0.45, -0.2, -0.35)
    let r = g * (1 + hue.0 * cast), gr = g * (1 + hue.1 * cast), bl = g * (1 + hue.2 * cast)
    return img.applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: CGFloat(r), y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: CGFloat(gr), z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(bl), w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]).cropped(to: img.extent)
}

cfg.adaptiveHeadStart = false   // keep every frame (the metrics score each frame by its index)
// Optional settings to try instead of the app's, "key=value,key=value" (to compare variants in one run).
if args.count > 6 {
    for kv in args[6].split(separator: ",") {
        let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
        guard p.count == 2, let v = Double(p[1]) else { continue }
        switch p[0] {
        case "hs": cfg.headStartFrames = Int(v)
        case "inset": cfg.insetScale = v
        case "mc": Tuning.smoothMinCutoff = v
        case "beta": Tuning.smoothBeta = v
        case "dc": Tuning.smoothDCutoff = v
        case "cf": Tuning.confirmFrames = Int(v)
        case "entry": Tuning.entryByIndex = v != 0
        case "hold": pipe.entryHoldMax = Int(v)
        case "print": Tuning.printingGuard = v != 0
        case "corner": Tuning.cornerSearch = v != 0
        case "carry": Tuning.exitCarryOn = v != 0
        case "search": Tuning.pictureSearch = v != 0
        case "wb": Tuning.cardWhiteBalance = v != 0
        case "fastlight": Tuning.fastLight = v != 0
        case "edgelight": Tuning.edgeLight = v != 0
        case "rearm": pipe.rearmAfter = v
        case "even": Tuning.evenInset = v != 0; Tuning.evenLocalTrack = v != 0; Tuning.evenLocalDetect = v != 0
        case "eveninset": Tuning.evenInset = v != 0
        case "eventrack": Tuning.evenLocalTrack = v != 0
        case "evendetect": Tuning.evenLocalDetect = v != 0
        case "shadowmatch": Tuning.shadowMatch = v != 0
        case "bandpast": Tuning.bandPast = v != 0
        case "tiltlearn": Tuning.tiltLearn = v != 0
        case "shadowline": Tuning.shadowLine = v != 0
        case "dimink": Tuning.dimInk = v != 0
        case "paleink": Tuning.paleInk = v != 0
        case "paletrack": Tuning.paleTrack = v != 0
        case "steadylearn": Tuning.steadyLearn = v != 0
        case "palemode": Tuning.paleMode = Int(v)
        case "inkfallback": Tuning.inkFallback = v != 0
        case "tilthold": Tuning.tiltHold = v != 0
        case "steadyfingers": Tuning.steadyFingers = v != 0
        case "iproof": Tuning.indexProof = v != 0
        case "tiltp": tiltPitch = v
        case "tilty": tiltYaw = v
        case "tiltr": tiltRoll = v
        case "lstep": lightStep = v
        case "ltint": lightTint = v
        case "lperiod": lightPeriod = v
        case "lphase": lightPhase = v
        case "lhue": lightHue = v
        case "clight": Tuning.colouredLight = v != 0
        case "protect": Tuning.protectedPreview = v != 0
        case "distant": Tuning.distantCards = v != 0
        case "initialcolour": Tuning.initialColour = v != 0
        case "guardjumps": Tuning.guardJumps = v != 0
        case "dimanalysis": Tuning.dimAnalysis = v != 0
        case "softfinger": Tuning.softFingerMask = v != 0
        case "repairtilt": Tuning.repairTilt = v != 0
        case "fastopen":
            Tuning.fastOpening = v != 0
            cfg.adaptiveHeadStart = true
        case "keep": Tuning.keepUntilSnap = v != 0
        case "fon": Tuning.fingerOnLevel = Float(v)
        case "fblur": Tuning.fingerEdgeBlur = v
        case "leave": Tuning.leavingInside = v
        case "hmatch": Tuning.holdMatch = Float(v)
        case "focal": PlanarTracker.focalFraction = v
        default: FileHandle.standardError.write("unknown setting \(p[0])\n".data(using: .utf8)!)
        }
    }
    pipe.reset()   // (picks up the new settings)
}

var drew: [Bool] = []
var quads: [[CGPoint]?] = []
var sources: [String: Int] = [:]
var reasons: [String: Int] = [:]
var msPerFrame: [Double] = []
var thumbs: [Thumb] = []
var frameSize = CGSize.zero

var previewGuard = PreviewGuard()
var firstLiveFrame = -1
var previewHistory: [String] = []
var previewCounts: [String: Int] = [:]
var trace = "i,drew,source,reason,score,x0,y0,x1,y1,x2,y2,x3,y3,debug,rx0,ry0,rx1,ry1,rx2,ry2,rx3,ry3\n"

// Every candidate detection scored on the first frames of a clip (where a card comes into view),
// by input frame, corners top-left origin.
pipe.tracker.keepCandidates = true
var cands = "i,how,score,x0,y0,x1,y1,x2,y2,x3,y3,note\n"
func dumpCandidates(_ i: Int, _ h: CGFloat) {
    for c in pipe.tracker.lastCandidates {
        let q = c.quad.points.map { String(format: "%.1f,%.1f", $0.x, h - $0.y) }.joined(separator: ",")
        cands += "\(i),\(c.how),\(String(format: "%.3f", c.score)),\(q),\(c.note.replacingOccurrences(of: ",", with: ";"))\n"
    }
}

func record(_ i: Int, _ out: FramePipeline.Output, _ h: CGFloat, ms: Double) {
    let action = previewGuard.next(armed: out.status.reason != "revealed", verified: out.verified, time: out.time, corners: out.quad?.points ?? [])
    if firstLiveFrame < 0, Tuning.protectedPreview ? action == .live : out.drewOverlay {
        firstLiveFrame = i
    }
    previewHistory.append(action.rawValue)
    previewCounts[Tuning.protectedPreview ? action.rawValue : "legacy", default: 0] += 1
    drew.append(out.drewOverlay)
    let q = out.quad.map { q in q.points.map { CGPoint(x: $0.x, y: h - $0.y) } }
    quads.append(q)
    let qs = q.map { $0.map { String(format: "%.1f,%.1f", $0.x, $0.y) }.joined(separator: ",") } ?? ",,,,,,,"
    let raw = out.status.raw.map { q in q.points.map { String(format: "%.1f,%.1f", $0.x, h - $0.y) }.joined(separator: ",") } ?? ",,,,,,,"
    trace += "\(i),\(out.drewOverlay ? 1 : 0),\(out.status.source),\(out.status.reason),\(String(format: "%.3f", out.status.score)),\(qs),\(out.status.debug.replacingOccurrences(of: ",", with: ";")),\(raw)\n"
    sources[out.status.source, default: 0] += 1
    let r = out.status.reason.hasPrefix("low paper") ? "low paper" : out.status.reason
    reasons[r, default: 0] += 1
    msPerFrame.append(ms)
}

if mode == "synth" {
    struct GTFrame: Decodable {
        let i: Int; let visible: Bool; let corners: [[Double]]; let still: Bool; let inframe: Double?
        let paper: [[Double]]?; let expect: String?
    }
    struct GT: Decodable {
        let width: Int; let height: Int; let fps: Double; let frames: [GTFrame]
        let reveal_at: Int?; let paper_grid: [Int]?
    }
    let gtData = try! Data(contentsOf: URL(fileURLWithPath: input + "/gt.json"))
    let gt = try! JSONDecoder().decode(GT.self, from: gtData)
    frameSize = CGSize(width: gt.width, height: gt.height)
    let pb = makeBuffer(gt.width, gt.height)
    let sheetEvery = max(1, gt.frames.count / 12)
    var errors: [Double] = []
    var errorByFrame: [Int: Double] = [:]
    var outputs: [Int: CIImage] = [:]

    // Places on the fake face where it is plain paper (well inside it, clear of the printing): there
    // the fake must come out the colour of the real card's paper under the same light.
    var paperNodes: [(Double, Double)] = []
    do {
        let face = loadCGImage(facePath)
        let fw = face.width, fh = face.height
        let fp = pixels(face)
        for jv in 0..<25 {
            for ju in 0..<17 {
                let u = 0.12 + 0.76 * Double(ju) / 16, v = 0.09 + 0.82 * Double(jv) / 24
                let cx = Int(u * Double(fw)), cy = Int(v * Double(fh))
                var minL = 255.0
                for dy in -6...6 {
                    for dx in -6...6 {
                        let x = min(fw - 1, max(0, cx + dx)), y = min(fh - 1, max(0, cy + dy))
                        let k = (y * fw + x) * 4
                        minL = min(minL, 0.3 * Double(fp[k]) + 0.59 * Double(fp[k + 1]) + 0.11 * Double(fp[k + 2]))
                    }
                }
                if minL > 235 { paperNodes.append((u, v)) }
            }
        }
    }
    var toneErrs: [Double] = []
    var toneLumErrs: [Double] = []
    var toneByFrame: [Int: Double] = [:]
    /// Mean difference (sRGB levels, all three colours) between the fake's paper as shown and the
    /// real card's paper under the same light, over the plain-paper places of the fake in view.
    func tone(_ out: FramePipeline.Output, _ f: GTFrame) -> (Double, Double)? {
        guard out.drewOverlay, let paper = f.paper, let grid = gt.paper_grid, grid.count == 2,
              let q = quads.last!, q.count == 4, let hT = unitHomography(q),
              let hG = unitHomography(f.corners.map { CGPoint(x: $0[0], y: $0[1]) }), let hGi = invertH(hG),
              let cg = render(out.image) else { return nil }
        let px = pixels(cg)
        let W = cg.width, H = cg.height
        let gu = grid[0], gv = grid[1]
        var sum = 0.0, lsum = 0.0, n = 0
        for (u, v) in paperNodes {
            let (x, y) = applyH(hT, u, v)
            let xi = Int(x.rounded()), yi = Int(y.rounded())
            guard xi >= 2, yi >= 2, xi < W - 2, yi < H - 2 else { continue }
            let (ru, rv) = applyH(hGi, x, y)            // where that is on the real card
            guard ru > 0.05, ru < 0.95, rv > 0.05, rv < 0.95 else { continue }
            var o = [0.0, 0.0, 0.0]
            for dy in -1...1 { for dx in -1...1 { let k = ((yi + dy) * W + xi + dx) * 4; for c in 0..<3 { o[c] += Double(px[k + c]) / 9 } } }
            let fx = ru * Double(gu - 1), fy = rv * Double(gv - 1)
            let x0 = min(gu - 2, Int(fx)), y0 = min(gv - 2, Int(fy))
            let ax = fx - Double(x0), ay = fy - Double(y0)
            var e = [0.0, 0.0, 0.0]
            for c in 0..<3 {
                let p00 = paper[y0 * gu + x0][c], p10 = paper[y0 * gu + x0 + 1][c]
                let p01 = paper[(y0 + 1) * gu + x0][c], p11 = paper[(y0 + 1) * gu + x0 + 1][c]
                e[c] = (1 - ay) * ((1 - ax) * p00 + ax * p10) + ay * ((1 - ax) * p01 + ax * p11)
            }
            sum += (abs(o[0] - e[0]) + abs(o[1] - e[1]) + abs(o[2] - e[2])) / 3
            let lo = 0.3 * o[0] + 0.59 * o[1] + 0.11 * o[2], le = 0.3 * e[0] + 0.59 * e[1] + 0.11 * e[2]
            lsum += abs(lo - le)
            n += 1
        }
        return n >= 4 ? (sum / Double(n), lsum / Double(n)) : nil
    }

    // The trick's state, as the app runs it: armed, revealed at `reveal_at` (if the clip has one),
    // and re-armed by the pipeline's own rule.
    var armed = true
    var armedShown: [Int: Bool] = [:]

    // The pipeline shows each frame a few frames late (head start): score every frame as it is
    // shown, by its own index.
    var shownUpTo = -1
    func handle(_ out: FramePipeline.Output, ms: Double) {
        guard out.frameIndex > shownUpTo, out.frameIndex < gt.frames.count else { return }   // repeats while filling
        shownUpTo = out.frameIndex
        let f = gt.frames[out.frameIndex]
        record(f.i, out, CGFloat(gt.height), ms: ms)
        armedShown[f.i] = armed
        if let (te, tl) = tone(out, f) { toneErrs.append(te); toneLumErrs.append(tl); toneByFrame[f.i] = te }
        let truth = f.corners.map { CGPoint(x: $0[0], y: $0[1]) }
        if out.drewOverlay, f.visible, let q = quads.last!, q.count == 4 {
            let e = quadError(q, truth)
            errors.append(e)
            errorByFrame[f.i] = e
        }
        if f.i % sheetEvery == 0 {
            if let img = render(out.image) { outputs[f.i] = CIImage(cgImage: img) }
        }
    }
    for f in gt.frames {
        let cg = loadCGImage(String(format: "%@/frame_%05d.jpg", input, f.i))
        ciContext.render(CIImage(cgImage: cg), to: pb)
        let t0 = Date()
        if let r = gt.reveal_at, f.i == r { armed = false }
        let tf = Double(f.i) / gt.fps
        let out = pipe.process(pb, time: tf, cfg: cfg, armed: armed, albedo: albedo)
        dumpCandidates(f.i, CGFloat(gt.height))
        handle(out, ms: Date().timeIntervalSince(t0) * 1000)
        // (frames kept back while the picture held for a card coming in)
        if let extra = pipe.catchUp(cfg: cfg, armed: armed, albedo: albedo) { handle(extra, ms: 0) }
        if pipe.autoRearmDue(armed: armed, now: tf) { armed = true }
    }
    for out in pipe.drain(cfg: cfg, armed: armed, albedo: albedo) { handle(out, ms: 0) }

    // Metrics
    let firstLock = drew.firstIndex(of: true) ?? gt.frames.count
    var visibleAfterLock = 0, covered = 0, exposures: [Int] = [], flickers = 0, falseDraw = 0
    for f in gt.frames where f.i >= firstLock {
        // allow 3 frames to re-acquire after the card comes back into view
        let justReturned = (1...3).contains { f.i - $0 >= 0 && !gt.frames[f.i - $0].visible }
        if f.visible && !justReturned {
            visibleAfterLock += 1
            if drew[f.i] { covered += 1 } else { exposures.append(f.i) }
            if f.i > 0 && drew[f.i - 1] && !drew[f.i] { flickers += 1 }
        }
        if !f.visible && drew[f.i] { falseDraw += 1 }
    }
    // The two things the audience must never see:
    // the real card while a good part of it is in view (from the very first frame it enters), and
    // a fake card painted where there is (almost) no card.
    var entryExposed: [Int] = [], ghost: [Int] = []
    // (and, in a clip with a reveal, the fake while it should be the real card)
    var fakeWhileRevealed: [Int] = []
    for f in gt.frames {
        let inf = f.inframe ?? (f.visible ? 1 : 0)
        let wantReal = f.expect == "real"
        if inf >= 0.2 && !drew[f.i] && !wantReal { entryExposed.append(f.i) }
        if inf < 0.05 && drew[f.i] { ghost.append(f.i) }
        if wantReal && drew[f.i] { fakeWhileRevealed.append(f.i) }
    }
    // Jitter during the still hold: spread of each tracked corner around its mean.
    var stillCorners: [[CGPoint]] = []
    for f in gt.frames where f.still && drew[f.i] { if let q = quads[f.i] { stillCorners.append(q) } }
    var jitter = 0.0
    if stillCorners.count > 3 {
        let ref = stillCorners[0]
        let aligned = stillCorners.map { q -> [CGPoint] in
            // align labelling to the first frame
            var best = q; var bestE = Double.infinity
            for s in 0..<4 { let r = (0..<4).map { q[($0 + s) % 4] }; let e = zip(r, ref).map { dist($0, $1) }.reduce(0, +); if e < bestE { bestE = e; best = r } }
            return best
        }
        var total = 0.0
        for k in 0..<4 {
            let xs = aligned.map { Double($0[k].x) }, ys = aligned.map { Double($0[k].y) }
            let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
            var sq = 0.0
            for (x, y) in zip(xs, ys) {
                let dx = x - mx, dy = y - my
                sq += dx * dx + dy * dy
            }
            total += (sq / Double(xs.count)).squareRoot()
        }
        jitter = total / 4
    }
    let worst = errorByFrame.sorted { $0.value > $1.value }.prefix(5).map { "#\($0.key): \(r2($0.value)) px" }
    let metrics: [String: Any] = [
        "frames": gt.frames.count,
        "first_live_frame": firstLiveFrame,
        "preview_history": previewHistory,
        "preview_frames": previewCounts,
        "first_lock_frame": firstLock,
        "coverage_pct": r2(100 * Double(covered) / Double(max(1, visibleAfterLock))),
        "exposed_frames": exposures.count,
        "exposed_frame_list": Array(exposures.prefix(40)),
        "flicker_events": flickers,
        "false_draw_frames": falseDraw,
        "real_card_shown_frames": entryExposed.count,
        "real_card_shown_list": Array(entryExposed.prefix(40)),
        "ghost_frames": ghost.count,
        "ghost_list": Array(ghost.prefix(40)),
        "fake_while_revealed_frames": fakeWhileRevealed.count,
        "fake_while_revealed_list": Array(fakeWhileRevealed.prefix(40)),
        "rearmed_at_frame": gt.reveal_at.map { r in (r..<gt.frames.count).first { armedShown[$0] == true } ?? -1 } ?? -1,
        "tone_err_mean": r2(toneErrs.isEmpty ? -1 : toneErrs.reduce(0, +) / Double(toneErrs.count)),
        "tone_err_p95": r2(percentile(toneErrs, 0.95)),
        "tone_err_max": r2(toneErrs.max() ?? -1),
        "tone_lum_err_mean": r2(toneLumErrs.isEmpty ? -1 : toneLumErrs.reduce(0, +) / Double(toneLumErrs.count)),
        "tone_frames_over_8": toneErrs.filter { $0 > 8 }.count,
        "tone_worst": toneByFrame.sorted { $0.value > $1.value }.prefix(6).map { "#\($0.key): \(r2($0.value))" },
        "paper_nodes": paperNodes.count,
        "tone_by_frame": Dictionary(uniqueKeysWithValues: toneByFrame.map { (String($0.key), r2($0.value)) }),
        "corner_err_mean_px": r2(errors.isEmpty ? -1 : errors.reduce(0, +) / Double(errors.count)),
        "corner_err_p95_px": r2(percentile(errors, 0.95)),
        "corner_err_max_px": r2(errors.max() ?? -1),
        "still_jitter_px": r2(jitter),
        "ms_per_frame_mean": r2(msPerFrame.reduce(0, +) / Double(max(1, msPerFrame.count))),
        "ms_per_frame_p95": r2(percentile(msPerFrame, 0.95)),
        "sources": sources,
        "reasons": reasons,
        "document_detector_errors": pipe.tracker.documentErrors,
        "worst_frames": worst,
        "frame": "\(gt.width)x\(gt.height)",
        "head_start": cfg.headStartFrames,
        "paint_inset": [Compositor.paintInset(cfg.insetScale).x, Compositor.paintInset(cfg.insetScale).y],
        "opaque_inset": [Compositor.opaqueInset(cfg.insetScale).x, Compositor.opaqueInset(cfg.insetScale).y]
    ]
    writeJSON(metrics, outPrefix + ".json")
    try? trace.write(toFile: outPrefix + "_trace.csv", atomically: true, encoding: .utf8)
    try? cands.write(toFile: outPrefix + "_cands.csv", atomically: true, encoding: .utf8)

    // Contact sheet: evenly spaced frames, then the worst-error frames.
    for (i, img) in outputs.sorted(by: { $0.key < $1.key }) {
        guard let cg = render(img) else { continue }
        let f = gt.frames[i]
        let e = errorByFrame[i].map { String(format: " err %.1f", $0) } ?? ""
        thumbs.append(Thumb(index: i, image: cg, label: "#\(i) \(drew[i] ? "FAKE" : "real")\(e)",
                            tracked: quads[i], truth: f.corners.map { CGPoint(x: $0[0], y: $0[1]) }, frameSize: frameSize))
    }
    if let sheet = contactSheet(thumbs, columns: 6, cellWidth: 200) { writeJPEG(sheet, outPrefix + ".jpg") }
    print(String(data: try! JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)

} else if mode == "video" {
    let asset = AVURLAsset(url: URL(fileURLWithPath: input))
    guard let track = asset.tracks(withMediaType: .video).first else { fail("no video track") }
    let t = track.preferredTransform
    let angle = atan2(t.b, t.a) * 180 / .pi
    let orientation: CGImagePropertyOrientation
    switch Int(angle.rounded()) {
    case 90: orientation = .right
    case -90: orientation = .left
    case 180, -180: orientation = .down
    default: orientation = .up
    }
    let reader = try! AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    reader.add(output)
    reader.startReading()

    var pb: CVPixelBuffer?
    var lastKept = -1.0
    var shownUpTo = -1
    var inputIndex = 0
    var collected: [(Int, CGImage)] = []
    var writer: AVAssetWriter?
    var writerInput: AVAssetWriterInput?
    var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    let outMovie = outPrefix + ".mp4"
    try? FileManager.default.removeItem(atPath: outMovie)
    var startTime: CMTime?
    var outW = 0, outH = 0

    func emit(_ out: FramePipeline.Output, ms: Double, w: Int, h: Int) {
        guard out.frameIndex > shownUpTo else { return }   // repeats while the head start fills
        shownUpTo = out.frameIndex
        let index = out.frameIndex
        record(index, out, CGFloat(h), ms: ms)

        // Write the result at half size, with the tracked corners drawn (magenta) when tracking.
        if let ad = adaptor, let wi = writerInput, let pool = ad.pixelBufferPool {
            var ob: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &ob)
            if let ob = ob {
                var frameOut = out.image.transformed(by: CGAffineTransform(scaleX: CGFloat(outW) / CGFloat(w), y: CGFloat(outH) / CGFloat(h)))
                if !out.drewOverlay, let q = out.quad {
                    // show where the tracker thinks the card is, so misses are visible
                    for p in q.points {
                        let s = CGPoint(x: p.x * CGFloat(outW) / CGFloat(w), y: p.y * CGFloat(outH) / CGFloat(h))
                        frameOut = CIImage(color: CIColor(red: 1, green: 0, blue: 1)).cropped(to: CGRect(x: s.x - 4, y: s.y - 4, width: 8, height: 8)).composited(over: frameOut)
                    }
                }
                ciContext.render(frameOut.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH)), to: ob)
                let rel = CMTimeSubtract(CMTime(seconds: out.time, preferredTimescale: 600), startTime ?? .zero)
                while !wi.isReadyForMoreMediaData { usleep(2000) }
                ad.append(ob, withPresentationTime: rel)
            }
        }
        if index % 10 == 0, let cg = render(out.image) { collected.append((index, cg)) }
    }

    while let sb = output.copyNextSampleBuffer() {
        guard let src = CMSampleBufferGetImageBuffer(sb) else { continue }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let ts = pts.seconds
        if lastKept >= 0 && ts - lastKept < 1.0 / 30 - 0.004 { continue }   // run at 30 fps like the app
        lastKept = ts
        let img = CIImage(cvPixelBuffer: src).oriented(orientation)
        let e = img.extent
        let upright = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        let w = Int(e.width), h = Int(e.height)
        if pb == nil {
            pb = makeBuffer(w, h)
            frameSize = CGSize(width: w, height: h)
            outW = (w / 2) & ~1; outH = (h / 2) & ~1
            writer = try? AVAssetWriter(outputURL: URL(fileURLWithPath: outMovie), fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: outW, AVVideoHeightKey: outH,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_500_000]
            ])
            input.expectsMediaDataInRealTime = false
            writerInput = input
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outW, kCVPixelBufferHeightKey as String: outH
            ])
            if let wr = writer, wr.canAdd(input) { wr.add(input); wr.startWriting(); wr.startSession(atSourceTime: .zero) }
        }
        ciContext.render(relit(tilted(upright, w: Double(w), h: Double(h), t: ts), t: ts), to: pb!)
        let t0 = Date()
        let out = pipe.process(pb!, time: ts, cfg: cfg, armed: true, albedo: albedo)
        let ms = Date().timeIntervalSince(t0) * 1000
        dumpCandidates(inputIndex, CGFloat(h))
        inputIndex += 1
        if startTime == nil { startTime = pts }
        emit(out, ms: ms, w: w, h: h)
        if let extra = pipe.catchUp(cfg: cfg, armed: true, albedo: albedo) { emit(extra, ms: 0, w: w, h: h) }
    }
    for out in pipe.drain(cfg: cfg, armed: true, albedo: albedo) {
        emit(out, ms: 0, w: Int(frameSize.width), h: Int(frameSize.height))
    }
    if let wi = writerInput, let wr = writer {
        wi.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        wr.finishWriting { sem.signal() }
        sem.wait()
    }

    // Metrics without ground truth
    let firstLock = drew.firstIndex(of: true) ?? drew.count
    var flickers = 0, longestGap = 0, gap = 0, covered = 0
    for i in firstLock..<drew.count {
        if drew[i] { covered += 1; gap = 0 } else { gap += 1; longestGap = max(longestGap, gap) }
        if i > firstLock && drew[i - 1] && !drew[i] { flickers += 1 }
    }
    // Jitter proxy: second difference of corners over consecutive drawn frames.
    var accel: [Double] = []
    if drew.count > 2 {
        for i in 2..<drew.count where drew[i] && drew[i - 1] && drew[i - 2] {
            if let a = quads[i - 2], let b = quads[i - 1], let c = quads[i] {
                let aa = (0..<4).map { k in dist(CGPoint(x: a[k].x - 2 * b[k].x + c[k].x, y: a[k].y - 2 * b[k].y + c[k].y), .zero) }
                accel.append(aa.reduce(0, +) / 4)
            }
        }
    }
    let metrics: [String: Any] = [
        "frames": drew.count,
        "first_live_frame": firstLiveFrame,
        "preview_history": previewHistory,
        "preview_frames": previewCounts,
        "first_lock_frame": firstLock,
        "coverage_after_lock_pct": r2(100 * Double(covered) / Double(max(1, drew.count - firstLock))),
        "flicker_events": flickers,
        "longest_gap_frames": longestGap,
        "corner_accel_median_px": r2(percentile(accel, 0.5)),
        "corner_accel_p95_px": r2(percentile(accel, 0.95)),
        "ms_per_frame_mean": r2(msPerFrame.reduce(0, +) / Double(max(1, msPerFrame.count))),
        "sources": sources,
        "reasons": reasons,
        "document_detector_errors": pipe.tracker.documentErrors,
        "frame": "\(Int(frameSize.width))x\(Int(frameSize.height))",
        "orientation_angle": r2(Double(angle))
    ]
    writeJSON(metrics, outPrefix + ".json")
    try? trace.write(toFile: outPrefix + "_trace.csv", atomically: true, encoding: .utf8)
    try? cands.write(toFile: outPrefix + "_cands.csv", atomically: true, encoding: .utf8)
    let pick = stride(from: 0, to: collected.count, by: max(1, collected.count / 12)).map { collected[$0] }
    for (i, cg) in pick.prefix(12) {
        thumbs.append(Thumb(index: i, image: cg, label: "#\(i) \(drew[i] ? "FAKE" : "real")",
                            tracked: drew[i] ? nil : quads[i], truth: nil, frameSize: frameSize))
    }
    if let sheet = contactSheet(thumbs, columns: 4, cellWidth: frameSize.width > frameSize.height ? 300 : 200) {
        writeJPEG(sheet, outPrefix + ".jpg")
    }
    print(String(data: try! JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
} else {
    fail("unknown mode \(mode)")
}
