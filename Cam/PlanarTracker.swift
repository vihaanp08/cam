import Foundation
import CoreGraphics

// Frame-to-frame card tracking that doesn't depend on the card's outline being visible:
// it follows texture points printed on the card (pips, indices) with pyramidal Lucas-Kanade
// optical flow, fits a rotation + scale + translation to them (RANSAC, so fingers and other
// stray points are ignored), then snaps each card edge to the strongest nearby edge in the image.
// All coordinates here are in "gray image" pixels: origin top-left, x right, y down.

/// A single-channel float image (values roughly 0...1).
struct GrayImage {
    let w: Int
    let h: Int
    var px: [Float]

    init(w: Int, h: Int, px: [Float]) {
        self.w = w; self.h = h; self.px = px
    }

    @inline(__always) func at(_ x: Int, _ y: Int) -> Float {
        let cx = min(max(x, 0), w - 1), cy = min(max(y, 0), h - 1)
        return px[cy * w + cx]
    }

    /// Bilinear sample with edge clamping.
    @inline(__always) func sample(_ x: Float, _ y: Float) -> Float {
        guard x.isFinite, y.isFinite else { return 0 }
        let fx = min(max(x, 0), Float(w - 1)), fy = min(max(y, 0), Float(h - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        let ax = fx - Float(x0), ay = fy - Float(y0)
        let r0 = y0 * w, r1 = y1 * w
        let top = px[r0 + x0] + (px[r0 + x1] - px[r0 + x0]) * ax
        let bot = px[r1 + x0] + (px[r1 + x1] - px[r1 + x0]) * ax
        return top + (bot - top) * ay
    }

    /// Inside the image with a 1-pixel margin.
    @inline(__always) func contains(_ x: Double, _ y: Double) -> Bool {
        x >= 1 && y >= 1 && x <= Double(w - 2) && y <= Double(h - 2)
    }

    /// Half-size image (2x2 average).
    func down() -> GrayImage {
        let nw = max(1, w / 2), nh = max(1, h / 2)
        var out = [Float](repeating: 0, count: nw * nh)
        px.withUnsafeBufferPointer { src in
            for y in 0..<nh {
                let r0 = (2 * y) * w, r1 = min(2 * y + 1, h - 1) * w
                for x in 0..<nw {
                    let x0 = 2 * x, x1 = min(2 * x + 1, w - 1)
                    out[y * nw + x] = 0.25 * (src[r0 + x0] + src[r0 + x1] + src[r1 + x0] + src[r1 + x1])
                }
            }
        }
        return GrayImage(w: nw, h: nh, px: out)
    }

    func pyramid(levels: Int) -> [GrayImage] {
        var p = [self]
        while p.count < levels, p.last!.w > 40, p.last!.h > 40 { p.append(p.last!.down()) }
        return p
    }
}

enum PlanarTracker {

    // MARK: - Feature points (Shi-Tomasi)

    /// Corners with strong texture inside the card (the quad shrunk by `shrink`), at least `minDist` apart.
    static func goodFeatures(_ g: GrayImage, quad: [CGPoint], shrink: CGFloat = 0.14, maxCount: Int = 60,
                             quality: Float = 0.01, minDist: Float = 6) -> [CGPoint] {
        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return [] }
        let inner = shrunk(quad, shrink)
        let xs = inner.map(\.x), ys = inner.map(\.y)
        let x0 = max(2, Int(xs.min()!.rounded(.down))), x1 = min(g.w - 3, Int(xs.max()!.rounded(.up)))
        let y0 = max(2, Int(ys.min()!.rounded(.down))), y1 = min(g.h - 3, Int(ys.max()!.rounded(.up)))
        guard x1 - x0 > 8, y1 - y0 > 8 else { return [] }
        let bw = x1 - x0 + 1, bh = y1 - y0 + 1

        // Gradient products
        var a = [Float](repeating: 0, count: bw * bh), b = a, c = a
        for y in 0..<bh {
            for x in 0..<bw {
                let gx = x0 + x, gy = y0 + y
                let ix = 0.5 * (g.at(gx + 1, gy) - g.at(gx - 1, gy))
                let iy = 0.5 * (g.at(gx, gy + 1) - g.at(gx, gy - 1))
                let i = y * bw + x
                a[i] = ix * ix; b[i] = ix * iy; c[i] = iy * iy
            }
        }
        // 7x7 box sums via integral images
        func integral(_ v: [Float]) -> [Float] {
            var s = [Float](repeating: 0, count: (bw + 1) * (bh + 1))
            for y in 0..<bh {
                var row: Float = 0
                for x in 0..<bw {
                    row += v[y * bw + x]
                    s[(y + 1) * (bw + 1) + x + 1] = s[y * (bw + 1) + x + 1] + row
                }
            }
            return s
        }
        let sa = integral(a), sb = integral(b), sc = integral(c)
        func box(_ s: [Float], _ x: Int, _ y: Int, _ r: Int) -> Float {
            let xa = max(0, x - r), xb = min(bw, x + r + 1), ya = max(0, y - r), yb = min(bh, y + r + 1)
            return s[yb * (bw + 1) + xb] - s[ya * (bw + 1) + xb] - s[yb * (bw + 1) + xa] + s[ya * (bw + 1) + xa]
        }
        var score = [Float](repeating: 0, count: bw * bh)
        var maxScore: Float = 0
        for y in 0..<bh {
            for x in 0..<bw {
                let p = CGPoint(x: CGFloat(x0 + x), y: CGFloat(y0 + y))
                guard inside(inner, p) else { continue }
                let A = box(sa, x, y, 3), B = box(sb, x, y, 3), C = box(sc, x, y, 3)
                let e = 0.5 * (A + C) - ((0.5 * (A - C)) * (0.5 * (A - C)) + B * B).squareRoot()
                score[y * bw + x] = e
                if e > maxScore { maxScore = e }
            }
        }
        guard maxScore > 0 else { return [] }
        let thr = quality * maxScore
        // local maxima (3x3) above threshold
        var cands: [(Float, Int, Int)] = []
        for y in 1..<(bh - 1) {
            for x in 1..<(bw - 1) {
                let s = score[y * bw + x]
                guard s > thr else { continue }
                var isMax = true
                for dy in -1...1 { for dx in -1...1 where (dx != 0 || dy != 0) {
                    if score[(y + dy) * bw + x + dx] > s { isMax = false }
                } }
                if isMax { cands.append((s, x0 + x, y0 + y)) }
            }
        }
        cands.sort { $0.0 > $1.0 }
        var out: [CGPoint] = []
        let md2 = minDist * minDist
        for (_, x, y) in cands {
            let fx = Float(x), fy = Float(y)
            if out.contains(where: { let dx = Float($0.x) - fx, dy = Float($0.y) - fy; return dx * dx + dy * dy < md2 }) { continue }
            out.append(CGPoint(x: x, y: y))
            if out.count >= maxCount { break }
        }
        return out
    }

    // MARK: - Pyramidal Lucas-Kanade

    /// Tracks `pts` from `prev` to `cur`. Returns the new position, or nil if the point was lost.
    static func lucasKanade(prev: [GrayImage], cur: [GrayImage], pts: [CGPoint],
                            halfWindow: Int = 7, iterations: Int = 10) -> [CGPoint?] {
        let levels = min(prev.count, cur.count)
        let n = (2 * halfWindow + 1) * (2 * halfWindow + 1)
        var ip = [Float](repeating: 0, count: n), ix = ip, iy = ip
        var result: [CGPoint?] = []
        result.reserveCapacity(pts.count)

        for pt in pts {
            var gx: Float = 0, gy: Float = 0      // guess carried down the pyramid (in level coords)
            var ok = true
            for L in stride(from: levels - 1, through: 0, by: -1) {
                let P = prev[L], C = cur[L]
                let scale = Float(1 << L)
                let px = Float(pt.x) / scale, py = Float(pt.y) / scale
                // prev window and its gradient
                var gxx: Float = 0, gxy: Float = 0, gyy: Float = 0
                var k = 0
                for dy in -halfWindow...halfWindow {
                    for dx in -halfWindow...halfWindow {
                        let x = px + Float(dx), y = py + Float(dy)
                        let v = P.sample(x, y)
                        let ddx = 0.5 * (P.sample(x + 1, y) - P.sample(x - 1, y))
                        let ddy = 0.5 * (P.sample(x, y + 1) - P.sample(x, y - 1))
                        ip[k] = v; ix[k] = ddx; iy[k] = ddy
                        gxx += ddx * ddx; gxy += ddx * ddy; gyy += ddy * ddy
                        k += 1
                    }
                }
                let det = gxx * gyy - gxy * gxy
                let minEig = 0.5 * (gxx + gyy) - ((0.5 * (gxx - gyy)) * (0.5 * (gxx - gyy)) + gxy * gxy).squareRoot()
                if det < 1e-12 || minEig / Float(n) < 1e-6 { ok = false; break }
                var vx: Float = 0, vy: Float = 0
                for _ in 0..<iterations {
                    var bx: Float = 0, by: Float = 0
                    k = 0
                    let ox = px + gx + vx, oy = py + gy + vy
                    for dy in -halfWindow...halfWindow {
                        for dx in -halfWindow...halfWindow {
                            let it = C.sample(ox + Float(dx), oy + Float(dy)) - ip[k]
                            bx += it * ix[k]; by += it * iy[k]
                            k += 1
                        }
                    }
                    // solve G * eta = -b
                    let ex = (-gyy * bx + gxy * by) / det
                    let ey = (gxy * bx - gxx * by) / det
                    if !ex.isFinite || !ey.isFinite || abs(vx + ex) > 64 || abs(vy + ey) > 64 { ok = false; break }
                    vx += ex; vy += ey
                    if ex * ex + ey * ey < 1e-4 { break }
                }
                if !ok { break }
                if L > 0 { gx = 2 * (gx + vx); gy = 2 * (gy + vy) } else { gx += vx; gy += vy }
            }
            let nx = Float(pt.x) + gx, ny = Float(pt.y) + gy
            if !ok || !nx.isFinite || !ny.isFinite || nx < 0 || ny < 0 || nx > Float(cur[0].w - 1) || ny > Float(cur[0].h - 1) {
                result.append(nil)
            } else {
                result.append(CGPoint(x: CGFloat(nx), y: CGFloat(ny)))
            }
        }
        return result
    }

    // MARK: - Similarity transform with RANSAC

    /// z' = c * z + t with complex c (rotation + scale) and t (translation).
    struct Similarity {
        var cr: Double, ci: Double, tx: Double, ty: Double
        func apply(_ p: CGPoint) -> CGPoint {
            let x = Double(p.x), y = Double(p.y)
            return CGPoint(x: cr * x - ci * y + tx, y: ci * x + cr * y + ty)
        }
        var scale: Double { (cr * cr + ci * ci).squareRoot() }
    }

    static func fitSimilarity(_ a: [CGPoint], _ b: [CGPoint]) -> Similarity? {
        guard a.count >= 2 else { return nil }
        let n = Double(a.count)
        let ax = a.map { Double($0.x) }.reduce(0, +) / n, ay = a.map { Double($0.y) }.reduce(0, +) / n
        let bx = b.map { Double($0.x) }.reduce(0, +) / n, by = b.map { Double($0.y) }.reduce(0, +) / n
        var nr = 0.0, ni = 0.0, d = 0.0
        for (p, q) in zip(a, b) {
            let ux = Double(p.x) - ax, uy = Double(p.y) - ay
            let vx = Double(q.x) - bx, vy = Double(q.y) - by
            // (v) * conj(u)
            nr += vx * ux + vy * uy
            ni += vy * ux - vx * uy
            d += ux * ux + uy * uy
        }
        guard d > 1e-9 else { return nil }
        let cr = nr / d, ci = ni / d
        return Similarity(cr: cr, ci: ci, tx: bx - (cr * ax - ci * ay), ty: by - (ci * ax + cr * ay))
    }

    static func ransacSimilarity(_ a: [CGPoint], _ b: [CGPoint], threshold: Double = 2.0,
                                 iterations: Int = 80) -> (Similarity, [Bool])? {
        let n = a.count
        guard n >= 4 else { return nil }
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rand(_ m: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(m))
        }
        var bestInliers: [Bool] = []
        var bestCount = 0
        let t2 = threshold * threshold
        for _ in 0..<iterations {
            let i = rand(n), j = rand(n)
            if i == j { continue }
            guard let m = fitSimilarity([a[i], a[j]], [b[i], b[j]]) else { continue }
            if m.scale < 0.5 || m.scale > 2 { continue }
            var inl = [Bool](repeating: false, count: n)
            var cnt = 0
            for k in 0..<n {
                let p = m.apply(a[k])
                let dx = Double(p.x - b[k].x), dy = Double(p.y - b[k].y)
                if dx * dx + dy * dy < t2 { inl[k] = true; cnt += 1 }
            }
            if cnt > bestCount { bestCount = cnt; bestInliers = inl }
        }
        guard bestCount >= max(4, n / 3) else { return nil }
        let ia = zip(a, bestInliers).filter { $0.1 }.map { $0.0 }
        let ib = zip(b, bestInliers).filter { $0.1 }.map { $0.0 }
        guard let m = fitSimilarity(ia, ib) else { return nil }
        return (m, bestInliers)
    }

    // MARK: - Homography with RANSAC

    /// A full perspective map (3x3, h[8] = 1). A card tilting toward or away from the camera changes
    /// perspective, which a similarity (turn + scale + shift) can't follow: the fake then slides off
    /// the card's far edge.
    struct Homography {
        var h: [Double]
        func apply(_ p: CGPoint) -> CGPoint {
            let x = Double(p.x), y = Double(p.y)
            let w = h[6] * x + h[7] * y + h[8]
            guard abs(w) > 1e-9 else { return CGPoint(x: CGFloat.nan, y: CGFloat.nan) }
            return CGPoint(x: (h[0] * x + h[1] * y + h[2]) / w, y: (h[3] * x + h[4] * y + h[5]) / w)
        }
    }

    static func solve(_ A: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var M = A, r = b
        for col in 0..<n {
            var piv = col
            for row in col..<n where abs(M[row][col]) > abs(M[piv][col]) { piv = row }
            guard abs(M[piv][col]) > 1e-12 else { return nil }
            M.swapAt(col, piv); r.swapAt(col, piv)
            for row in 0..<n where row != col {
                let f = M[row][col] / M[col][col]
                if f == 0 { continue }
                for j in col..<n { M[row][j] -= f * M[col][j] }
                r[row] -= f * r[col]
            }
        }
        return (0..<n).map { r[$0] / M[$0][$0] }
    }

    private static func mul3(_ a: [Double], _ b: [Double]) -> [Double] {
        var o = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { o[i * 3 + j] += a[i * 3 + k] * b[k * 3 + j] } } }
        return o
    }

    /// Least-squares homography taking a to b (4 or more points), with Hartley normalisation.
    static func fitHomography(_ a: [CGPoint], _ b: [CGPoint]) -> Homography? {
        let n = a.count
        guard n >= 4, b.count == n else { return nil }
        func frame(_ p: [CGPoint]) -> (Double, Double, Double) {
            let cx = p.map { Double($0.x) }.reduce(0, +) / Double(p.count)
            let cy = p.map { Double($0.y) }.reduce(0, +) / Double(p.count)
            let md = p.map { hypot(Double($0.x) - cx, Double($0.y) - cy) }.reduce(0, +) / Double(p.count)
            return (cx, cy, md > 1e-9 ? 2.0.squareRoot() / md : 1)
        }
        let (ax, ay, sa) = frame(a), (bx, by, sb) = frame(b)
        var M = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 8)
        var r = [Double](repeating: 0, count: 8)
        for k in 0..<n {
            let x = (Double(a[k].x) - ax) * sa, y = (Double(a[k].y) - ay) * sa
            let u = (Double(b[k].x) - bx) * sb, v = (Double(b[k].y) - by) * sb
            let r1: [Double] = [x, y, 1, 0, 0, 0, -u * x, -u * y]
            let r2: [Double] = [0, 0, 0, x, y, 1, -v * x, -v * y]
            for i in 0..<8 {
                for j in 0..<8 { M[i][j] += r1[i] * r1[j] + r2[i] * r2[j] }
                r[i] += r1[i] * u + r2[i] * v
            }
        }
        guard let s = solve(M, r) else { return nil }
        let hn = [s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7], 1.0]
        let ta = [sa, 0, -sa * ax, 0, sa, -sa * ay, 0, 0, 1]
        let tbInv = [1 / sb, 0, bx, 0, 1 / sb, by, 0, 0, 1]
        let h = mul3(tbInv, mul3(hn, ta))
        guard abs(h[8]) > 1e-12, h.allSatisfy({ $0.isFinite }) else { return nil }
        return Homography(h: h.map { $0 / h[8] })
    }

    static func ransacHomography(_ a: [CGPoint], _ b: [CGPoint], threshold: Double = 2.0,
                                 iterations: Int = 150) -> (Homography, [Bool])? {
        let n = a.count
        guard n >= 10 else { return nil }
        var seed: UInt64 = 0x2545F4914F6CDD1D
        func rand(_ m: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(m))
        }
        let t2 = threshold * threshold
        func inliers(_ m: Homography) -> ([Bool], Int) {
            var inl = [Bool](repeating: false, count: n)
            var cnt = 0
            for k in 0..<n {
                let p = m.apply(a[k])
                let dx = Double(p.x - b[k].x), dy = Double(p.y - b[k].y)
                if dx * dx + dy * dy < t2 { inl[k] = true; cnt += 1 }
            }
            return (inl, cnt)
        }
        var best: [Bool] = []
        var bestCount = 0
        for _ in 0..<iterations {
            var idx: [Int] = []
            while idx.count < 4 { let i = rand(n); if !idx.contains(i) { idx.append(i) } }
            guard let m = fitHomography(idx.map { a[$0] }, idx.map { b[$0] }) else { continue }
            let (inl, cnt) = inliers(m)
            if cnt > bestCount { bestCount = cnt; best = inl }
        }
        guard bestCount >= max(8, n / 2) else { return nil }
        let ia = zip(a, best).filter { $0.1 }.map { $0.0 }
        let ib = zip(b, best).filter { $0.1 }.map { $0.0 }
        guard let m = fitHomography(ia, ib) else { return nil }
        let (inl, _) = inliers(m)
        return (m, inl)
    }

    // MARK: - Edge snapping

    /// Moves each edge of `quad` onto the strongest straight edge nearby (robust to fingers covering
    /// parts of it), and rebuilds the corners from the four lines. Returns the refined quad and how
    /// many edges were snapped.
    ///
    /// Only an edge with the card's paper on its inner side counts: a line through the printing
    /// (the side of a column of pips), the edge of the palm or of a finger has ink or skin there,
    /// and snapping onto one of those is how one side of the fake used to slide in or out and stay
    /// there. `maxShift` (pixels): a side that would move further than this keeps its place (the
    /// tracker uses it so a side can be nudged onto the edge, never thrown onto another line).
    /// `fine`: only a small correction of an outline already lined up some other way: edges are only
    /// looked for close by, and `maxShift` holds even for a long straight line (a court card's
    /// printed frame, just inside its edge, is one; the side snapped onto it and the fake came out
    /// short, with the real card's edge and index showing).
    static func snapEdges(_ g: GrayImage, quad: [CGPoint], maxShift: Double? = nil, fine: Bool = false) -> ([CGPoint], Int) {
        let r = snapEdgesBySide(g, quad: quad, maxShift: maxShift, fine: fine)
        return (r.0, r.1)
    }

    /// `snapEdges`, also saying which sides (k: from corner k to k+1) were snapped.
    static func snapEdgesBySide(_ g: GrayImage, quad: [CGPoint], maxShift: Double? = nil, fine: Bool = false) -> ([CGPoint], Int, [Bool]) {
        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return (quad, 0, [false, false, false, false]) }
        let q = quad.map { (Double($0.x), Double($0.y)) }
        func len(_ a: (Double, Double), _ b: (Double, Double)) -> Double { hypot(b.0 - a.0, b.1 - a.1) }
        let size = max(len(q[0], q[1]), len(q[0], q[3]))
        guard size > 8, size < 1e4 else { return (quad, 0, [false, false, false, false]) }
        let rad = fine ? max(3.0, 0.025 * size) : max(4.0, 0.07 * size)
        let cx = q.map(\.0).reduce(0, +) / 4, cy = q.map(\.1).reduce(0, +) / 4
        // The paper's brightness: the bright majority of a band just inside the sides.
        var ring: [Float] = []
        for k in 0..<4 {
            let a = q[k], b = q[(k + 1) % 4]
            let L = len(a, b)
            guard L > 1 else { continue }
            var n = (-(b.1 - a.1) / L, (b.0 - a.0) / L)
            if n.0 * ((a.0 + b.0) / 2 - cx) + n.1 * ((a.1 + b.1) / 2 - cy) < 0 { n = (-n.0, -n.1) }
            for s in 0..<10 {
                let t = 0.15 + 0.7 * Double(s) / 9
                let x = a.0 + t * (b.0 - a.0) - 0.06 * size * n.0, y = a.1 + t * (b.1 - a.1) - 0.06 * size * n.1
                if g.contains(x, y) { ring.append(g.sample(Float(x), Float(y))) }
            }
        }
        ring.sort()
        let paper: Float = ring.count >= 12 ? ring[Int(Double(ring.count - 1) * 0.8)] : 0
        // (in a dim picture the check is skipped rather than throwing every edge away)
        let insideMin: Float = paper > 0.3 ? 0.8 * paper : -1
        // (how far in a soft edge may be checked: 1.2% of the card, well short of its printing)
        let deep = max(3.0, 0.012 * size)
        let samples = 28
        let steps = Int(2 * rad) + 1
        var seed: UInt64 = 12345
        func rand(_ m: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(m))
        }
        var lines: [((Double, Double), (Double, Double))] = []   // (point, unit direction)
        var snapped = 0
        var bySide = [false, false, false, false]
        let cosLimit = cos(12.0 * Double.pi / 180)
        for k in 0..<4 {
            let a = q[k], b = q[(k + 1) % 4]
            let L = len(a, b)
            guard L > 1 else { return (quad, 0, [false, false, false, false]) }
            var d = ((b.0 - a.0) / L, (b.1 - a.1) / L)
            let d0 = d
            var nrm = (-d.1, d.0)
            let mid = ((a.0 + b.0) / 2, (a.1 + b.1) / 2)
            if nrm.0 * (mid.0 - cx) + nrm.1 * (mid.1 - cy) < 0 { nrm = (-nrm.0, -nrm.1) }
            var pts: [(Double, Double)] = []
            var strengths: [Double] = []
            for s in 0..<samples {
                let t = 0.18 + 0.64 * Double(s) / Double(samples - 1)
                let px = a.0 + t * (b.0 - a.0), py = a.1 + t * (b.1 - a.1)
                // parts of the card outside the picture (card entering or leaving) tell us nothing
                guard g.contains(px - rad * abs(nrm.0), py - rad * abs(nrm.1)),
                      g.contains(px + rad * abs(nrm.0), py + rad * abs(nrm.1)) else { continue }
                var best = 0.0, bestOff = 0.0, bestI = 0
                var mags = [Double](repeating: 0, count: steps)
                let stepLen = 2 * rad / Double(steps - 1)
                for i in 0..<steps {
                    let off = -rad + stepLen * Double(i)
                    let x = px + off * nrm.0, y = py + off * nrm.1
                    let gp = g.sample(Float(x + nrm.0), Float(y + nrm.1))
                    let gm = g.sample(Float(x - nrm.0), Float(y - nrm.1))
                    let m = abs(Double(gp - gm)) * 0.5
                    mags[i] = m
                    guard m > best else { continue }
                    // paper on the inner side (3 px in), or it isn't the card's edge
                    // (or a little further in for a big card: held close it is out of focus, its edge
                    // a soft ramp, and 3 px in from the middle of the ramp isn't full paper yet; that
                    // pulled the edge inside the real one)
                    if insideMin > 0, g.sample(Float(x - 3 * nrm.0), Float(y - 3 * nrm.1)) < insideMin,
                       deep <= 3 || g.sample(Float(x - deep * nrm.0), Float(y - deep * nrm.1)) < insideMin { continue }
                    best = m; bestOff = off; bestI = i
                }
                // Sub-pixel: the top of a parabola through the strongest step and its neighbours
                // (the edge is rarely exactly on a sample; rounding to one shows as a jiggle).
                if bestI > 0, bestI < steps - 1 {
                    let a = mags[bestI - 1], b = mags[bestI], c = mags[bestI + 1]
                    let den = a - 2 * b + c
                    if den < -1e-9 { bestOff += max(-0.5, min(0.5, 0.5 * (a - c) / den)) * stepLen }
                }
                pts.append((px + bestOff * nrm.0, py + bestOff * nrm.1))
                strengths.append(best)
            }
            // keep the stronger samples
            guard strengths.count >= 8 else { lines.append((a, d)); continue }
            let sorted = strengths.sorted()
            let p30 = sorted[Int(Double(sorted.count - 1) * 0.3)]
            let minStrength = max(p30, 6.0 / 255.0)
            let cand = zip(pts, strengths).filter { $0.1 >= minStrength }.map { $0.0 }
            guard cand.count >= 8 else { lines.append((a, d)); continue }
            var bestInl: [Bool] = []
            var bestCount = 0
            for _ in 0..<40 {
                let i = rand(cand.count), j = rand(cand.count)
                if i == j { continue }
                var u = (cand[j].0 - cand[i].0, cand[j].1 - cand[i].1)
                let nu = hypot(u.0, u.1)
                if nu < 1e-3 { continue }
                u = (u.0 / nu, u.1 / nu)
                if abs(u.0 * d.0 + u.1 * d.1) < cosLimit { continue }
                let nn = (-u.1, u.0)
                var inl = [Bool](repeating: false, count: cand.count)
                var cnt = 0
                for (m, p) in cand.enumerated() {
                    let dist = abs((p.0 - cand[i].0) * nn.0 + (p.1 - cand[i].1) * nn.1)
                    if dist < 1.5 { inl[m] = true; cnt += 1 }
                }
                if cnt > bestCount { bestCount = cnt; bestInl = inl }
            }
            guard bestCount >= Int(0.45 * Double(samples)) else { lines.append((a, d)); continue }
            let inPts = zip(cand, bestInl).filter { $0.1 }.map { $0.0 }
            let mx = inPts.map(\.0).reduce(0, +) / Double(inPts.count)
            let my = inPts.map(\.1).reduce(0, +) / Double(inPts.count)
            var sxx = 0.0, sxy = 0.0, syy = 0.0
            for p in inPts { let dx = p.0 - mx, dy = p.1 - my; sxx += dx * dx; sxy += dx * dy; syy += dy * dy }
            // principal direction of the 2x2 covariance
            let theta = 0.5 * atan2(2 * sxy, sxx - syy)
            var u = (cos(theta), sin(theta))
            if u.0 * d.0 + u.1 * d.1 < 0 { u = (-u.0, -u.1) }
            // too far from where the side was: keep it there (see maxShift), unless most of the side
            // lines up on this edge (then it is the card's edge and the side had slipped)
            if let ms = maxShift, fine || bestCount < Int(0.65 * Double(samples)) {
                let nn = (-u.1, u.0)
                let da = abs((a.0 - mx) * nn.0 + (a.1 - my) * nn.1), db = abs((b.0 - mx) * nn.0 + (b.1 - my) * nn.1)
                if max(da, db) > ms { lines.append((a, d0)); continue }
            }
            d = u
            lines.append(((mx, my), d))
            snapped += 1
            bySide[k] = true
        }
        guard snapped > 0 else { return (quad, 0, bySide) }
        var out: [CGPoint] = []
        for k in 0..<4 {
            let l1 = lines[(k + 3) % 4], l2 = lines[k]
            // p + t r = q + s s'
            let r = l1.1, s = l2.1
            let det = r.0 * (-s.1) - (-s.0) * r.1
            if abs(det) < 1e-6 { return (quad, 0, [false, false, false, false]) }
            let dx = l2.0.0 - l1.0.0, dy = l2.0.1 - l1.0.1
            let t = (dx * (-s.1) - (-s.0) * dy) / det
            let p = CGPoint(x: l1.0.0 + t * r.0, y: l1.0.1 + t * r.1)
            if hypot(Double(p.x) - q[k].0, Double(p.y) - q[k].1) > rad * 1.5 { return (quad, 0, [false, false, false, false]) }
            out.append(p)
        }
        return (out, snapped, bySide)
    }

    /// Side k of `quad` (from corner k to k+1) moved outward onto the card's edge: the straight edge
    /// beyond it, within `reach` pixels, that most of the side finds walking out over the card's
    /// paper. For a side stuck on the paper inside the card (paper on both sides of it, the real edge
    /// a little further out, too far for the usual small corrections): it stayed there, and the real
    /// card showed along it like a cut-out. The two neighbouring sides keep their lines. nil when no
    /// such edge is found along most of the side.
    /// `throughGap`: walk on over printing (a corner index, a pip) to where the paper ends for good,
    /// with nothing paper-bright for this many pixels after it (for a side found on a line printed
    /// inside the card, with the corner index between it and the real edge).
    static func pushSideOut(_ g: GrayImage, quad: [CGPoint], side k: Int, reach: Double, throughGap: Double? = nil) -> [CGPoint]? {
        guard quad.count == 4, reach > 3,
              quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return nil }
        let q = quad.map { (Double($0.x), Double($0.y)) }
        let cx = q.map(\.0).reduce(0, +) / 4, cy = q.map(\.1).reduce(0, +) / 4
        let a = q[k], b = q[(k + 1) % 4]
        let L = hypot(b.0 - a.0, b.1 - a.1)
        guard L > 8 else { return nil }
        let d = ((b.0 - a.0) / L, (b.1 - a.1) / L)
        var nrm = (-d.1, d.0)
        let mid = ((a.0 + b.0) / 2, (a.1 + b.1) / 2)
        if nrm.0 * (mid.0 - cx) + nrm.1 * (mid.1 - cy) < 0 { nrm = (-nrm.0, -nrm.1) }    // pointing out
        // the paper's brightness just inside the side
        var inner: [Float] = []
        for s in 0..<16 {
            let t = 0.15 + 0.7 * Double(s) / 15
            let x = a.0 + t * (b.0 - a.0) - 4 * nrm.0, y = a.1 + t * (b.1 - a.1) - 4 * nrm.1
            if g.contains(x, y) { inner.append(g.sample(Float(x), Float(y))) }
        }
        guard inner.count >= 8 else { return nil }
        inner.sort()
        let paper = inner[Int(Double(inner.count - 1) * 0.7)]
        guard paper > 0.3 else { return nil }
        let paperMin = 0.8 * paper
        let samples = 24
        var pts: [(Double, Double)] = []
        for s in 0..<samples {
            let t = 0.15 + 0.7 * Double(s) / Double(samples - 1)
            let px = a.0 + t * (b.0 - a.0), py = a.1 + t * (b.1 - a.1)
            if let gap = throughGap {
                // walk out over the paper and any printing on it to where the paper ends for good
                var lastPaper = -1.0
                var ended = false
                var off = 1.0
                while off <= reach + gap {
                    let x = px + off * nrm.0, y = py + off * nrm.1
                    guard g.contains(x, y) else { break }
                    if g.sample(Float(x), Float(y)) >= paperMin {
                        lastPaper = off
                    } else if lastPaper > 0, off - lastPaper > gap {
                        ended = true
                        break
                    }
                    off += 1
                }
                if ended, lastPaper > 2, lastPaper <= reach { pts.append((px + (lastPaper + 0.5) * nrm.0, py + (lastPaper + 0.5) * nrm.1)) }
                continue
            }
            // walk out over the paper; the strongest step before the paper ends is the card's edge
            var best = 0.0, bestOff = -1.0
            var off = 1.0
            while off <= reach {
                let x = px + off * nrm.0, y = py + off * nrm.1
                guard g.contains(x - 2 * nrm.0, y - 2 * nrm.1), g.contains(x + 2 * nrm.0, y + 2 * nrm.1) else { break }
                let inside = g.sample(Float(x - 2 * nrm.0), Float(y - 2 * nrm.1))
                if inside < paperMin { break }
                let step = Double(abs(inside - g.sample(Float(x + 2 * nrm.0), Float(y + 2 * nrm.1))))
                if step > best { best = step; bestOff = off }
                off += 1
            }
            if best >= 6.0 / 255.0, bestOff > 2 { pts.append((px + bestOff * nrm.0, py + bestOff * nrm.1)) }
        }
        guard pts.count >= samples / 2 else { return nil }
        // a straight line through most of them, close to the side's direction
        var seed: UInt64 = 98765
        func rand(_ m: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(m))
        }
        let cosLimit = cos(10.0 * Double.pi / 180)
        var bestInl: [Bool] = []
        var bestCount = 0
        for _ in 0..<40 {
            let i = rand(pts.count), j = rand(pts.count)
            if i == j { continue }
            var u = (pts[j].0 - pts[i].0, pts[j].1 - pts[i].1)
            let nu = hypot(u.0, u.1)
            if nu < 1e-3 { continue }
            u = (u.0 / nu, u.1 / nu)
            if abs(u.0 * d.0 + u.1 * d.1) < cosLimit { continue }
            let nn = (-u.1, u.0)
            var inl = [Bool](repeating: false, count: pts.count)
            var cnt = 0
            for (m, p) in pts.enumerated() where abs((p.0 - pts[i].0) * nn.0 + (p.1 - pts[i].1) * nn.1) < 1.5 {
                inl[m] = true
                cnt += 1
            }
            if cnt > bestCount { bestCount = cnt; bestInl = inl }
        }
        guard bestCount >= Int(0.45 * Double(samples)) else { return nil }
        let inPts = zip(pts, bestInl).filter { $0.1 }.map { $0.0 }
        let mx = inPts.map(\.0).reduce(0, +) / Double(inPts.count)
        let my = inPts.map(\.1).reduce(0, +) / Double(inPts.count)
        var sxx = 0.0, sxy = 0.0, syy = 0.0
        for p in inPts { let dx = p.0 - mx, dy = p.1 - my; sxx += dx * dx; sxy += dx * dy; syy += dy * dy }
        let theta = 0.5 * atan2(2 * sxy, sxx - syy)
        var u = (cos(theta), sin(theta))
        if u.0 * d.0 + u.1 * d.1 < 0 { u = (-u.0, -u.1) }
        // the new corners: where the neighbouring sides' lines meet the new one
        func meet(_ p: (Double, Double), _ r: (Double, Double)) -> CGPoint? {
            let det = r.0 * (-u.1) - (-u.0) * r.1
            guard abs(det) > 1e-6 else { return nil }
            let t = ((mx - p.0) * (-u.1) - (-u.0) * (my - p.1)) / det
            return CGPoint(x: p.0 + t * r.0, y: p.1 + t * r.1)
        }
        let prev = q[(k + 3) % 4], next = q[(k + 2) % 4]
        let rPrev = (a.0 - prev.0, a.1 - prev.1), rNext = (b.0 - next.0, b.1 - next.1)
        guard let na = meet(prev, rPrev), let nb = meet(next, rNext) else { return nil }
        var out = quad
        out[k] = na
        out[(k + 1) % 4] = nb
        // (outward only, and not further than asked)
        let movedA = (Double(na.x) - a.0) * nrm.0 + (Double(na.y) - a.1) * nrm.1
        let movedB = (Double(nb.x) - b.0) * nrm.0 + (Double(nb.y) - b.1) * nrm.1
        guard movedA > 0, movedB > 0, max(movedA, movedB) <= reach * 1.3 else { return nil }
        return out
    }

    /// Twice the signed area of the outline; above 0 for corners going round clockwise on screen
    /// (y down), the way every outline is labelled (top left, top right, bottom right, bottom left).
    static func signedArea2(_ q: [CGPoint]) -> CGFloat {
        guard q.count == 4 else { return 0 }
        var a: CGFloat = 0
        for k in 0..<4 { let p = q[k], n = q[(k + 1) % 4]; a += p.x * n.y - n.x * p.y }
        return a
    }

    // MARK: - How much does this quad look like a playing card?

    /// The card's real width/height ratio (short over long) undoing perspective, for a camera with
    /// focal length `f` (pixels) and the principal point at the image centre. A card tilted away
    /// from the camera looks squashed in the picture but still comes out near 63/88 = 0.716 here.
    static func trueAspect(_ quad: [CGPoint], f: Double, cx: Double, cy: Double) -> Double {
        let r = trueWidthOverHeight(quad, f: f, cx: cx, cy: cy)
        return min(r, 1 / max(r, 1e-6))
    }

    /// The real length of the tl-tr side over the real length of the tl-bl side, undoing perspective.
    /// Below 1 means the quad is labelled with the short sides on top and bottom (upright card).
    static func trueWidthOverHeight(_ quad: [CGPoint], f: Double, cx: Double, cy: Double) -> Double {
        // Zhang & He (whiteboard scanning): rectangle aspect from its four imaged corners.
        func v(_ p: CGPoint) -> (Double, Double, Double) { (Double(p.x) - cx, Double(p.y) - cy, 1) }
        func cross(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> (Double, Double, Double) {
            (a.1 * b.2 - a.2 * b.1, a.2 * b.0 - a.0 * b.2, a.0 * b.1 - a.1 * b.0)
        }
        func dot(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double { a.0 * b.0 + a.1 * b.1 + a.2 * b.2 }
        let m1 = v(quad[0]), m2 = v(quad[1]), m4 = v(quad[2]), m3 = v(quad[3])   // tl, tr, br, bl
        let c14 = cross(m1, m4)
        let d2 = dot(cross(m2, m4), m3), d3 = dot(cross(m3, m4), m2)
        func simple() -> Double {
            let w = (hypot(Double(quad[1].x - quad[0].x), Double(quad[1].y - quad[0].y)) + hypot(Double(quad[2].x - quad[3].x), Double(quad[2].y - quad[3].y))) / 2
            let h = (hypot(Double(quad[3].x - quad[0].x), Double(quad[3].y - quad[0].y)) + hypot(Double(quad[2].x - quad[1].x), Double(quad[2].y - quad[1].y))) / 2
            return w / max(h, 1e-6)
        }
        guard abs(d2) > 1e-9, abs(d3) > 1e-9 else { return simple() }
        let k2 = dot(c14, m3) / d2, k3 = dot(c14, m2) / d3
        let n2 = (k2 * m2.0 - m1.0, k2 * m2.1 - m1.1, k2 * m2.2 - m1.2)
        let n3 = (k3 * m3.0 - m1.0, k3 * m3.1 - m1.1, k3 * m3.2 - m1.2)
        let f2 = f * f
        let a = n2.0 * n2.0 + n2.1 * n2.1 + f2 * n2.2 * n2.2
        let b = n3.0 * n3.0 + n3.1 * n3.1 + f2 * n3.2 * n3.2
        guard a > 0, b > 0, a.isFinite, b.isFinite else { return simple() }
        let r = (a / b).squareRoot()
        return r.isFinite && r > 0 ? r : simple()
    }

    /// For each side: does plain paper carry on straight across it, with no edge? That happens when
    /// the quad is drawn inside a card (round a few pips, or half the card) instead of around it.
    /// Returns the number of such sides.
    static func paperContinuesSides(_ g: GrayImage, quad: [CGPoint]) -> Int {
        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return 0 }
        let sides = (0..<4).map { k in Double(hypot(quad[(k + 1) % 4].x - quad[k].x, quad[(k + 1) % 4].y - quad[k].y)) }
        let size = sides.max() ?? 0
        guard size > 16 else { return 0 }
        let cx = Double(quad.map(\.x).reduce(0, +) / 4), cy = Double(quad.map(\.y).reduce(0, +) / 4)
        let reachIn = 0.03 * size, reachOut = 0.06 * size
        var count = 0
        for k in 0..<4 {
            let a = quad[k], b = quad[(k + 1) % 4]
            let L = sides[k]
            guard L > 4 else { continue }
            let d = (Double(b.x - a.x) / L, Double(b.y - a.y) / L)
            var n = (-d.1, d.0)
            let mx = Double(a.x + b.x) / 2 - cx, my = Double(a.y + b.y) / 2 - cy
            if n.0 * mx + n.1 * my < 0 { n = (-n.0, -n.1) }
            var cont = 0, seen = 0
            for s in 0..<16 {
                let t = 0.15 + 0.7 * Double(s) / 15
                let px = Double(a.x) + t * Double(b.x - a.x), py = Double(a.y) + t * Double(b.y - a.y)
                guard g.contains(px - reachIn * n.0, py - reachIn * n.1), g.contains(px + reachOut * n.0, py + reachOut * n.1) else { continue }
                seen += 1
                // walk across the side one pixel at a time: bright all the way and no step anywhere
                var o = -reachIn
                var prev = g.sample(Float(px + o * n.0), Float(py + o * n.1))
                let first = prev
                var lo = prev, hi = prev
                var smooth = true
                while o < reachOut {
                    o += 1
                    let v = g.sample(Float(px + o * n.0), Float(py + o * n.1))
                    if abs(v - prev) > 0.035 { smooth = false; break }
                    lo = min(lo, v); hi = max(hi, v)
                    prev = v
                }
                if smooth && first > 0.3 && hi - lo < 0.07 { cont += 1 }
            }
            if seen >= 6 && Double(cont) / Double(seen) >= 0.6 { count += 1 }
        }
        return count
    }

    /// The camera's focal length as a fraction of the picture's short side. The app sets it from
    /// the camera's real field of view; 0.75 (about 70 degrees across the short side) otherwise.
    /// (a wrong value makes a strongly tilted card look the wrong shape once perspective is undone,
    /// so it scores as "not a card" and the fake drops off it)
    static var focalFraction = 0.75

    /// Focal length for the gray image.
    static func focalGuess(_ g: GrayImage) -> Double { focalFraction * Double(min(g.w, g.h)) }

    /// For each edge, the fraction of points along it where the image really has an edge
    /// (a brightness step across it, either way round: the background can be brighter or darker
    /// than the card). -1 for an edge that is mostly outside the picture (unknown).
    static func edgeSupport(_ g: GrayImage, quad: [CGPoint]) -> [Double] {
        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return [0, 0, 0, 0] }
        let cx = quad.map(\.x).reduce(0, +) / 4, cy = quad.map(\.y).reduce(0, +) / 4
        var out: [Double] = []
        for k in 0..<4 {
            let a = quad[k], b = quad[(k + 1) % 4]
            let L = Double(hypot(b.x - a.x, b.y - a.y))
            guard L > 4 else { out.append(0); continue }
            let d = (Double(b.x - a.x) / L, Double(b.y - a.y) / L)
            var n = (-d.1, d.0)
            let mx = Double(a.x + b.x) / 2 - Double(cx), my = Double(a.y + b.y) / 2 - Double(cy)
            if n.0 * mx + n.1 * my < 0 { n = (-n.0, -n.1) }      // outward
            var hits = 0, seen = 0
            for s in 0..<20 {
                let t = 0.12 + 0.76 * Double(s) / 19
                let px = Double(a.x) + t * Double(b.x - a.x), py = Double(a.y) + t * Double(b.y - a.y)
                guard g.contains(px - 4 * abs(n.0), py - 4 * abs(n.1)), g.contains(px + 4 * abs(n.0), py + 4 * abs(n.1)) else { continue }
                seen += 1
                var best: Float = 0
                for o in [-1.5, -0.75, 0, 0.75, 1.5] {
                    let qx = px + o * n.0, qy = py + o * n.1
                    let inside = g.sample(Float(qx - 2 * n.0), Float(qy - 2 * n.1))
                    let outside = g.sample(Float(qx + 2 * n.0), Float(qy + 2 * n.1))
                    best = max(best, abs(inside - outside))
                }
                if best > 0.012 { hits += 1 }
            }
            out.append(seen < 6 ? -1 : Double(hits) / Double(seen))
        }
        return out
    }

    /// 0...1. High when the edges are real edges, the band just inside the edges is even
    /// (the white border), and the shape is card-like once perspective is undone. Parts of the card
    /// outside the picture are ignored, so a card that is only partly in view still scores well.
    /// Used to choose between detections and to notice when the tracker has latched onto something
    /// else (a card-plus-fingers blob, half a card, a patch of palm, a window).
    /// `tracking`: the outline being followed (not a candidate being judged): its border is judged
    /// even against its own neighbours along each side (Tuning.evenLocalTrack).
    static func cardScore(_ g: GrayImage, quad: [CGPoint], tracking: Bool = false) -> Double {
        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return 0 }
        let sides = (0..<4).map { k -> Double in
            let a = quad[k], b = quad[(k + 1) % 4]
            return Double(hypot(b.x - a.x, b.y - a.y))
        }
        let size = sides.max()!
        guard size > 16, sides.min()! > 8 else { return 0 }
        let cx = quad.map(\.x).reduce(0, +) / 4, cy = quad.map(\.y).reduce(0, +) / 4
        var ring: [Float] = []
        var sideRings: [[Float]] = []
        var evenCount = 0
        for k in 0..<4 {
            let a = quad[k], b = quad[(k + 1) % 4]
            let L = sides[k]
            let d = (Double(b.x - a.x) / L, Double(b.y - a.y) / L)
            var n = (-d.1, d.0)
            let mx = Double(a.x + b.x) / 2 - Double(cx), my = Double(a.y + b.y) / 2 - Double(cy)
            if n.0 * mx + n.1 * my < 0 { n = (-n.0, -n.1) }
            // (seen at a steep angle the card is narrow one way: 4% of its longest side in from a side
            // can land on the printing there. The border is a fixed share of the card across that side.)
            var inset = 0.04 * size
            if Tuning.evenInset {
                let across = (sides[(k + 1) % 4] + sides[(k + 3) % 4]) / 2
                inset = min(inset, 0.05 * across)
            }
            var side: [Float] = []
            for s in 0..<20 {
                let t = 0.12 + 0.76 * Double(s) / 19
                let px = Double(a.x) + t * Double(b.x - a.x) - inset * n.0, py = Double(a.y) + t * Double(b.y - a.y) - inset * n.1
                guard g.contains(px, py) else { continue }
                side.append(g.sample(Float(px), Float(py)))
            }
            ring += side
            sideRings.append(side)
        }
        guard ring.count >= 20 else { return 0 }
        let localEven = tracking ? Tuning.evenLocalTrack : Tuning.evenLocalDetect
        if localEven {
            // even along each side compared with its own neighbours, so light changing across the
            // card (a lamp to one side, a shadow over part of it) doesn't count against it; but each
            // side still has to be about as bright as the rest (not one side on something dark)
            let all = ring.sorted()
            let gm = all[all.count / 2]
            for side in sideRings where side.count >= 5 {
                let sm = side.sorted()[side.count / 2]
                guard sm > 0.35 * gm, sm < 1.7 * gm else { continue }
                for i in side.indices {
                    let w = side[max(0, i - 3)...min(side.count - 1, i + 3)].sorted()
                    let m = w[w.count / 2]
                    if abs(side[i] - m) < 0.07 * max(m, 0.3) { evenCount += 1 }
                }
            }
        }
        let support = edgeSupport(g, quad: quad).filter { $0 >= 0 }
        guard support.count >= 2 else { return 0 }
        // Every visible side of a real card is an edge somewhere along it, even with fingers on it;
        // a side with almost no edge (half a card, a box drawn through the middle) is penalised.
        let edgeScore = support.reduce(0, +) / Double(support.count) * min(1, support.min()! / 0.5)
        let sorted = ring.sorted()
        let med = sorted[sorted.count / 2]
        let even = localEven ? Double(evenCount) / Double(ring.count)
            : Double(ring.filter { abs($0 - med) < 0.06 }.count) / Double(ring.count)
        let r = trueAspect(quad, f: focalGuess(g), cx: Double(g.w) / 2, cy: Double(g.h) / 2)
        let aspect = exp(-pow((r - 0.716) / 0.15, 2))
        return edgeScore * even * aspect
    }

    /// A card coming into (or going out of) view is cut off by the edge of the picture. If one side
    /// of `quad` lies along the picture's border, returns the full card: the cut-off sides extended
    /// to a playing card's proportions (either way round, the scorer picks). Gray coordinates.
    static func completeTruncated(_ quad: [CGPoint], w: Int, h: Int) -> [[CGPoint]] {
        guard quad.count == 4 else { return [] }
        // A side within this of the picture edge may be cut off. (generous: a box found round the
        // printing of a card coming in stops short of the edge of the picture, where the card itself
        // carries on; a completion that is wrong scores lower than the card as it is)
        let tol = max(4, 0.12 * CGFloat(min(w, h)))
        func onBorder(_ p: CGPoint) -> Int? {
            if p.x <= tol { return 0 }
            if p.x >= CGFloat(w - 1) - tol { return 1 }
            if p.y <= tol { return 2 }
            if p.y >= CGFloat(h - 1) - tol { return 3 }
            return nil
        }
        var out: [[CGPoint]] = []
        for k in 0..<4 {
            let p0 = quad[k], p1 = quad[(k + 1) % 4]
            guard let b0 = onBorder(p0), let b1 = onBorder(p1), b0 == b1 else { continue }
            let A = quad[(k + 3) % 4], B = quad[(k + 2) % 4]    // the far side, fully visible
            let L = hypot(B.x - A.x, B.y - A.y)
            let la = hypot(p0.x - A.x, p0.y - A.y), lb = hypot(p1.x - B.x, p1.y - B.y)
            guard L > 8, la > 2, lb > 2 else { continue }
            let da = CGVector(dx: (p0.x - A.x) / la, dy: (p0.y - A.y) / la)
            let db = CGVector(dx: (p1.x - B.x) / lb, dy: (p1.y - B.y) / lb)
            let visible = max(la, lb)
            // (a little shorter than what is seen is allowed too: the card's far edge can be just out
            // of view, and perspective makes the proportions approximate; ruling that one out left only
            // the other way round, twice as long)
            for full in [L / 0.716, L * 0.716] where full > visible * 0.92 {
                // (never short of what is seen: the card carries on out of the picture)
                let len = max(full, visible * 1.01)
                var q = quad
                q[k] = CGPoint(x: A.x + da.dx * len, y: A.y + da.dy * len)
                q[(k + 1) % 4] = CGPoint(x: B.x + db.dx * len, y: B.y + db.dy * len)
                out.append(q)
            }
        }
        return out
    }

    /// Bigger versions of `quad` for each side with no real edge under it: the shape doubled
    /// across that side (the detector sometimes finds half the card, split by the middle pip).
    static func extendAcrossWeakSides(_ g: GrayImage, quad: [CGPoint]) -> [[CGPoint]] {
        let support = edgeSupport(g, quad: quad)
        func doubled(_ quad: [CGPoint], _ k: Int) -> [CGPoint] {
            var q = quad
            let a = k, b = (k + 1) % 4, oa = (k + 3) % 4, ob = (k + 2) % 4
            q[a] = CGPoint(x: 2 * quad[a].x - quad[oa].x, y: 2 * quad[a].y - quad[oa].y)
            q[b] = CGPoint(x: 2 * quad[b].x - quad[ob].x, y: 2 * quad[b].y - quad[ob].y)
            return q
        }
        func weak(_ k: Int) -> Bool { support[k] >= 0 && support[k] < 0.5 }
        var out: [[CGPoint]] = []
        for k in 0..<4 where weak(k) { out.append(doubled(quad, k)) }
        // a corner of the card (two neighbouring sides with no edge): doubled both ways
        for k in 0..<4 where weak(k) && weak((k + 1) % 4) { out.append(doubled(doubled(quad, k), (k + 1) % 4)) }
        return out
    }

    // MARK: - A box printed on the card

    /// How many sides of `quad` are a line printed on a card rather than the card's edge: a dark
    /// stripe right on the side with the card's white paper just outside it (the frame round a
    /// court card's picture; a card's own edge has the background outside, and no dark line on it
    /// even against a white wall). Sides out of the picture don't count. Gray coordinates.
    static func printedLineSides(_ g: GrayImage, quad: [CGPoint]) -> Int {
        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return 0 }
        var sides: [Double] = []
        for k in 0..<4 { sides.append(Double(hypot(quad[(k + 1) % 4].x - quad[k].x, quad[(k + 1) % 4].y - quad[k].y))) }
        let size = sides.max() ?? 0
        guard size > 24, size < 1e4 else { return 0 }
        let cx = Double(quad.map(\.x).reduce(0, +)) / 4, cy = Double(quad.map(\.y).reduce(0, +)) / 4
        let near = max(2.0, 0.03 * size), far = max(4.0, 0.045 * size)
        // the paper's brightness: the bright end of what is just outside the sides
        var outs: [Float] = []
        var normals: [(Double, Double)] = []
        for k in 0..<4 {
            let a = quad[k], b = quad[(k + 1) % 4]
            let L = max(1e-6, sides[k])
            var n = (-Double(b.y - a.y) / L, Double(b.x - a.x) / L)
            let mx = Double(a.x + b.x) / 2 - cx, my = Double(a.y + b.y) / 2 - cy
            if n.0 * mx + n.1 * my < 0 { n = (-n.0, -n.1) }
            normals.append(n)
            for s in 0..<8 {
                let t = 0.2 + 0.6 * Double(s) / 7
                let x = Double(a.x) + t * Double(b.x - a.x) + far * n.0, y = Double(a.y) + t * Double(b.y - a.y) + far * n.1
                if g.contains(x, y) { outs.append(g.sample(Float(x), Float(y))) }
            }
        }
        guard outs.count >= 8 else { return 0 }
        outs.sort()
        let paper = outs[Int(Double(outs.count - 1) * 0.8)]
        guard paper > 0.3 else { return 0 }
        var count = 0
        for k in 0..<4 {
            let a = quad[k], b = quad[(k + 1) % 4]
            guard sides[k] > 8 else { continue }
            let n = normals[k]
            var seen = 0, lines = 0
            for s in 0..<12 {
                let t = 0.2 + 0.6 * Double(s) / 11
                let px = Double(a.x) + t * Double(b.x - a.x), py = Double(a.y) + t * Double(b.y - a.y)
                guard g.contains(px - near * n.0, py - near * n.1), g.contains(px + far * n.0, py + far * n.1) else { continue }
                seen += 1
                var lo: Float = 1
                var o = -near
                while o <= near {
                    lo = min(lo, g.sample(Float(px + o * n.0), Float(py + o * n.1)))
                    o += 1
                }
                let outside = g.sample(Float(px + far * n.0), Float(py + far * n.1))
                // (a printed line is nearly black; blurred by a fast move it is still well under this)
                if lo < 0.6 * paper && outside > 0.85 * paper { lines += 1 }
            }
            if seen >= 6 && 2 * lines >= seen { count += 1 }
        }
        return count
    }

    /// The card round a box printed on it (the frame round a court card's picture sits about a
    /// fifth of its width in from the card's sides and about a seventh of its height in from the
    /// ends): the box grown by `across` of its width on each side and `along` of its height at each
    /// end, in perspective. The sides are then snapped onto the card's real edges.
    static func cardRoundPrintedBox(_ quad: [CGPoint], across: CGFloat, along: CGFloat) -> [CGPoint]? {
        guard quad.count == 4 else { return nil }
        let s01 = hypot(quad[1].x - quad[0].x, quad[1].y - quad[0].y) + hypot(quad[2].x - quad[3].x, quad[2].y - quad[3].y)
        let s03 = hypot(quad[3].x - quad[0].x, quad[3].y - quad[0].y) + hypot(quad[2].x - quad[1].x, quad[2].y - quad[1].y)
        // u runs along quad[0] -> quad[1]; the short side gets `across`
        let gu = s01 <= s03 ? across : along, gv = s01 <= s03 ? along : across
        let unit = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        guard let H = fitHomography(unit, quad) else { return nil }
        let grown = [CGPoint(x: -gu, y: -gv), CGPoint(x: 1 + gu, y: -gv), CGPoint(x: 1 + gu, y: 1 + gv), CGPoint(x: -gu, y: 1 + gv)].map { H.apply($0) }
        guard grown.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1e5 && abs($0.y) < 1e5 }) else { return nil }
        return grown
    }

    // MARK: - Geometry helpers

    static func shrunk(_ q: [CGPoint], _ f: CGFloat) -> [CGPoint] {
        let cx = q.map(\.x).reduce(0, +) / 4, cy = q.map(\.y).reduce(0, +) / 4
        return q.map { CGPoint(x: cx + ($0.x - cx) * (1 - f), y: cy + ($0.y - cy) * (1 - f)) }
    }

    /// Point inside a convex quad (either winding).
    static func inside(_ q: [CGPoint], _ p: CGPoint) -> Bool {
        var sign: CGFloat = 0
        for k in 0..<4 {
            let a = q[k], b = q[(k + 1) % 4]
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            if cross != 0 {
                if sign == 0 { sign = cross } else if (cross > 0) != (sign > 0) { return false }
            }
        }
        return true
    }
}

extension PlanarTracker {
    /// Recover a long edge stuck on the index. The two short edges give the 3D
    /// width direction. The opposite edge fixes depth up to scale by orthogonality.
    /// Only accept a wider outline when the image supports the predicted line.
    static func repairLongEdge(_ g: GrayImage, _ q: [CGPoint]) -> [CGPoint]? {
        guard q.count == 4, q.allSatisfy({ g.contains($0.x, $0.y) }) else { return nil }
        let f = focalGuess(g), cx = Double(g.w) / 2, cy = Double(g.h) / 2
        let ratio = trueWidthOverHeight(q, f: f, cx: cx, cy: cy)
        guard ratio > 0.54, ratio < 0.88 else { return nil }
        let support = edgeSupport(g, quad: q)
        let weak = support[1] < support[3] ? 1 : 3
        guard support[weak] >= 0, support[weak] < 0.91,
              support[(weak + 2) % 4] >= 0.55 else { return nil }
        typealias V = SIMD3<Double>
        func ray(_ i: Int) -> V {
            let p = q[(weak + i) % 4]
            return V((p.x - cx) / f, (p.y - cy) / f, 1)
        }
        func cross(_ a: V, _ b: V) -> V {
            V(a.y*b.z - a.z*b.y, a.z*b.x - a.x*b.z, a.x*b.y - a.y*b.x)
        }
        func dot(_ a: V, _ b: V) -> Double { a.x*b.x + a.y*b.y + a.z*b.z }
        let a = ray(1), b = ray(2), c = ray(3), d = ray(0)
        let axis = cross(cross(b, a), cross(c, d))
        let denominator = dot(c, axis)
        guard abs(denominator) > 1e-7 else { return nil }
        let depth = dot(b, axis) / denominator
        guard depth > 0.4, depth < 2.5 else { return nil }
        let height = b - depth * c
        let scale = (63.0 / 88.0) * sqrt(dot(height, height) / dot(axis, axis))
        let offset = axis * (dot(a - b, axis) > 0 ? scale : -scale)
        var candidate = q
        var expansion = 0.0
        var tip = weak
        for (j, v) in [(1, b + offset), (0, depth * c + offset)] {
            guard v.z > 0.1 else { return nil }
            let p = CGPoint(x: cx + f * v.x / v.z, y: cy + f * v.y / v.z)
            guard g.contains(p.x, p.y) else { return nil }
            let i = (weak + j) % 4
            let opposite = q[(weak + (j == 1 ? 2 : 3)) % 4]
            let length = hypot(q[i].x - opposite.x, q[i].y - opposite.y)
            guard length > 40 else { return nil }
            let change = hypot(p.x - opposite.x, p.y - opposite.y) / length - 1
            guard change > -0.075, change < 0.20 else { return nil }
            if change > expansion { expansion = change; tip = i }
            candidate[i] = p
        }
        guard expansion > 0.025 else { return nil }
        // A fingertip often hides the middle. Compare only the end which would expand.
        let other = tip == weak ? weak + 1 : weak
        func lineHits(_ points: [CGPoint]) -> Int {
            let p = points[tip], b = points[other % 4]
            let dx = b.x - p.x, dy = b.y - p.y, length = hypot(dx, dy)
            guard length > 40 else { return 0 }
            let nx = Float(-dy / length), ny = Float(dx / length)
            var hits = 0
            for i in 1...12 {
                let t = Double(i) * 0.025
                let x = Float(p.x + dx * t), y = Float(p.y + dy * t)
                let gradient = abs(g.sample(x + 3*nx, y + 3*ny) - g.sample(x - 3*nx, y - 3*ny))
                if gradient > 0.035 { hits += 1 }
            }
            return hits
        }
        let hits = lineHits(candidate)
        guard hits >= 8, hits >= lineHits(q) + 3 else { return nil }
        return candidate
    }
}

/// Bridge brief occlusions in card coordinates. A new lock, large motion or a
/// clearly visible original edge invalidates a previous correction.
struct EdgeRepair {
    private var source: [CGPoint] = []
    private var target: [CGPoint] = []
    private var age = 0

    mutating func apply(_ g: GrayImage, _ q: [CGPoint]) -> [CGPoint]? {
        if let fixed = PlanarTracker.repairLongEdge(g, q) {
            source = q
            target = fixed
            age = 0
            return fixed
        }
        guard !source.isEmpty else { return nil }
        age += 1
        let width = hypot(q[0].x - q[1].x, q[0].y - q[1].y)
        let side = source[0] == target[0] ? 1 : 3
        guard age <= 5, width > 40,
              zip(source, q).allSatisfy({ hypot($0.x - $1.x, $0.y - $1.y) < 0.25 * width }),
              PlanarTracker.edgeSupport(g, quad: q)[side] < 0.85,
              let transform = PlanarTracker.fitHomography(source, q) else {
            self = EdgeRepair()
            return nil
        }
        let fixed = target.map(transform.apply)
        guard fixed.allSatisfy({ g.contains($0.x, $0.y) }),
              zip(fixed, q).allSatisfy({ hypot($0.x - $1.x, $0.y - $1.y) < 0.2 * width }),
              PlanarTracker.edgeSupport(g, quad: fixed)[side] >= 0.5 else { return nil }
        return fixed
    }
}
