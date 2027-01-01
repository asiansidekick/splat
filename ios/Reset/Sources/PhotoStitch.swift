import Foundation

// Phil, 2026-12-06: "I want to be able to import photos to be stitched automatically."
// Photos picked together are lined up where they overlap and joined into one picture, offline, on the phone.
// Method (Brown & Lowe style): corners at two sizes with small normalised patches (MOPS), matched both ways,
// a homography per overlapping pair by RANSAC, all photos fitted together into the most connected photo's view,
// brightness evened out over the overlaps, and the photos blended with soft edges. Wide turns are drawn on a
// cylinder instead of flat, so the ends do not stretch. Pure Swift (no UIKit), so CI tests it on a Mac.

/// A photo to stitch: 8-bit RGBA, rows from the top.
struct StitchPicture {
    let width: Int
    let height: Int
    let rgba: [UInt8]
    /// The lens focal length in this picture's pixels, when the photo's details say; otherwise it is guessed.
    var focal: Double?
}

/// One joined picture.
struct StitchPanorama {
    let width: Int
    let height: Int
    /// 8-bit RGBA; places no photo covers are black.
    let rgba: [UInt8]
    /// Which of the pictures are in it.
    let members: [Int]
    /// The photo the others were fitted to.
    let reference: Int
    /// Drawn on a cylinder (a wide turn) rather than flat.
    let round: Bool
    let placement: StitchPlacement

    /// Where a pixel of one member picture lands in another member picture (full picture pixels).
    func map(_ point: SIMD2<Double>, from: Int, to: Int) -> SIMD2<Double>? {
        placement.map(point, from: from, to: to)
    }
}

struct StitchOutcome {
    var panoramas: [StitchPanorama] = []
    /// Pictures that overlap no other picture.
    var loose: [Int] = []
}

enum PhotoStitch {
    /// The most photos joined at once (every pair is compared).
    static let maxPictures = 12

    static func stitch(
        _ pictures: [StitchPicture], workSide: Int = 1000, maxOutputSide: Int = 6000, maxOutputPixels: Int = 24_000_000,
        log: (String) -> Void = { _ in }
    ) -> StitchOutcome {
        let n = pictures.count
        guard n >= 2 else { return StitchOutcome(loose: Array(0..<n)) }
        var works: [StitchWork] = []
        for picture in pictures { works.append(StitchWork(picture, side: workSide)) }
        let features = works.map { StitchFeatures.find(in: $0.gray) }
        log("Stitch: corners " + features.map { String($0.points.count) }.joined(separator: ", "))
        let pairs = Self.pairs(features, works: works, log: log)
        var outcome = StitchOutcome()
        for members in groups(n, pairs) {
            if members.count < 2 {
                outcome.loose += members
                continue
            }
            guard let panorama = join(members, pairs: pairs, works: works, pictures: pictures,
                                      maxOutputSide: maxOutputSide, maxOutputPixels: maxOutputPixels, log: log) else {
                outcome.loose += members
                continue
            }
            outcome.panoramas.append(panorama)
        }
        outcome.loose.sort()
        return outcome
    }

    // MARK: Pairs

    struct Pair {
        let i: Int
        let j: Int
        /// Matching points that fit, in work pixels of picture i and picture j.
        let pi: [SIMD2<Double>]
        let pj: [SIMD2<Double>]
        /// Work pixels of picture i → work pixels of picture j.
        let h: StitchMatrix
    }

    static func pairs(_ features: [StitchFeatures], works: [StitchWork], log: (String) -> Void) -> [Pair] {
        var out: [Pair] = []
        for i in 0..<features.count {
            for j in (i + 1)..<features.count {
                let a = features[i], b = features[j]
                guard a.points.count >= 8, b.points.count >= 8 else { continue }
                let matches = StitchFeatures.match(a, b)
                guard matches.count >= 12 else {
                    log("Stitch: photos \(i + 1) and \(j + 1): \(matches.count) matches")
                    continue
                }
                let pa = matches.map { a.points[$0.0] }
                let pb = matches.map { b.points[$0.1] }
                let size = works[i].size
                let threshold = max(3, (size.x * size.x + size.y * size.y).squareRoot() * 0.004)
                var rng = StitchRandom(seed: UInt64(i * 131 + j + 7))
                let fit = StitchHomography.ransac(pa, pb, threshold: threshold, rng: &rng)
                let inliers = fit?.inliers ?? []
                let joins = fit.map { inliers.count >= 16 && Double(inliers.count) >= 0.3 * Double(matches.count)
                    && $0.matrix.sane(width: size.x, height: size.y) } ?? false
                log("Stitch: photos \(i + 1) and \(j + 1): \(matches.count) matches, \(inliers.count) fit, \(joins ? "join" : "no")")
                if joins, let h = fit?.matrix {
                    out.append(Pair(i: i, j: j, pi: inliers.map { pa[$0] }, pj: inliers.map { pb[$0] }, h: h))
                }
            }
        }
        return out
    }

    /// Pictures linked by overlaps, biggest group first.
    static func groups(_ n: Int, _ pairs: [Pair]) -> [[Int]] {
        var parent = Array(0..<n)
        func root(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        for pair in pairs { parent[root(pair.i)] = root(pair.j) }
        var byRoot: [Int: [Int]] = [:]
        for k in 0..<n { byRoot[root(k), default: []].append(k) }
        return byRoot.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0[0] < $1[0] }
    }

    // MARK: Joining one group

    static func join(
        _ members: [Int], pairs allPairs: [Pair], works: [StitchWork], pictures: [StitchPicture],
        maxOutputSide: Int, maxOutputPixels: Int, log: (String) -> Void
    ) -> StitchPanorama? {
        let inGroup = Set(members)
        let pairs = allPairs.filter { inGroup.contains($0.i) && inGroup.contains($0.j) }
        let sizes = Dictionary(uniqueKeysWithValues: members.map { ($0, works[$0].size) })
        let scales = Dictionary(uniqueKeysWithValues: members.map { ($0, works[$0].scale) })
        // Photos without lens details: the focal length the overlaps themselves point to, else a phone's main lens.
        let estimated = estimateFocal(pairs, sizes: sizes)
        var focals: [Int: Double] = [:]
        for k in members {
            let size = sizes[k]!
            focals[k] = pictures[k].focal.map { $0 * works[k].scale } ?? estimated ?? 0.75 * max(size.x, size.y)
        }

        // Flat (homographies) while the photos stay within about 57° of the middle one: right for a wall shot from
        // several places as well as for turning. Wider, the photos are drawn round a cylinder from their turns.
        var chosen: StitchPlacement?
        if let placed = place(members, pairs: pairs) {
            let flat = StitchPlacement(round: false, reference: placed.reference, sizes: sizes, scales: scales, h: placed.h,
                                       rotations: [:], focals: focals, planeFocal: focals[placed.reference]!)
            let referenceSize = sizes[placed.reference]!
            let centre = referenceSize / 2
            let f = focals[placed.reference]!
            var widest = 0.0
            var fits = members.allSatisfy { placed.h[$0]!.sane(width: sizes[$0]!.x, height: sizes[$0]!.y) }
            for k in members where fits {
                for p in flat.edge(k, steps: 4) {
                    guard let q = flat.toPlane(k, p) else { fits = false; break }
                    widest = max(widest, atan((((q - centre) * (q - centre)).sum()).squareRoot() / f))
                }
            }
            log("Stitch: flat fit \(fits ? "ok" : "no"), widest \(Int(widest * 180 / .pi))°")
            if fits, widest <= 1.0 { chosen = flat }
        }
        if chosen == nil {
            guard let turned = turns(members, pairs: pairs, sizes: sizes, focals: focals, log: log) else { return nil }
            chosen = StitchPlacement(round: true, reference: turned.reference, sizes: sizes, scales: scales, h: [:],
                                        rotations: turned.rotations, focals: turned.focals, planeFocal: turned.focals[turned.reference]!)
        }
        guard let placement = chosen else { return nil }
        let reference = placement.reference
        var lo = SIMD2(Double.infinity, .infinity), hi = SIMD2(-Double.infinity, -.infinity)
        for k in members {
            for p in placement.edge(k, steps: 8) {
                guard let q = placement.toPlane(k, p) else { continue }
                lo = pointwiseMin(lo, q)
                hi = pointwiseMax(hi, q)
            }
        }
        let span = hi - lo
        guard span.x > 1, span.y > 1, span.x.isFinite, span.y.isFinite else { return nil }
        // Never more detail than the photos have, and never too big for memory.
        let fullScale = 1 / works[reference].scale
        let outScale = min(fullScale, Double(maxOutputSide) / max(span.x, span.y),
                           (Double(maxOutputPixels) / (span.x * span.y)).squareRoot())
        log("Stitch: photos \(members.map { String($0 + 1) }.joined(separator: ", ")) joined \(placement.round ? "round" : "flat"), \(Int(span.x * outScale))×\(Int(span.y * outScale))")

        let gains = Self.gains(members, pairs: pairs, works: works, pictures: pictures)
        let canvas = StitchRenderer.render(members, placement: placement, pictures: pictures, gains: gains,
                                           lo: lo, span: span, scale: outScale)
        let crop = StitchRenderer.cropRect(canvas)
        let rgba = StitchRenderer.cropped(canvas, crop)
        return StitchPanorama(width: crop.w, height: crop.h, rgba: rgba, members: members, reference: reference,
                              round: placement.round, placement: placement)
    }

    /// A camera turning on the spot makes each pair's homography K R K⁻¹, which gives the focal length
    /// (Szeliski & Shum; as in OpenCV's focalsFromHomography). The median over all pairs, in work pixels.
    static func estimateFocal(_ pairs: [Pair], sizes: [Int: SIMD2<Double>]) -> Double? {
        var found: [Double] = []
        for pair in pairs {
            guard let si = sizes[pair.i], let sj = sizes[pair.j] else { continue }
            let from = StitchMatrix(m: [1, 0, si.x / 2, 0, 1, si.y / 2, 0, 0, 1])
            let to = StitchMatrix(m: [1, 0, -sj.x / 2, 0, 1, -sj.y / 2, 0, 0, 1])
            let h = (to * pair.h * from).m
            // A zero denominator rules that value out (as -1), the other may still give the answer.
            func root(_ d1: Double, _ d2: Double, _ n1: Double, _ n2: Double) -> Double? {
                var a = d1 != 0 ? n1 / d1 : -1, b = d2 != 0 ? n2 / d2 : -1
                if a < b { swap(&a, &b) }
                if a > 0, b > 0 { return (abs(d1) > abs(d2) ? a : b).squareRoot() }
                if a > 0 { return a.squareRoot() }
                return nil
            }
            var d1 = h[6] * h[7], d2 = (h[7] - h[6]) * (h[7] + h[6])
            let f1 = root(d1, d2, -(h[0] * h[1] + h[3] * h[4]), h[0] * h[0] + h[3] * h[3] - h[1] * h[1] - h[4] * h[4])
            d1 = h[0] * h[3] + h[1] * h[4]
            d2 = h[0] * h[0] + h[1] * h[1] - h[3] * h[3] - h[4] * h[4]
            let f0 = root(d1, d2, -h[2] * h[5], h[5] * h[5] - h[2] * h[2])
            guard let f0, let f1 else { continue }
            let f = (f0 * f1).squareRoot()
            let side = max(si.x, si.y)
            if f.isFinite, f > 0.3 * side, f < 3 * side { found.append(f) }
        }
        guard !found.isEmpty else { return nil }
        found.sort()
        return found[found.count / 2]
    }

    struct Placed {
        let reference: Int
        /// Work pixels → the reference's work pixels.
        var h: [Int: StitchMatrix]
    }

    /// Fits every member into the most connected member's view: each new photo is fitted to all the photos already
    /// placed that it overlaps, then every photo is refitted twice against all its neighbours.
    static func place(_ members: [Int], pairs: [Pair]) -> Placed? {
        let reference = mostConnected(members, pairs: pairs)
        var placed = Placed(reference: reference, h: [reference: .identity])
        var order = [reference]
        while placed.h.count < members.count {
            var best: Int?
            var bestCount = -1
            for k in members where placed.h[k] == nil {
                let count = pairs.reduce(0) { sum, pair in
                    (pair.i == k && placed.h[pair.j] != nil) || (pair.j == k && placed.h[pair.i] != nil) ? sum + pair.pi.count : sum
                }
                if count > bestCount { best = k; bestCount = count }
            }
            guard let next = best, bestCount > 0, let h = fit(next, pairs: pairs, placed: placed.h) else { return nil }
            placed.h[next] = h
            order.append(next)
        }
        for _ in 0..<2 {
            for k in order.dropFirst() {
                if let h = fit(k, pairs: pairs, placed: placed.h) { placed.h[k] = h }
            }
        }
        return placed
    }

    static func mostConnected(_ members: [Int], pairs: [Pair]) -> Int {
        var weight: [Int: Int] = [:]
        for pair in pairs {
            weight[pair.i, default: 0] += pair.pi.count
            weight[pair.j, default: 0] += pair.pi.count
        }
        return members.max { a, b in
            let wa = weight[a] ?? 0, wb = weight[b] ?? 0
            return wa != wb ? wa < wb : a > b
        }!
    }

    private static func fit(_ k: Int, pairs: [Pair], placed: [Int: StitchMatrix]) -> StitchMatrix? {
        var source: [SIMD2<Double>] = []
        var target: [SIMD2<Double>] = []
        for pair in pairs {
            let mine: [SIMD2<Double>], theirs: [SIMD2<Double>], other: Int
            if pair.i == k { mine = pair.pi; theirs = pair.pj; other = pair.j }
            else if pair.j == k { mine = pair.pj; theirs = pair.pi; other = pair.i }
            else { continue }
            guard let h = placed[other] else { continue }
            for (a, b) in zip(mine, theirs) {
                guard let q = h.apply(b) else { continue }
                source.append(a)
                target.append(q)
            }
        }
        guard source.count >= 4 else { return nil }
        return StitchHomography.solve(source, target)
    }

    // MARK: Turning on the spot

    struct Turns {
        let reference: Int
        /// Camera → panorama, for rays (x right, y down, z ahead).
        let rotations: [Int: StitchMatrix]
        /// Work pixels.
        let focals: [Int: Double]
    }

    /// Each photo's turn, found from all the overlaps together (Gauss-Newton on the angles between matching rays),
    /// trying a few lens lengths round the first guess and keeping the one that fits best. Then turned so the
    /// panorama's up is the photos' average up and its middle is their average direction (straight horizon).
    static func turns(_ members: [Int], pairs: [Pair], sizes: [Int: SIMD2<Double>], focals: [Int: Double],
                      log: (String) -> Void) -> Turns? {
        let reference = mostConnected(members, pairs: pairs)
        var best: (rotations: [Int: StitchMatrix], cost: Double, scale: Double)?
        func attempt(_ scale: Double) {
            let scaled = focals.mapValues { $0 * scale }
            guard let found = solveTurns(members, reference: reference, pairs: pairs, sizes: sizes, focals: scaled) else { return }
            if best == nil || found.cost < best!.cost { best = (found.rotations, found.cost, scale) }
        }
        for scale in [0.7, 0.8, 0.9, 1.0, 1.1, 1.25, 1.4] { attempt(scale) }
        guard let coarse = best?.scale else { return nil }
        for step in [-0.06, -0.03, 0.03, 0.06] { attempt(coarse * (1 + step)) }
        guard let found = best else { return nil }
        log("Stitch: round, lens ×\(String(format: "%.2f", found.scale)), error \(String(format: "%.2f", found.cost.squareRoot())) px")

        var up = SIMD3<Double>(0, 0, 0), ahead = SIMD3<Double>(0, 0, 0)
        for r in found.rotations.values {
            up += r.times(SIMD3(0, 1, 0))
            ahead += r.times(SIMD3(0, 0, 1))
        }
        guard (up * up).sum() > 1e-9 else { return nil }
        let y = up / (up * up).sum().squareRoot()
        var z = ahead - (ahead * y).sum() * y
        if (z * z).sum() < 1e-9 { z = found.rotations[reference]!.times(SIMD3(0, 0, 1)) - (found.rotations[reference]!.times(SIMD3(0, 0, 1)) * y).sum() * y }
        z /= (z * z).sum().squareRoot()
        let x = SIMD3(y.y * z.z - y.z * z.y, y.z * z.x - y.x * z.z, y.x * z.y - y.y * z.x)
        let level = StitchMatrix(m: [x.x, x.y, x.z, y.x, y.y, y.z, z.x, z.y, z.z])
        return Turns(reference: reference, rotations: found.rotations.mapValues { level * $0 },
                     focals: focals.mapValues { $0 * found.scale })
    }

    /// The camera ray of a work pixel, unit length.
    @inline(__always) static func ray(_ p: SIMD2<Double>, size: SIMD2<Double>, focal: Double) -> SIMD3<Double> {
        let v = SIMD3((p.x - size.x / 2) / focal, (p.y - size.y / 2) / focal, 1)
        return v / (v * v).sum().squareRoot()
    }

    static func solveTurns(_ members: [Int], reference: Int, pairs: [Pair], sizes: [Int: SIMD2<Double>],
                           focals: [Int: Double]) -> (rotations: [Int: StitchMatrix], cost: Double)? {
        // Rays of every match, once.
        struct Link { let i: Int; let j: Int; let ui: [SIMD3<Double>]; let uj: [SIMD3<Double>] }
        var links: [Link] = []
        for pair in pairs {
            guard let si = sizes[pair.i], let sj = sizes[pair.j], let fi = focals[pair.i], let fj = focals[pair.j] else { continue }
            links.append(Link(i: pair.i, j: pair.j, ui: pair.pi.map { ray($0, size: si, focal: fi) },
                              uj: pair.pj.map { ray($0, size: sj, focal: fj) }))
        }
        // Start: chain each pair's turn out from the reference, strongest overlaps first.
        var rotations: [Int: StitchMatrix] = [reference: .identity]
        while rotations.count < members.count {
            var chosen: Pair?
            for pair in pairs where (rotations[pair.i] == nil) != (rotations[pair.j] == nil) {
                if chosen == nil || pair.pi.count > chosen!.pi.count { chosen = pair }
            }
            guard let pair = chosen else { return nil }
            let si = sizes[pair.i]!, sj = sizes[pair.j]!, fi = focals[pair.i]!, fj = focals[pair.j]!
            let ki = StitchMatrix(m: [fi, 0, si.x / 2, 0, fi, si.y / 2, 0, 0, 1])
            let kjInverse = StitchMatrix(m: [1 / fj, 0, -sj.x / (2 * fj), 0, 1 / fj, -sj.y / (2 * fj), 0, 0, 1])
            // K_j⁻¹ H K_i ≈ R_jᵀ R_i
            guard let relative = (kjInverse * pair.h * ki).nearestRotation else { return nil }
            if let ri = rotations[pair.i] { rotations[pair.j] = ri * relative.transposed }
            else if let rj = rotations[pair.j] { rotations[pair.i] = rj * relative }
        }
        let free = members.filter { $0 != reference }
        let slot = Dictionary(uniqueKeysWithValues: free.enumerated().map { ($1, $0) })
        let n = free.count * 3
        let count = Double(links.reduce(0) { $0 + $1.ui.count })
        guard count > 0 else { return nil }
        func cost(_ r: [Int: StitchMatrix]) -> Double {
            var sum = 0.0
            for link in links {
                let ri = r[link.i]!, rj = r[link.j]!
                for (u, v) in zip(link.ui, link.uj) {
                    let e = ri.times(u) - rj.times(v)
                    sum += (e * e).sum()
                }
            }
            return sum
        }
        func skew(_ a: SIMD3<Double>) -> [Double] { [0, -a.z, a.y, a.z, 0, -a.x, -a.y, a.x, 0] }
        var current = cost(rotations)
        var damping = 1e-3
        if n > 0 {
            for _ in 0..<20 {
                var normal = [Double](repeating: 0, count: n * n)
                var gradient = [Double](repeating: 0, count: n)
                for link in links {
                    let ri = rotations[link.i]!, rj = rotations[link.j]!
                    let si = slot[link.i], sj = slot[link.j]
                    for (u, v) in zip(link.ui, link.uj) {
                        let a = ri.times(u), b = rj.times(v)
                        let e = a - b
                        // d e / d ω_i = -[a]×, d e / d ω_j = [b]×
                        let ja = skew(a).map { -$0 }, jb = skew(b)
                        let blocks: [(Int?, [Double])] = [(si, ja), (sj, jb)]
                        for (sa, ma) in blocks {
                            guard let sa else { continue }
                            for r in 0..<3 {
                                // gradient: Jᵀ e
                                gradient[sa * 3 + r] += ma[0 * 3 + r] * e.x + ma[1 * 3 + r] * e.y + ma[2 * 3 + r] * e.z
                            }
                            for (sb, mb) in blocks {
                                guard let sb else { continue }
                                for r in 0..<3 {
                                    for c in 0..<3 {
                                        normal[(sa * 3 + r) * n + sb * 3 + c] += ma[r] * mb[c] + ma[3 + r] * mb[3 + c] + ma[6 + r] * mb[6 + c]
                                    }
                                }
                            }
                        }
                    }
                }
                var improved = false
                for _ in 0..<6 {
                    var damped = normal
                    for k in 0..<n { damped[k * n + k] *= 1 + damping; damped[k * n + k] += 1e-9 }
                    guard let step = StitchSolve.solve(damped, gradient.map { -$0 }, n: n) else { damping *= 10; continue }
                    var trial = rotations
                    for k in free {
                        let s = slot[k]! * 3
                        trial[k] = StitchMatrix.rotation(SIMD3(step[s], step[s + 1], step[s + 2])) * rotations[k]!
                    }
                    let trialCost = cost(trial)
                    if trialCost < current {
                        rotations = trial
                        let gain = current - trialCost
                        current = trialCost
                        damping = max(damping / 10, 1e-7)
                        improved = gain > 1e-12 * count
                        break
                    }
                    damping *= 10
                }
                if !improved { break }
            }
        }
        // Mean squared error in pixels of the reference's lens.
        let f = focals[reference]!
        return (rotations, current / count * f * f)
    }

    // MARK: Brightness

    /// Per photo and colour, a gain so that overlaps agree, pulled towards 1 (Brown & Lowe's gain compensation).
    static func gains(_ members: [Int], pairs: [Pair], works: [StitchWork], pictures: [StitchPicture]) -> [Int: SIMD3<Double>] {
        let index = Dictionary(uniqueKeysWithValues: members.enumerated().map { ($1, $0) })
        let n = members.count
        var result: [Int: SIMD3<Double>] = Dictionary(uniqueKeysWithValues: members.map { ($0, SIMD3<Double>(1, 1, 1)) })
        let noise = 10.0, spread = 0.1
        var means: [(a: Int, b: Int, count: Double, ia: SIMD3<Double>, ib: SIMD3<Double>)] = []
        for pair in pairs {
            guard let a = index[pair.i], let b = index[pair.j] else { continue }
            let ia = StitchRenderer.meanColour(pictures[pair.i], pair.pi.map { $0 / works[pair.i].scale })
            let ib = StitchRenderer.meanColour(pictures[pair.j], pair.pj.map { $0 / works[pair.j].scale })
            means.append((a, b, Double(pair.pi.count), ia, ib))
        }
        for channel in 0..<3 {
            var m = [Double](repeating: 0, count: n * n)
            var rhs = [Double](repeating: 0, count: n)
            for entry in means {
                let ia = entry.ia[channel], ib = entry.ib[channel], c = entry.count
                let a = entry.a, b = entry.b
                m[a * n + a] += c * ia * ia / (noise * noise)
                m[a * n + b] -= c * ia * ib / (noise * noise)
                m[b * n + b] += c * ib * ib / (noise * noise)
                m[b * n + a] -= c * ia * ib / (noise * noise)
                m[a * n + a] += c / (spread * spread); rhs[a] += c / (spread * spread)
                m[b * n + b] += c / (spread * spread); rhs[b] += c / (spread * spread)
            }
            for k in 0..<n { m[k * n + k] += 1e-6; rhs[k] += 1e-6 }
            guard let g = StitchSolve.solve(m, rhs, n: n) else { continue }
            for (k, member) in members.enumerated() {
                result[member]![channel] = min(max(g[k], 0.5), 2)
            }
        }
        return result
    }
}

// MARK: - Pictures at working size

struct StitchWork {
    let gray: StitchGray
    /// Work pixels per full picture pixel.
    let scale: Double
    var size: SIMD2<Double> { SIMD2(Double(gray.width), Double(gray.height)) }

    init(_ picture: StitchPicture, side: Int) {
        var plane = StitchGray(rgba: picture.rgba, width: picture.width, height: picture.height)
        let scale = min(1, Double(side) / Double(max(picture.width, picture.height, 1)))
        let width = max(1, Int((Double(picture.width) * scale).rounded()))
        let height = max(1, Int((Double(picture.height) * scale).rounded()))
        while plane.width >= width * 2 && plane.height >= height * 2 { plane = plane.halved() }
        self.gray = plane.resized(width: width, height: height)
        self.scale = Double(width) / Double(picture.width)
    }
}

/// A grey picture, values 0-255.
struct StitchGray {
    let width: Int
    let height: Int
    var values: [Float]

    init(width: Int, height: Int, values: [Float]) {
        self.width = width
        self.height = height
        self.values = values
    }

    init(rgba: [UInt8], width: Int, height: Int) {
        var values = [Float](repeating: 0, count: width * height)
        rgba.withUnsafeBufferPointer { src in
            for k in 0..<(width * height) {
                values[k] = 0.299 * Float(src[4 * k]) + 0.587 * Float(src[4 * k + 1]) + 0.114 * Float(src[4 * k + 2])
            }
        }
        self.init(width: width, height: height, values: values)
    }

    func halved() -> StitchGray {
        let w = width / 2, h = height / 2
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let a = (2 * y) * width + 2 * x
                out[y * w + x] = 0.25 * (values[a] + values[a + 1] + values[a + width] + values[a + width + 1])
            }
        }
        return StitchGray(width: w, height: h, values: out)
    }

    func resized(width w: Int, height h: Int) -> StitchGray {
        if w == width && h == height { return self }
        var out = [Float](repeating: 0, count: w * h)
        let sx = Float(width) / Float(w), sy = Float(height) / Float(h)
        for y in 0..<h {
            for x in 0..<w {
                out[y * w + x] = sample((Float(x) + 0.5) * sx - 0.5, (Float(y) + 0.5) * sy - 0.5)
            }
        }
        return StitchGray(width: w, height: h, values: out)
    }

    /// Bilinear, clamped to the picture.
    @inline(__always) func sample(_ x: Float, _ y: Float) -> Float {
        let cx = min(max(x, 0), Float(width) - 1.001), cy = min(max(y, 0), Float(height) - 1.001)
        let x0 = Int(cx), y0 = Int(cy)
        let fx = cx - Float(x0), fy = cy - Float(y0)
        let a = y0 * width + x0
        let top = values[a] * (1 - fx) + values[a + 1] * fx
        let bottom = values[a + width] * (1 - fx) + values[a + width + 1] * fx
        return top * (1 - fy) + bottom * fy
    }

    /// Gaussian blur (separable).
    func blurred(_ sigma: Float) -> StitchGray {
        let r = Int((sigma * 3).rounded(.up))
        var kernel = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        var middle = [Float](repeating: 0, count: width * height)
        var out = [Float](repeating: 0, count: width * height)
        values.withUnsafeBufferPointer { src in
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum: Float = 0
                    for k in 0...(2 * r) {
                        let xx = min(max(x + k - r, 0), width - 1)
                        sum += kernel[k] * src[row + xx]
                    }
                    middle[row + x] = sum
                }
            }
        }
        middle.withUnsafeBufferPointer { src in
            for y in 0..<height {
                for x in 0..<width {
                    var sum: Float = 0
                    for k in 0...(2 * r) {
                        let yy = min(max(y + k - r, 0), height - 1)
                        sum += kernel[k] * src[yy * width + x]
                    }
                    out[y * width + x] = sum
                }
            }
        }
        return StitchGray(width: width, height: height, values: out)
    }
}

// MARK: - Corners and patches

struct StitchFeatures {
    /// Work pixels (level 0).
    var points: [SIMD2<Double>] = []
    /// 64 values per point, mean 0 and spread 1.
    var descriptors: [Float] = []

    static let length = 64

    /// Harris corners (harmonic mean) at full and half size, spread over a 12 × 12 grid; each with an 8 × 8 patch
    /// sampled 5 pixels apart from a blurred picture, turned to the corner's own direction (MOPS).
    static func find(in gray: StitchGray, maxFeatures: Int = 700) -> StitchFeatures {
        var out = StitchFeatures()
        var level = gray
        var scale = 1.0
        for levelIndex in 0..<2 {
            guard level.width > 60, level.height > 60 else { break }
            let w = level.width, h = level.height
            let smooth = level.blurred(1)
            var gx = [Float](repeating: 0, count: w * h), gy = gx, gxx = gx, gyy = gx, gxy = gx
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let k = y * w + x
                    let dx = (smooth.values[k + 1] - smooth.values[k - 1]) * 0.5
                    let dy = (smooth.values[k + w] - smooth.values[k - w]) * 0.5
                    gx[k] = dx; gy[k] = dy
                    gxx[k] = dx * dx; gyy[k] = dy * dy; gxy[k] = dx * dy
                }
            }
            let sxx = StitchGray(width: w, height: h, values: gxx).blurred(1.5).values
            let syy = StitchGray(width: w, height: h, values: gyy).blurred(1.5).values
            let sxy = StitchGray(width: w, height: h, values: gxy).blurred(1.5).values
            var response = [Float](repeating: 0, count: w * h)
            for k in 0..<(w * h) {
                response[k] = (sxx[k] * syy[k] - sxy[k] * sxy[k]) / (sxx[k] + syy[k] + 1e-6)
            }
            let margin = 22
            var candidates: [(k: Int, strength: Float)] = []
            if h > 2 * margin && w > 2 * margin {
                for y in margin..<(h - margin) {
                    for x in margin..<(w - margin) {
                        let k = y * w + x
                        let r = response[k]
                        guard r > 10 else { continue }
                        var peak = true
                        for dy in -1...1 where peak {
                            for dx in -1...1 where !(dx == 0 && dy == 0) {
                                if response[k + dy * w + dx] >= r { peak = false; break }
                            }
                        }
                        if peak { candidates.append((k, r)) }
                    }
                }
            }
            candidates.sort { $0.strength > $1.strength }
            let want = levelIndex == 0 ? maxFeatures : maxFeatures / 3
            let cells = 12
            let perCell = max(2, want / (cells * cells) + 1)
            var counts = [Int](repeating: 0, count: cells * cells)
            var chosen: [Int] = []
            for candidate in candidates {
                let x = candidate.k % w, y = candidate.k / w
                let cell = (y * cells / h) * cells + x * cells / w
                guard counts[cell] < perCell else { continue }
                counts[cell] += 1
                chosen.append(candidate.k)
                if chosen.count >= want { break }
            }
            let patchSource = level.blurred(2)
            let radius = 14
            var weights: [Float] = []
            for dy in -radius...radius {
                for dx in -radius...radius { weights.append(exp(-Float(dx * dx + dy * dy) / (2 * 4.5 * 4.5))) }
            }
            for k in chosen {
                let x = k % w, y = k / w
                // Direction: the smoothed gradient around the corner.
                var ox: Float = 0, oy: Float = 0
                var n = 0
                for dy in -radius...radius {
                    let yy = min(max(y + dy, 0), h - 1)
                    for dx in -radius...radius {
                        let xx = min(max(x + dx, 0), w - 1)
                        ox += weights[n] * gx[yy * w + xx]
                        oy += weights[n] * gy[yy * w + xx]
                        n += 1
                    }
                }
                let angle = atan2(oy, ox)
                let c = cos(angle), s = sin(angle)
                var patch = [Float](repeating: 0, count: length)
                for row in 0..<8 {
                    let v = (Float(row) - 3.5) * 5
                    for column in 0..<8 {
                        let u = (Float(column) - 3.5) * 5
                        patch[row * 8 + column] = patchSource.sample(Float(x) + c * u - s * v, Float(y) + s * u + c * v)
                    }
                }
                let mean = patch.reduce(0, +) / Float(length)
                var variance: Float = 0
                for value in patch { variance += (value - mean) * (value - mean) }
                let sd = (variance / Float(length)).squareRoot()
                guard sd > 1e-3 else { continue }
                out.points.append(SIMD2(Double(x) * scale, Double(y) * scale))
                out.descriptors += patch.map { ($0 - mean) / sd }
            }
            level = level.halved()
            scale *= 2
        }
        return out
    }

    /// Pairs whose nearest patch is clearly nearer than the second nearest (ratio 0.7) and nearest both ways.
    static func match(_ a: StitchFeatures, _ b: StitchFeatures) -> [(Int, Int)] {
        let na = a.points.count, nb = b.points.count
        guard na > 1, nb > 1 else { return [] }
        var bestForB = [Float](repeating: .infinity, count: nb)
        var bestIndexForB = [Int](repeating: -1, count: nb)
        var bestForA = [(index: Int, best: Float, second: Float)](repeating: (-1, .infinity, .infinity), count: na)
        a.descriptors.withUnsafeBufferPointer { da in
            b.descriptors.withUnsafeBufferPointer { db in
                for i in 0..<na {
                    let ra = i * length
                    var best: Float = .infinity, second: Float = .infinity, index = -1
                    for j in 0..<nb {
                        let rb = j * length
                        var d: Float = 0
                        for k in 0..<length {
                            let e = da[ra + k] - db[rb + k]
                            d += e * e
                        }
                        if d < best { second = best; best = d; index = j } else if d < second { second = d }
                        if d < bestForB[j] { bestForB[j] = d; bestIndexForB[j] = i }
                    }
                    bestForA[i] = (index, best, second)
                }
            }
        }
        var out: [(Int, Int)] = []
        for i in 0..<na {
            let entry = bestForA[i]
            if entry.index >= 0, entry.best < 0.49 * entry.second, bestIndexForB[entry.index] == i { out.append((i, entry.index)) }
        }
        return out
    }
}

// MARK: - Geometry

/// 3 × 3, row major.
struct StitchMatrix {
    var m: [Double]

    static let identity = StitchMatrix(m: [1, 0, 0, 0, 1, 0, 0, 0, 1])

    static func * (a: StitchMatrix, b: StitchMatrix) -> StitchMatrix {
        var out = [Double](repeating: 0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 { out[r * 3 + c] = a.m[r * 3] * b.m[c] + a.m[r * 3 + 1] * b.m[3 + c] + a.m[r * 3 + 2] * b.m[6 + c] }
        }
        return StitchMatrix(m: out)
    }

    var inverse: StitchMatrix? {
        let a = m
        let c00 = a[4] * a[8] - a[5] * a[7], c01 = a[5] * a[6] - a[3] * a[8], c02 = a[3] * a[7] - a[4] * a[6]
        let det = a[0] * c00 + a[1] * c01 + a[2] * c02
        guard abs(det) > 1e-15 else { return nil }
        let inv = [
            c00, a[2] * a[7] - a[1] * a[8], a[1] * a[5] - a[2] * a[4],
            c01, a[0] * a[8] - a[2] * a[6], a[2] * a[3] - a[0] * a[5],
            c02, a[1] * a[6] - a[0] * a[7], a[0] * a[4] - a[1] * a[3],
        ]
        return StitchMatrix(m: inv.map { $0 / det })
    }

    var transposed: StitchMatrix { StitchMatrix(m: [m[0], m[3], m[6], m[1], m[4], m[7], m[2], m[5], m[8]]) }

    @inline(__always) func times(_ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(m[0] * v.x + m[1] * v.y + m[2] * v.z, m[3] * v.x + m[4] * v.y + m[5] * v.z, m[6] * v.x + m[7] * v.y + m[8] * v.z)
    }

    /// Turn by the vector's length (radians) about its direction (Rodrigues).
    static func rotation(_ w: SIMD3<Double>) -> StitchMatrix {
        let angle = (w * w).sum().squareRoot()
        guard angle > 1e-12 else { return .identity }
        let k = w / angle, c = cos(angle), s = sin(angle), t = 1 - c
        return StitchMatrix(m: [
            t * k.x * k.x + c, t * k.x * k.y - s * k.z, t * k.x * k.z + s * k.y,
            t * k.x * k.y + s * k.z, t * k.y * k.y + c, t * k.y * k.z - s * k.x,
            t * k.x * k.z - s * k.y, t * k.y * k.z + s * k.x, t * k.z * k.z + c,
        ])
    }

    /// The rotation nearest this matrix (scaled to determinant 1, then the polar iteration X ← (X + X⁻ᵀ) / 2).
    var nearestRotation: StitchMatrix? {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
        guard abs(det) > 1e-15, det.isFinite else { return nil }
        let scale = det > 0 ? pow(det, 1.0 / 3) : -pow(-det, 1.0 / 3)
        var x = StitchMatrix(m: m.map { $0 / scale })
        for _ in 0..<12 {
            guard let inverse = x.inverse else { return nil }
            let t = inverse.transposed
            x = StitchMatrix(m: (0..<9).map { (x.m[$0] + t.m[$0]) / 2 })
        }
        return x.m.allSatisfy(\.isFinite) ? x : nil
    }

    /// nil behind the camera (w ≤ 0).
    @inline(__always) func apply(_ p: SIMD2<Double>) -> SIMD2<Double>? {
        let w = m[6] * p.x + m[7] * p.y + m[8]
        guard w > 1e-12 else { return nil }
        return SIMD2((m[0] * p.x + m[1] * p.y + m[2]) / w, (m[3] * p.x + m[4] * p.y + m[5]) / w)
    }

    /// The picture's corners stay a convex quadrilateral, in front, between a fifth and five times the area.
    func sane(width: Double, height: Double) -> Bool {
        let corners = [SIMD2<Double>(0, 0), SIMD2<Double>(width, 0), SIMD2<Double>(width, height), SIMD2<Double>(0, height)].compactMap { apply($0) }
        guard corners.count == 4 else { return false }
        var signs: [Bool] = []
        var area = 0.0
        for i in 0..<4 {
            let a = corners[i], b = corners[(i + 1) % 4], c = corners[(i + 2) % 4]
            signs.append((b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x) > 0)
            area += a.x * b.y - b.x * a.y
        }
        guard signs.allSatisfy({ $0 }) || signs.allSatisfy({ !$0 }) else { return false }
        let ratio = abs(area) / 2 / (width * height)
        return ratio > 0.2 && ratio < 5
    }
}

enum StitchHomography {
    /// Least squares (h33 = 1) from a to b, with Hartley normalisation. At least 4 points.
    static func solve(_ a: [SIMD2<Double>], _ b: [SIMD2<Double>]) -> StitchMatrix? {
        guard a.count >= 4, a.count == b.count else { return nil }
        guard let ta = normaliser(a), let tb = normaliser(b), let tbInverse = tb.inverse else { return nil }
        var ata = [Double](repeating: 0, count: 64)
        var atr = [Double](repeating: 0, count: 8)
        for (p, q) in zip(a, b) {
            guard let pn = ta.apply(p), let qn = tb.apply(q) else { continue }
            let x = pn.x, y = pn.y, u = qn.x, v = qn.y
            let rows: [([Double], Double)] = [([x, y, 1, 0, 0, 0, -u * x, -u * y], u), ([0, 0, 0, x, y, 1, -v * x, -v * y], v)]
            for (row, r) in rows {
                for i in 0..<8 {
                    guard row[i] != 0 else { continue }
                    atr[i] += row[i] * r
                    for j in 0..<8 { ata[i * 8 + j] += row[i] * row[j] }
                }
            }
        }
        guard let h = StitchSolve.solve(ata, atr, n: 8) else { return nil }
        let normalised = StitchMatrix(m: h + [1])
        let full = tbInverse * normalised * ta
        guard abs(full.m[8]) > 1e-12 else { return nil }
        let out = StitchMatrix(m: full.m.map { $0 / full.m[8] })
        return out.m.allSatisfy(\.isFinite) ? out : nil
    }

    private static func normaliser(_ points: [SIMD2<Double>]) -> StitchMatrix? {
        let centre = points.reduce(SIMD2<Double>(0, 0), +) / Double(points.count)
        let spread = points.reduce(0.0) { $0 + (($1 - centre) * ($1 - centre)).sum().squareRoot() } / Double(points.count)
        guard spread > 1e-9 else { return nil }
        let s = 2.0.squareRoot() / spread
        return StitchMatrix(m: [s, 0, -s * centre.x, 0, s, -s * centre.y, 0, 0, 1])
    }

    static func ransac(
        _ a: [SIMD2<Double>], _ b: [SIMD2<Double>], threshold: Double, iterations: Int = 1500, rng: inout StitchRandom
    ) -> (matrix: StitchMatrix, inliers: [Int])? {
        let n = a.count
        guard n >= 8 else { return nil }
        func inliers(_ h: StitchMatrix) -> [Int] {
            var out: [Int] = []
            let limit = threshold * threshold
            for k in 0..<n {
                guard let q = h.apply(a[k]) else { continue }
                let d = q - b[k]
                if (d * d).sum() < limit { out.append(k) }
            }
            return out
        }
        var best: [Int] = []
        for _ in 0..<iterations {
            var pick: [Int] = []
            while pick.count < 4 {
                let k = rng.below(n)
                if !pick.contains(k) { pick.append(k) }
            }
            guard let h = solve(pick.map { a[$0] }, pick.map { b[$0] }) else { continue }
            let found = inliers(h)
            if found.count > best.count { best = found }
        }
        guard best.count >= 8 else { return nil }
        var matrix = StitchMatrix.identity
        for _ in 0..<3 {
            guard let h = solve(best.map { a[$0] }, best.map { b[$0] }) else { return nil }
            matrix = h
            let found = inliers(h)
            guard found.count >= 8 else { return nil }
            best = found
        }
        return (matrix, best)
    }
}

enum StitchSolve {
    /// Gaussian elimination with partial pivoting; m is n × n row major.
    static func solve(_ matrix: [Double], _ rhs: [Double], n: Int) -> [Double]? {
        var a = matrix, b = rhs
        for col in 0..<n {
            var pivot = col
            for row in (col + 1)..<max(col + 1, n) where abs(a[row * n + col]) > abs(a[pivot * n + col]) { pivot = row }
            guard abs(a[pivot * n + col]) > 1e-14 else { return nil }
            if pivot != col {
                for k in 0..<n { a.swapAt(col * n + k, pivot * n + k) }
                b.swapAt(col, pivot)
            }
            let p = a[col * n + col]
            for row in (col + 1)..<max(col + 1, n) {
                let f = a[row * n + col] / p
                guard f != 0 else { continue }
                for k in col..<n { a[row * n + k] -= f * a[col * n + k] }
                b[row] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<max(row + 1, n) { sum -= a[row * n + k] * x[k] }
            x[row] = sum / a[row * n + row]
        }
        return x.allSatisfy(\.isFinite) ? x : nil
    }
}

/// How each member sits in the joined picture. The picture's plane is, flat, the reference photo's work pixels;
/// round, a cylinder round the camera (angle × planeFocal across, height × planeFocal down).
struct StitchPlacement {
    let round: Bool
    let reference: Int
    /// Work sizes and work pixels per full picture pixel.
    let sizes: [Int: SIMD2<Double>]
    let scales: [Int: Double]
    /// Flat: work pixels → plane.
    let h: [Int: StitchMatrix]
    /// Round: camera → panorama turn, and each lens in work pixels.
    let rotations: [Int: StitchMatrix]
    let focals: [Int: Double]
    let planeFocal: Double

    /// Points round a member's edge, in its work pixels.
    func edge(_ k: Int, steps: Int) -> [SIMD2<Double>] {
        guard let size = sizes[k] else { return [] }
        var out: [SIMD2<Double>] = []
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            out += [SIMD2(t * size.x, 0), SIMD2(t * size.x, size.y), SIMD2(0, t * size.y), SIMD2(size.x, t * size.y)]
        }
        return out
    }

    func toPlane(_ k: Int, _ p: SIMD2<Double>) -> SIMD2<Double>? {
        if !round { return h[k]?.apply(p) }
        guard let r = rotations[k], let size = sizes[k], let f = focals[k] else { return nil }
        let d = r.times(PhotoStitch.ray(p, size: size, focal: f))
        let across = (d.x * d.x + d.z * d.z).squareRoot()
        guard across > 1e-9 else { return nil }
        return SIMD2(planeFocal * atan2(d.x, d.z), planeFocal * d.y / across)
    }

    /// Plane → a member's work pixels, through a matrix made by `sourceMatrix`.
    @inline(__always) static func toWork(
        _ q: SIMD2<Double>, round: Bool, matrix: StitchMatrix, focal: Double, centre: SIMD2<Double>, planeFocal: Double
    ) -> SIMD2<Double>? {
        if !round { return matrix.apply(q) }
        let angle = q.x / planeFocal
        let d = matrix.times(SIMD3(sin(angle), q.y / planeFocal, cos(angle)))
        guard d.z > 1e-3 else { return nil }
        return SIMD2(centre.x + focal * d.x / d.z, centre.y + focal * d.y / d.z)
    }

    /// Flat: the inverse homography; round: the turn back from the panorama to the camera.
    func sourceMatrix(_ k: Int) -> StitchMatrix? { round ? rotations[k]?.transposed : h[k]?.inverse }

    func toWork(_ k: Int, _ q: SIMD2<Double>) -> SIMD2<Double>? {
        guard let matrix = sourceMatrix(k), let size = sizes[k] else { return nil }
        return Self.toWork(q, round: round, matrix: matrix, focal: focals[k] ?? 1, centre: size / 2, planeFocal: planeFocal)
    }

    /// Where a pixel of one member (full picture pixels) lands in another.
    func map(_ point: SIMD2<Double>, from: Int, to: Int) -> SIMD2<Double>? {
        guard let sFrom = scales[from], let sTo = scales[to], let plane = toPlane(from, point * sFrom),
              let work = toWork(to, plane) else { return nil }
        return work / sTo
    }
}

// MARK: - Drawing

enum StitchRenderer {
    struct Canvas {
        let width: Int
        let height: Int
        var rgba: [UInt8]
        /// One flag per pixel: some photo covers it.
        var covered: [Bool]
    }

    /// Each output pixel is the soft-edged blend of every photo covering it (weights fall to 0 at a photo's edges,
    /// squared, so overlaps change over smoothly and moving things double up less).
    static func render(
        _ members: [Int], placement: StitchPlacement, pictures: [StitchPicture], gains: [Int: SIMD3<Double>],
        lo: SIMD2<Double>, span: SIMD2<Double>, scale: Double
    ) -> Canvas {
        let width = max(1, Int((span.x * scale).rounded(.up)))
        let height = max(1, Int((span.y * scale).rounded(.up)))
        struct Source {
            let k: Int
            let matrix: StitchMatrix
            let focal: Double
            let centre: SIMD2<Double>
            let box: (x0: Int, y0: Int, x1: Int, y1: Int)
            let toFull: Double
            let gain: SIMD3<Float>
        }
        var sources: [Source] = []
        for k in members {
            guard let matrix = placement.sourceMatrix(k), let workScale = placement.scales[k], let size = placement.sizes[k] else { continue }
            var x0 = Double.infinity, y0 = Double.infinity, x1 = -Double.infinity, y1 = -Double.infinity
            for p in placement.edge(k, steps: 16) {
                guard let q = placement.toPlane(k, p) else { continue }
                let c = (q - lo) * scale
                x0 = min(x0, c.x); y0 = min(y0, c.y); x1 = max(x1, c.x); y1 = max(y1, c.y)
            }
            guard x0.isFinite, y0.isFinite, x1.isFinite, y1.isFinite else { continue }
            func clampInt(_ v: Double) -> Int { Int(min(max(v, -1e6), 1e6)) }
            let g = gains[k] ?? SIMD3(1, 1, 1)
            sources.append(Source(
                k: k, matrix: matrix, focal: placement.focals[k] ?? 1, centre: size / 2,
                box: (clampInt(x0) - 2, clampInt(y0) - 2, clampInt(x1) + 2, clampInt(y1) + 2),
                toFull: 1 / workScale, gain: SIMD3(Float(g.x), Float(g.y), Float(g.z))))
        }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var covered = [Bool](repeating: false, count: width * height)
        let round = placement.round, planeFocal = placement.planeFocal
        let allSources = sources
        rgba.withUnsafeMutableBufferPointer { out in
            covered.withUnsafeMutableBufferPointer { cover in
                let outBase = out.baseAddress!, coverBase = cover.baseAddress!
                let rows = 16
                DispatchQueue.concurrentPerform(iterations: (height + rows - 1) / rows) { block in
                    for y in (block * rows)..<min(height, (block + 1) * rows) {
                        let planeY = Double(y) / scale + lo.y
                        for x in 0..<width {
                            var sum = SIMD3<Float>(0, 0, 0)
                            var weightSum: Float = 0
                            for source in allSources {
                                guard x >= source.box.x0, x <= source.box.x1, y >= source.box.y0, y <= source.box.y1 else { continue }
                                let plane = SIMD2(Double(x) / scale + lo.x, planeY)
                                guard let work = StitchPlacement.toWork(
                                    plane, round: round, matrix: source.matrix, focal: source.focal, centre: source.centre,
                                    planeFocal: planeFocal) else { continue }
                                let picture = pictures[source.k]
                                let px = work.x * source.toFull, py = work.y * source.toFull
                                let w = Double(picture.width), h = Double(picture.height)
                                guard px >= 0, py >= 0, px <= w - 1, py <= h - 1 else { continue }
                                let ex = min(px, w - 1 - px) / (w / 2), ey = min(py, h - 1 - py) / (h / 2)
                                let edge = Float(min(1, ex * ey))
                                let weight = edge * edge + 1e-6
                                sum += sampleRGB(picture, px, py) * source.gain * weight
                                weightSum += weight
                            }
                            let k = y * width + x
                            if weightSum > 0 {
                                let c = sum / weightSum
                                outBase[4 * k] = UInt8(min(max(c.x, 0), 255).rounded())
                                outBase[4 * k + 1] = UInt8(min(max(c.y, 0), 255).rounded())
                                outBase[4 * k + 2] = UInt8(min(max(c.z, 0), 255).rounded())
                                coverBase[k] = true
                            }
                            outBase[4 * k + 3] = 255
                        }
                    }
                }
            }
        }
        return Canvas(width: width, height: height, rgba: rgba, covered: covered)
    }

    @inline(__always) static func sampleRGB(_ picture: StitchPicture, _ x: Double, _ y: Double) -> SIMD3<Float> {
        let w = picture.width, h = picture.height
        let cx = min(max(x, 0), Double(w) - 1.001), cy = min(max(y, 0), Double(h) - 1.001)
        let x0 = Int(cx), y0 = Int(cy)
        let fx = Float(cx - Double(x0)), fy = Float(cy - Double(y0))
        return picture.rgba.withUnsafeBufferPointer { p in
            func at(_ xx: Int, _ yy: Int) -> SIMD3<Float> {
                let k = 4 * (yy * w + xx)
                return SIMD3(Float(p[k]), Float(p[k + 1]), Float(p[k + 2]))
            }
            let top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx
            let bottom = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx
            return top * (1 - fy) + bottom * fy
        }
    }

    static func meanColour(_ picture: StitchPicture, _ points: [SIMD2<Double>]) -> SIMD3<Double> {
        guard !points.isEmpty else { return SIMD3(128, 128, 128) }
        var sum = SIMD3<Double>(0, 0, 0)
        for p in points {
            let c = sampleRGB(picture, p.x, p.y)
            sum += SIMD3(Double(c.x), Double(c.y), Double(c.z))
        }
        return sum / Double(points.count)
    }

    struct Rect { let x: Int; let y: Int; let w: Int; let h: Int }

    /// The largest upright rectangle fully covered by photos, when it keeps at least three quarters of the picture;
    /// otherwise everything covered, with black where no photo reaches.
    static func cropRect(_ canvas: Canvas) -> Rect {
        let step = max(1, max(canvas.width, canvas.height) / 400)
        let w = canvas.width / step, h = canvas.height / step
        var coveredCount = 0
        var minX = canvas.width, minY = canvas.height, maxX = -1, maxY = -1
        let c = canvas.covered
        for y in 0..<canvas.height {
            for x in 0..<canvas.width where c[y * canvas.width + x] {
                minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, w > 0, h > 0 else { return Rect(x: 0, y: 0, w: canvas.width, h: canvas.height) }
        let bounding = Rect(x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1)
        // A small cell counts as covered only when all its corners are.
        var mask = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let x0 = x * step, y0 = y * step
                let x1 = min(canvas.width - 1, x0 + step - 1), y1 = min(canvas.height - 1, y0 + step - 1)
                let full = c[y0 * canvas.width + x0] && c[y0 * canvas.width + x1] && c[y1 * canvas.width + x0] && c[y1 * canvas.width + x1]
                mask[y * w + x] = full
                if full { coveredCount += 1 }
            }
        }
        var heights = [Int](repeating: 0, count: w)
        var best = (area: 0, x: 0, y: 0, w: 0, h: 0)
        for y in 0..<h {
            for x in 0..<w { heights[x] = mask[y * w + x] ? heights[x] + 1 : 0 }
            var stack: [(start: Int, height: Int)] = []
            for x in 0...w {
                let current = x < w ? heights[x] : 0
                var start = x
                while let top = stack.last, top.height >= current {
                    stack.removeLast()
                    let area = top.height * (x - top.start)
                    if area > best.area { best = (area, top.start, y - top.height + 1, x - top.start, top.height) }
                    start = top.start
                }
                stack.append((start, current))
            }
        }
        guard best.area > 0, Double(best.area) >= 0.75 * Double(coveredCount) else { return bounding }
        let x = best.x * step, y = best.y * step
        return Rect(x: x, y: y, w: min(canvas.width - x, best.w * step), h: min(canvas.height - y, best.h * step))
    }

    static func cropped(_ canvas: Canvas, _ rect: Rect) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: rect.w * rect.h * 4)
        for row in 0..<rect.h {
            let from = ((rect.y + row) * canvas.width + rect.x) * 4
            let to = row * rect.w * 4
            out.replaceSubrange(to..<(to + rect.w * 4), with: canvas.rgba[from..<(from + rect.w * 4)])
        }
        return out
    }
}

/// Repeatable random numbers, so the same photos always stitch the same way.
struct StitchRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func below(_ n: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(n))
    }
}
