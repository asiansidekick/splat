import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Stitch photos into one (PhotoStitch): a synthetic set wall wrapped round the camera, photographed by turning on
// the spot (with tilt, roll, different exposures and noise), then joined. Checks that the right photos are joined,
// that a stranger is left on its own, and that every photo lands where it really belongs (true pixel positions are
// known from the synthetic cameras). Pictures go to test-pictures/stitch-*.png.

var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "PASS  \(name)" : "FAIL  \(name)")
    if !ok { failures += 1 }
}

struct Rng {
    var s: UInt64
    mutating func next() -> Double {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Double((s >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
    }
    mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
}

/// A wall of shapes: rectangles, discs and stripes in many colours on a mottled ground.
struct World {
    let width: Int
    let height: Int
    var rgb: [Float]

    init(width: Int, height: Int, seed: UInt64) {
        self.width = width
        self.height = height
        var rng = Rng(s: seed)
        rgb = [Float](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let base = Float(110 + 20 * sin(Double(x) * 0.013) * cos(Double(y) * 0.017))
                let k = 3 * (y * width + x)
                rgb[k] = base; rgb[k + 1] = base; rgb[k + 2] = base + 8
            }
        }
        for _ in 0..<900 {
            let colour = [Float(rng.range(0, 255)), Float(rng.range(0, 255)), Float(rng.range(0, 255))]
            let cx = rng.range(0, Double(width)), cy = rng.range(0, Double(height))
            let rx = rng.range(8, 70), ry = rng.range(8, 70)
            let disc = rng.next() < 0.35
            for y in max(0, Int(cy - ry))..<min(height, Int(cy + ry)) {
                for x in max(0, Int(cx - rx))..<min(width, Int(cx + rx)) {
                    if disc {
                        let dx = (Double(x) - cx) / rx, dy = (Double(y) - cy) / ry
                        if dx * dx + dy * dy > 1 { continue }
                    }
                    let k = 3 * (y * width + x)
                    rgb[k] = colour[0]; rgb[k + 1] = colour[1]; rgb[k + 2] = colour[2]
                }
            }
        }
    }

    func sample(_ u: Double, _ v: Double) -> (Float, Float, Float) {
        var x = u.truncatingRemainder(dividingBy: Double(width))
        if x < 0 { x += Double(width) }
        let y = min(max(v, 0), Double(height) - 1.001)
        let x0 = min(Int(x), width - 1), y0 = Int(y)
        let x1 = (x0 + 1) % width
        let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
        func at(_ xx: Int, _ yy: Int, _ c: Int) -> Float { rgb[3 * (yy * width + xx) + c] }
        func mix(_ c: Int) -> Float {
            let top = at(x0, y0, c) * (1 - fx) + at(x1, y0, c) * fx
            let bottom = at(x0, y0 + 1, c) * (1 - fx) + at(x1, y0 + 1, c) * fx
            return top * (1 - fy) + bottom * fy
        }
        return (mix(0), mix(1), mix(2))
    }
}

/// A camera at the centre of the wall's cylinder, turned by yaw (round), pitch (up and down) and roll.
struct Camera {
    let yaw: Double, pitch: Double, roll: Double
    var focal = 950.0
    var width = 1200, height = 900

    /// Camera to world rotation, row major.
    var rotation: [Double] {
        let cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch), cr = cos(roll), sr = sin(roll)
        let ry = [cy, 0, sy, 0, 1, 0, -sy, 0, cy]
        let rx = [1, 0, 0, 0, cp, -sp, 0, sp, cp]
        let rz = [cr, -sr, 0, sr, cr, 0, 0, 0, 1]
        return mul(mul(ry, rx), rz)
    }

    func ray(_ x: Double, _ y: Double) -> (Double, Double, Double) {
        let r = rotation
        let d = ((x - Double(width) / 2) / focal, (y - Double(height) / 2) / focal, 1.0)
        return (r[0] * d.0 + r[1] * d.1 + r[2] * d.2, r[3] * d.0 + r[4] * d.1 + r[5] * d.2, r[6] * d.0 + r[7] * d.1 + r[8] * d.2)
    }

    /// Where a world direction shows in this camera's picture.
    func pixel(_ d: (Double, Double, Double)) -> SIMD2<Double>? {
        let r = rotation
        let c = (r[0] * d.0 + r[3] * d.1 + r[6] * d.2, r[1] * d.0 + r[4] * d.1 + r[7] * d.2, r[2] * d.0 + r[5] * d.1 + r[8] * d.2)
        guard c.2 > 0.05 else { return nil }
        let p = SIMD2(c.0 / c.2 * focal + Double(width) / 2, c.1 / c.2 * focal + Double(height) / 2)
        guard p.x >= 0, p.y >= 0, p.x < Double(width), p.y < Double(height) else { return nil }
        return p
    }

    func photo(of world: World, gain: (Float, Float, Float) = (1, 1, 1), seed: UInt64) -> StitchPicture {
        var rng = Rng(s: seed)
        let radius = Double(world.width) / (2 * Double.pi)
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let d = ray(Double(x), Double(y))
                let theta = atan2(d.0, d.2)
                let h = d.1 / (d.0 * d.0 + d.2 * d.2).squareRoot() * radius
                let c = world.sample(theta * radius + Double(world.width) / 2, h + Double(world.height) / 2)
                let k = 4 * (y * width + x)
                let noise = Float(rng.range(-3, 3))
                rgba[k] = UInt8(min(max(c.0 * gain.0 + noise, 0), 255))
                rgba[k + 1] = UInt8(min(max(c.1 * gain.1 + noise, 0), 255))
                rgba[k + 2] = UInt8(min(max(c.2 * gain.2 + noise, 0), 255))
            }
        }
        return StitchPicture(width: width, height: height, rgba: rgba, focal: nil)
    }
}

func mul(_ a: [Double], _ b: [Double]) -> [Double] {
    var out = [Double](repeating: 0, count: 9)
    for r in 0..<3 { for c in 0..<3 { out[r * 3 + c] = a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c] } }
    return out
}

/// Median and worst error, in pixels, of where the stitcher puts pixels of one photo in another, against the truth.
func placementError(_ panorama: StitchPanorama, cameras: [Camera], indices: [Int]) -> (median: Double, worst: Double, count: Int) {
    var errors: [Double] = []
    for a in panorama.members {
        for b in panorama.members where b != a {
            let ca = cameras[indices[a]], cb = cameras[indices[b]]
            for gy in stride(from: 40.0, to: Double(ca.height) - 40, by: 60) {
                for gx in stride(from: 40.0, to: Double(ca.width) - 40, by: 60) {
                    guard let truth = cb.pixel(ca.ray(gx, gy)),
                          truth.x > 40, truth.y > 40, truth.x < Double(cb.width) - 40, truth.y < Double(cb.height) - 40,
                          let found = panorama.map(SIMD2(gx, gy), from: a, to: b) else { continue }
                    let d = found - truth
                    errors.append((d * d).sum().squareRoot())
                }
            }
        }
    }
    guard !errors.isEmpty else { return (.infinity, .infinity, 0) }
    errors.sort()
    return (errors[errors.count / 2], errors[errors.count * 95 / 100], errors.count)
}

func savePNG(_ panorama: StitchPanorama, _ name: String, folder: URL) {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let provider = CGDataProvider(data: Data(panorama.rgba) as CFData),
          let image = CGImage(width: panorama.width, height: panorama.height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: panorama.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(folder.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

let folder = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "test-pictures")
let world = World(width: 4200, height: 1400, seed: 11)
let stranger = World(width: 4200, height: 1400, seed: 99)

func run(_ name: String, _ cameras: [Camera], gains: [(Float, Float, Float)]? = nil, strangers: [Int] = []) -> (StitchOutcome, [Int]) {
    // Pictures in the order given, with a stranger's photo slotted in at each index in `strangers`.
    var pictures: [StitchPicture] = []
    var indices: [Int] = []
    var camera = 0
    for slot in 0..<(cameras.count + strangers.count) {
        if strangers.contains(slot) {
            pictures.append(Camera(yaw: 0.3, pitch: 0, roll: 0).photo(of: stranger, seed: UInt64(500 + slot)))
            indices.append(-1)
        } else {
            pictures.append(cameras[camera].photo(of: world, gain: gains?[camera] ?? (1, 1, 1), seed: UInt64(camera + 1)))
            indices.append(camera)
            camera += 1
        }
    }
    let started = Date()
    let outcome = PhotoStitch.stitch(pictures, log: { print("      \($0)") })
    let seconds = Date().timeIntervalSince(started)
    print("INFO  \(name): \(String(format: "%.1f", seconds)) s, \(outcome.panoramas.map { "\($0.width)×\($0.height) \($0.round ? "round" : "flat") of \($0.members)" }), loose \(outcome.loose)")
    for (k, panorama) in outcome.panoramas.enumerated() { savePNG(panorama, "stitch-\(name)-\(k + 1).png", folder: folder) }
    return (outcome, indices)
}

// 1. Three photos turning right, a little tilt and roll, exposures differing by ±10 %.
do {
    let cameras = [Camera(yaw: -0.5, pitch: 0.02, roll: 0), Camera(yaw: 0, pitch: 0, roll: 0.03), Camera(yaw: 0.5, pitch: -0.03, roll: -0.02)]
    let (outcome, indices) = run("three", cameras, gains: [(1, 1, 1), (1.1, 1.05, 1), (0.9, 0.9, 0.95)])
    check(outcome.panoramas.count == 1 && outcome.panoramas[0].members.count == 3 && outcome.loose.isEmpty,
          "Three overlapping photos join into one")
    if let panorama = outcome.panoramas.first {
        let error = placementError(panorama, cameras: cameras, indices: indices)
        print("INFO  three: placement error median \(String(format: "%.2f", error.median)) px, 95% \(String(format: "%.2f", error.worst)) px over \(error.count) points")
        check(error.median < 2 && error.worst < 5, "Three photos land where they belong (median under 2 px)")
        check(panorama.width > 1800 && panorama.height > 500, "Three photos: the joined picture is wider than one photo and not cropped to a strip")
    }
}

// 2. Six photos round a wide turn (about 210°), given out of order: has to go round, not flat.
do {
    let yaws = [-1.3, -0.78, -0.26, 0.26, 0.78, 1.3]
    let cameras = yaws.enumerated().map { Camera(yaw: $1, pitch: $0 % 2 == 0 ? 0.02 : -0.02, roll: 0) }
    let shuffled = [3, 0, 5, 1, 4, 2].map { cameras[$0] }
    let (outcome, indices) = run("wide", shuffled)
    check(outcome.panoramas.count == 1 && outcome.panoramas[0].members.count == 6, "Six photos of a wide turn, out of order, join into one")
    if let panorama = outcome.panoramas.first {
        check(panorama.round, "A wide turn is drawn round (on a cylinder), not flat")
        let error = placementError(panorama, cameras: shuffled, indices: indices)
        print("INFO  wide: placement error median \(String(format: "%.2f", error.median)) px, 95% \(String(format: "%.2f", error.worst)) px over \(error.count) points")
        check(error.median < 3 && error.worst < 8, "Wide turn: photos land where they belong (median under 3 px)")
        check(Double(panorama.width) > 2.5 * Double(panorama.height), "Wide turn: the joined picture is a wide strip")
    }
}

// 3. Two that overlap plus a photo of somewhere else: the stranger stays on its own.
do {
    let cameras = [Camera(yaw: 1.0, pitch: 0, roll: 0), Camera(yaw: 1.45, pitch: 0.02, roll: 0)]
    let (outcome, _) = run("stranger", cameras, strangers: [1])
    check(outcome.panoramas.count == 1 && outcome.panoramas[0].members == [0, 2] && outcome.loose == [1],
          "A photo of somewhere else is left on its own")
}

// 4. Photos that do not overlap at all: nothing joined, all left on their own.
do {
    let cameras = [Camera(yaw: -2.0, pitch: 0, roll: 0), Camera(yaw: 0.2, pitch: 0, roll: 0)]
    let (outcome, _) = run("apart", cameras)
    check(outcome.panoramas.isEmpty && outcome.loose == [0, 1], "Photos that do not overlap are not joined")
}

// 5. Portrait photos, one turned up (pitch) to form a two-row grid.
do {
    var cameras: [Camera] = []
    for (yaw, pitch) in [(-0.35, -0.25), (0.05, -0.25), (-0.35, 0.2), (0.05, 0.2)] {
        var camera = Camera(yaw: yaw, pitch: pitch, roll: 0)
        camera.width = 900; camera.height = 1200; camera.focal = 950
        cameras.append(camera)
    }
    let (outcome, indices) = run("grid", cameras)
    check(outcome.panoramas.count == 1 && outcome.panoramas[0].members.count == 4, "Four portrait photos in two rows join into one")
    if let panorama = outcome.panoramas.first {
        let error = placementError(panorama, cameras: cameras, indices: indices)
        print("INFO  grid: placement error median \(String(format: "%.2f", error.median)) px, 95% \(String(format: "%.2f", error.worst)) px over \(error.count) points")
        check(error.median < 2.5 && error.worst < 6, "Grid: photos land where they belong")
    }
}

print(failures == 0 ? "All stitch tests passed" : "\(failures) stitch tests failed")
exit(failures == 0 ? 0 : 1)
