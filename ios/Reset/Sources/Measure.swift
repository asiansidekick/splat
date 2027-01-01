import ARKit
import CoreImage
import SceneKit
import SwiftUI
import Vision
import simd

/// Dimensioning and notes in the room (Phil, 2026-10-30): drag a line across something, or aim the
/// middle of the screen and tap + at each end, and the line stays in the room with a size on it.
/// The phone's own reading is only a guess ("~"); a large pop-out asks for the real length, which
/// is what the line then shows. Notes are comic-book bubbles that can sit on a surface or in mid-air,
/// at the crosshair or where a finger is held down, and be moved later. All saved with the reference.
@MainActor
final class Measurer: NSObject, ObservableObject, UIGestureRecognizerDelegate {
    @Published var active = false {
        didSet { if active != oldValue { activeChanged() } }
    }
    @Published private(set) var measurements: [RoomMeasurement] = []
    @Published private(set) var notes: [RoomNote] = []
    @Published private(set) var removed: [UUID] = []
    /// Where the crosshair meets the room, nil when it is on nothing.
    @Published private(set) var cursor: SIMD3<Float>?
    /// Whether the crosshair's distance comes from LiDAR or only from ARKit's estimated surfaces,
    /// which can be well out; shown under the reading.
    @Published private(set) var fromLiDAR = false
    /// The crosshair sits on a surface ARKit has found (steady), not on one frame's LiDAR depth.
    private var onFoundSurface = false
    private var loggedFound: Bool?
    /// The LiDAR depth of the last second and a half, agreed between frames (ARKit finds no surfaces on Phil's phone).
    let fusion = DepthFusion()
    /// Surfaces from the points ARKit tracks in the picture: no LiDAR needed, and they move with the picture.
    let pictureSurface = PointSurface()
    private var crosshairSource = ""
    private var loggedCrosshairSource = ""
    private var lastSourceLog = Date.distantPast

    /// Two readings of the same place within 15 % of each other's distance from the camera. Build 1231 on Phil's
    /// phone: frames "agreed" on 0.84 m where this frame said 1.26 m, and the line was drawn far too short.
    static func agrees(_ p: SIMD3<Float>, _ q: SIMD3<Float>, _ frame: ARFrame) -> Bool {
        let inverse = frame.camera.transform.inverse
        let dp = -(inverse * SIMD4(p, 1)).z, dq = -(inverse * SIMD4(q, 1)).z
        return dp > 0.1 && dq > 0.1 && abs(dp - dq) / dq < 0.15
    }
    private var onFused = false
    private var loggedFused: Bool?
    /// A line being drawn with a finger, both ends read from one camera frame.
    struct DragLine: Equatable {
        var a: SIMD3<Float>
        var b: SIMD3<Float>
    }
    @Published private(set) var drag: DragLine?
    /// What the large pop-out is asking for: a line's real length, or a note's text (nil = a new one).
    enum Entry: Hashable {
        case length(UUID)
        case note(UUID?)
    }
    @Published private(set) var entry: Entry?
    /// A line drawn on a photo with no depth, waiting for its real length to set the photo's scale.
    @Published private(set) var scaleRequest: UUID?
    /// The result: the depth (metres) that makes that line the length typed, and the length.
    @Published private(set) var scaleResult: (id: UUID, depth: Float, metres: Float)?
    /// Where a new note goes when it was started by holding a finger down; nil = at the crosshair.
    private var noteSpot: SIMD3<Float>?
    /// The note being carried: it follows the crosshair until dropped.
    @Published private(set) var moving: UUID?
    /// How far ahead a note hangs in mid-air when the crosshair is on nothing.
    private var airDistance: Float = 1
    /// How big dimension and note text is drawn; pinch while measuring to change it.
    @Published private(set) var textScale = UserDefaults.standard.object(forKey: "measureTextScale") as? Float ?? 3
    /// What the last drag was made of, written to the log when the line is kept so a wrong length
    /// can be traced to the depth, the mapping or the pose.
    private var dragDetail = ""
    private var dragView: ARSCNView?
    private var dragLocation: CGPoint?
    private var dragFinger: CGPoint = .zero
    private var dragSamples: [DragLine] = []
    private var dragSampleTime: TimeInterval = 0
    private var planeNote = ""
    /// How fast the phone is moving (cm/s, smoothed): the depth map lags a moving phone.
    private var phoneSpeed: Float = 0
    private var lastSpeedTime: TimeInterval = 0
    private var lastSpeedPosition = SIMD3<Float>.zero
    private var dragPlane: (point: SIMD3<Float>, normal: SIMD3<Float>)?
    private var lastCarryLog = Date.distantPast
    private weak var gestureView: ARSCNView?
    /// The sheet the A4 check found, in screen points, shown for a few seconds so it can be seen to be the right one.
    @Published private(set) var paperQuad: [CGPoint] = []
    private var dragTooClose = false
    /// The depth and ARKit disagree, or the room is too dark for the LiDAR: the length is a guess.
    private var dragDoubtful = false
    private var grabTyped: Float?
    private var lastCursorTime = Date.distantPast
    /// Where the finger is, the point it is aiming at above it, and where the corner snap put
    /// that point, all in screen points, so the aim can be drawn where it can be seen.
    struct Pointer: Equatable {
        var finger: CGPoint
        var aim: CGPoint
        var landed: CGPoint
        var start: CGPoint
    }
    @Published private(set) var pointer: Pointer?
    /// The line is marked right under the finger (Phil, 2026-10-31); what the finger hides shows in the loupe.
    static let aimOffset: CGFloat = 0
    /// A magnified picture of what is under the finger while a line is dragged.
    @Published private(set) var loupe: UIImage?
    static let loupeSize: CGFloat = 112
    static let loupeZoom: CGFloat = 3
    private static let ciContext = CIContext()
    /// The crosshair is nearer than the LiDAR can read.
    @Published private(set) var tooClose = false
    private var drawStart: CGPoint = .zero
    private var loggedSource: Bool?
    /// Why there is no distance when tracking isn't ready, shown in place of the reading.
    @Published private(set) var trackingNote: String?
    /// A short result shown under the crosshair for a few seconds (the A4 check).
    @Published private(set) var notice: String?
    private var loggedNote: String?
    /// The first end of the line being drawn.
    @Published private(set) var start: SIMD3<Float>?
    /// Bumped when the person adds or deletes something, so the reference is saved.
    @Published private(set) var revision = 0
    /// Tape mode: the next line dragged lies along a tape measure, and asks how long it is.
    @Published var tapeMode = false
    /// The line that was drawn along a tape, so its window asks for the tape's length.
    @Published private(set) var tapeLine: UUID?
    /// How much the phone's depth readings are stretched to agree with a real length typed in
    /// against a tape measure (Phil, 2026-10-31). 1 = as read.
    @Published private(set) var calibration = Measurer.depthScale
    /// Why the last tape calibration was refused, for the length card.
    private(set) var lastProblem: String?
    /// Place line ends with ARKit's own surface raycast, the way Apple's Measure does (Phil,
    /// 2026-11-05), falling back to the LiDAR depth where ARKit finds no surface or disagrees with it.
    static var useRaycast: Bool { UserDefaults.standard.object(forKey: "measureRaycast") as? Bool ?? true }

    /// The tape or A4 correction, stretching lengths (never positions). A saved value outside 0.5 to 2 is a bad
    /// calibration (build 168 saved ×0.30 from a mistyped tape length) and is dropped.
    static var depthScale: Float = {
        let saved = UserDefaults.standard.object(forKey: "measureDepthScale") as? Float ?? 1
        // Build 1221: tightened to 0.8 to 1.25, the same as learning from typed lengths. A ×0.59 saved on
        // 2026-11-08 was shrinking every line by 40 %.
        return (0.8...1.25).contains(saved) ? saved : 1
    }()

    /// The real/measured ratios of the last typed lengths (up to five), whose median is the correction.
    static var ratios: [Float] = UserDefaults.standard.array(forKey: "measureRatios") as? [Float] ?? [] {
        didSet { UserDefaults.standard.set(ratios, forKey: "measureRatios") }
    }

    /// A new line, carrying the correction in force now.
    static func makeLine(a: [Float], b: [Float]) -> RoomMeasurement {
        var line = RoomMeasurement(a: a, b: b, created: Date())
        if depthScale != 1 { line.scale = depthScale }
        return line
    }
    /// The line or note tapped, ready to delete on its own.
    @Published private(set) var selected: UUID? {
        didSet { if selected != oldValue { rebuild() } }
    }
    @Published var showAxes = UserDefaults.standard.object(forKey: "measureAxes2") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(showAxes, forKey: "measureAxes2")
            rebuild()
        }
    }

    let session: ARSession
    /// Each mark rides on an ARKit anchor once the phone is tracking, so when ARKit corrects its
    /// map the marks move with the room instead of floating (Phil, 2026-10-31).
    private var anchored: [UUID: (anchor: ARAnchor, rest: simd_float4x4, point: SIMD3<Float>, added: Date)] = [:]
    private var anchorPoints: [UUID: SIMD3<Float>] = [:]
    private var followTimer: Timer?
    private var lastMarkCheck: TimeInterval = 0
    /// The end of a line picked up by holding a finger on it, while the finger carries it.
    private var grab: (id: UUID, end: Int)?
    private var grabMoved = false
    /// The drag that follows the hold belongs to the carried end, not to a new line.
    private var panSuppressed = false
    /// What is remembered of the picture at each end of a line drawn this session, to find it again.
    private struct EndTrack {
        var patch: [Float]
        var origin: SIMD3<Float>
        var direction: SIMD3<Float>
        var depth: Float
        var first: Float = 0
        var matches = 0
        var misses = 0
        var reported = false
        /// The flat surface the line was drawn on (a point on it and its normal), when the depth under it was flat.
        var plane: (point: SIMD3<Float>, normal: SIMD3<Float>)?
        var shifted = false
        /// When the remembered picture was last renewed from a newer view of the same spot.
        var refreshedAt: TimeInterval = 0
        /// The picture as it was when the line was drawn, kept for finding the spot again after it has been lost.
        var original: [Float] = []
    }
    private var tracks: [String: EndTrack] = [:]
    /// Each held line's length, kept while its ends follow the picture, so holding never stretches or shrinks it.
    private var restLength: [UUID: Float] = [:]
    private var lastRefine: TimeInterval = 0
    private var refinedAt: Date?
    private static let patchHalf = 12
    private static let searchRadius = 16
    /// Marks only ride on ARKit anchors when this is on; they were seen not to move, so it is off.
    private static let anchoring = false
    private var lastCameraPosition: (time: TimeInterval, position: SIMD3<Float>)?
    private let root = SCNNode()
    private let preview = SCNNode()
    private var timer: Timer?

    static let lineColour = UIColor(red: 1, green: 0.84, blue: 0.1, alpha: 1)
    static let noteColour = UIColor(red: 1, green: 0.55, blue: 0.15, alpha: 1)
    static let pickedColour = UIColor(red: 1, green: 0.25, blue: 0.25, alpha: 1)

    init(session: ARSession, parent: SCNNode) {
        self.session = session
        super.init()
        root.name = "measurements"
        parent.addChildNode(root)
        parent.addChildNode(preview)
        followTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { self.followAnchors() }
        }
    }

    /// Keeps each mark on its anchor: made once the phone is tracking normally, followed as ARKit
    /// refines its map, and dropped back to plain room coordinates if the session was reset.
    private func followAnchors() {
        if let frame = session.currentFrame, frame.timestamp > lastSpeedTime {
            let t = frame.camera.transform.columns.3
            let position = SIMD3(t.x, t.y, t.z)
            if lastSpeedTime > 0 {
                let instant = simd_distance(position, lastSpeedPosition) / Float(max(frame.timestamp - lastSpeedTime, 0.001)) * 100
                phoneSpeed = phoneSpeed * 0.6 + instant * 0.4
            }
            lastSpeedTime = frame.timestamp
            lastSpeedPosition = position
        }
        refineTracks()
        scaleLabels(root)
        scaleLabels(preview)
        guard Measurer.anchoring else { return }
        let frame = session.currentFrame
        var live: [UUID: ARAnchor] = [:]
        for anchor in frame?.anchors ?? [] where anchor.name?.hasPrefix("mark:") == true { live[anchor.identifier] = anchor }
        var tracking = false
        if let camera = frame?.camera, case .normal = camera.trackingState { tracking = true }
        var present = Set<UUID>()
        for node in root.childNodes {
            guard let name = node.name, name.hasPrefix("mark:"), let id = UUID(uuidString: String(name.dropFirst(5))),
                  let point = anchorPoints[id] else { continue }
            present.insert(id)
            if id == moving {
                // A note being carried follows the crosshair in plain room coordinates.
                if let entry = anchored[id] { session.remove(anchor: entry.anchor) }
                anchored[id] = nil
                node.simdTransform = matrix_identity_float4x4
                continue
            }
            if let entry = anchored[id] {
                if simd_distance(entry.point, point) > 0.001 {
                    // The mark moved (a note being carried): anchor it afresh where it is now.
                    session.remove(anchor: entry.anchor)
                    anchored[id] = nil
                    node.simdTransform = matrix_identity_float4x4
                } else if let current = live[entry.anchor.identifier] {
                    node.simdTransform = current.transform * entry.rest.inverse
                } else if Date().timeIntervalSince(entry.added) > 1 {
                    anchored[id] = nil
                    node.simdTransform = matrix_identity_float4x4
                }
            } else if tracking, frame != nil {
                var rest = matrix_identity_float4x4
                rest.columns.3 = SIMD4(point.x, point.y, point.z, 1)
                let anchor = ARAnchor(name: "mark:\(id.uuidString)", transform: rest)
                session.add(anchor: anchor)
                anchored[id] = (anchor, rest, point, Date())
            }
        }
        for (id, entry) in anchored where !present.contains(id) {
            session.remove(anchor: entry.anchor)
            anchored[id] = nil
        }
        // Anchors saved with an old room map come back; they are not ours any more.
        let ours = Set(anchored.values.map { $0.anchor.identifier })
        for (identifier, anchor) in live where !ours.contains(identifier) { session.remove(anchor: anchor) }
    }

    // MARK: Keeping the ends on the picture

    /// Where a point of the room shows in the camera picture (pixels, sensor layout), if it does.
    private static func pixel(of world: SIMD3<Float>, in frame: ARFrame) -> SIMD2<Float>? {
        let local = frame.camera.transform.inverse * SIMD4(world.x, world.y, world.z, 1)
        let z = -local.z
        guard z > 0.05 else { return nil }
        let k = frame.camera.intrinsics
        let size = frame.camera.imageResolution
        let p = SIMD2(k[0][0] * local.x / z + k[2][0], -k[1][1] * local.y / z + k[2][1])
        let margin: Float = 60
        guard p.x > margin, p.y > margin, p.x < Float(size.width) - margin, p.y < Float(size.height) - margin else { return nil }
        return p
    }

    /// The ray out of the camera through a pixel: where it starts and its direction (a unit vector).
    private static func ray(through p: SIMD2<Float>, in frame: ARFrame) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let k = frame.camera.intrinsics
        let t = frame.camera.transform
        let local = SIMD4((p.x - k[2][0]) / k[0][0], -(p.y - k[2][1]) / k[1][1], -1, 0)
        let world = t * local
        return (SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z), simd_normalize(SIMD3(world.x, world.y, world.z)))
    }

    /// Half-size brightness values (each 2 x 2 camera pixels averaged) in a square of `2 * half + 1`
    /// round half-size pixel `centre`.
    private static func lumaGrid(_ frame: ARFrame, centre: SIMD2<Int>, half: Int) -> [Float]? {
        let buffer = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(buffer) >= 1 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let side = 2 * half + 1
        var out = [Float](repeating: 0, count: side * side)
        for j in 0..<side {
            let y = 2 * (centre.y - half + j)
            guard y >= 0, y + 1 < height else { return nil }
            for i in 0..<side {
                let x = 2 * (centre.x - half + i)
                guard x >= 0, x + 1 < width else { return nil }
                let a = Float(bytes[y * rowBytes + x]) + Float(bytes[y * rowBytes + x + 1])
                let b = Float(bytes[(y + 1) * rowBytes + x]) + Float(bytes[(y + 1) * rowBytes + x + 1])
                out[j * side + i] = (a + b) / 4
            }
        }
        return out
    }

    /// Remembers the picture round both ends of a line just drawn, so they can be found again.
    private func startTracking(_ line: RoomMeasurement, plane: (point: SIMD3<Float>, normal: SIMD3<Float>)? = nil) {
        guard let frame = session.currentFrame, case .normal = frame.camera.trackingState else { return }
        restLength[line.id] = simd_distance(line.start, line.end)
        for (end, point) in [line.start, line.end].enumerated() {
            guard let p = Measurer.pixel(of: point, in: frame) else { continue }
            let centre = SIMD2(Int(p.x / 2), Int(p.y / 2))
            guard let patch = Measurer.lumaGrid(frame, centre: centre, half: Measurer.patchHalf) else { continue }
            let mean = patch.reduce(0, +) / Float(patch.count)
            let spread = (patch.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(patch.count)).squareRoot()
            // Plain sand or a flat wall has nothing to hold on to.
            guard spread > 2.0 else { continue }
            let through = Measurer.ray(through: SIMD2(Float(centre.x * 2) + 1, Float(centre.y * 2) + 1), in: frame)
            let depth = simd_dot(point - through.origin, through.direction)
            guard depth > 0.1 else { continue }
            // Not drawn on a flat surface (a laptop on a bed, a prop, a face): hold the end on a plane through it
            // facing the camera it was drawn from. The end then stays under the picture detail it was put on,
            // at the depth the LiDAR gave, instead of trusting the phone's pose alone (which drifts in dim rooms).
            let back = frame.camera.transform.columns.2
            let facing = (point: point, normal: simd_normalize(SIMD3(back.x, back.y, back.z)))
            // Looking well down at it, the thing is nearly always a floor or a table: hold the end on a level plane through
            // it. A plane facing the camera slides the end along the view as the phone walks round, so the picture
            // under it is no longer where the end is and the hold is lost (Phil's 2026-11-08 logs).
            let looksDown = frame.camera.transform.columns.2.y > 0.4  // the camera's back axis points up when it looks down
            let level = (point: point, normal: SIMD3<Float>(0, 1, 0))
            tracks["\(line.id.uuidString):\(end)"] = EndTrack(patch: patch, origin: through.origin, direction: through.direction, depth: depth, first: depth, plane: plane ?? (looksDown ? level : facing), original: patch)
        }
    }

    /// About ten times a second: finds each remembered patch in the newest picture and, once the
    /// phone has moved enough for the two views to tell, moves the line's end along its first ray to
    /// where both views agree it is. The line then stays on the thing it was drawn on, and its
    /// length comes from the phone's own movement rather than the depth map alone.
    /// Off since build 119: Phil's A4 test (2026-10-31) showed the LiDAR right (0.856 m against 0.861 m
    /// by the sheet's size) and the two-view refinement wrong (it shrank the sheet to 24 x 15 cm).
    static let refineDepthFromViews = false

    /// Off since build 1221 (Phil, 2026-11-08): following the picture moved ends 3 to 4 cm and then lost them as the
    /// view turned. Ends now sit on the surface ARKit has found, which needs no following.
    static let movesEndsWithPicture = false

    private func refineTracks() {
        guard Measurer.movesEndsWithPicture else { return }
        guard Measurer.refineDepthFromViews || tracks.values.contains(where: { $0.plane != nil }) else { return }
        if let at = refinedAt, Date().timeIntervalSince(at) > 1.5 {
            refinedAt = nil
            revision += 1  // saves the refined line
        }
        guard !tracks.isEmpty, let frame = session.currentFrame, frame.timestamp - lastRefine > 0.1,
              case .normal = frame.camera.trackingState else { return }
        lastRefine = frame.timestamp
        var changedAny = false
        // How far each line's tracked end was moved to follow the picture this time, for the other end to share.
        var carried: [UUID: SIMD3<Float>] = [:]
        // A length changed by hand (an end dragged) becomes the new length to keep.
        for (id, rest) in restLength {
            guard let i = measurements.firstIndex(where: { $0.id == id }) else { restLength[id] = nil; continue }
            let d = simd_distance(measurements[i].start, measurements[i].end)
            if abs(d - rest) > 0.0005 { restLength[id] = d }
        }
        let side = 2 * Measurer.patchHalf + 1
        let grid = side + 2 * Measurer.searchRadius
        for (key, var track) in tracks {
            let parts = key.split(separator: ":")
            guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), let end = Int(parts[1]),
                  let index = measurements.firstIndex(where: { $0.id == id }) else {
                tracks[key] = nil
                continue
            }
            let current = end == 0 ? measurements[index].start : measurements[index].end
            let point = track.plane != nil ? current : track.origin + track.direction * track.depth
            guard let p = Measurer.pixel(of: point, in: frame) else { continue }
            let centre = SIMD2(Int(p.x / 2), Int(p.y / 2))
            // The renewed picture first; when that fails (a quick turn of the phone), the original one, which can
            // find the spot again once the view comes back.
            var found: (dx: Int, dy: Int, score: Float)?
            if let window = Measurer.lumaGrid(frame, centre: centre, half: grid / 2) {
                for candidate in [track.patch, track.original] where candidate.count == side * side {
                    if let hit = FeatureTrack.find(patch: candidate, patchSize: side, in: window, gridSize: grid, radius: Measurer.searchRadius),
                       hit.score > 0.72 {
                        found = hit
                        break
                    }
                }
            }
            guard let hit = found else {
                track.misses += 1
                tracks[key] = track
                continue
            }
            track.matches += 1
            // The floor looks different as the phone moves round it, so a spot that is still found but no longer a
            // near-perfect match is remembered afresh from this view. Otherwise the end loses it for good once the
            // phone has moved (Phil's 2026-11-08 log: matches stopped and misses climbed after about 3 seconds).
            if hit.score < 0.92, frame.timestamp - track.refreshedAt > 0.4,
               let fresh = Measurer.lumaGrid(frame, centre: SIMD2(centre.x + hit.dx, centre.y + hit.dy), half: Measurer.patchHalf) {
                track.patch = fresh
                track.refreshedAt = frame.timestamp
            }
            let matched = SIMD2(Float((centre.x + hit.dx) * 2) + 1, Float((centre.y + hit.dy) * 2) + 1)
            let second = Measurer.ray(through: matched, in: frame)
            if let plane = track.plane {
                // Drawn on a flat surface: the end is where the ray through the matched spot meets that
                // surface, so it stays on the thing it was put on without trusting a second depth.
                let facing = simd_dot(second.direction, plane.normal)
                guard abs(facing) > 0.17 else { continue }
                let t = simd_dot(plane.point - second.origin, plane.normal) / facing
                guard t > 0.1, t < 6 else { continue }
                let moved = second.origin + second.direction * t
                if simd_distance(moved, current) < 0.5 {
                    if end == 0 { measurements[index].a = array(moved) } else { measurements[index].b = array(moved) }
                    carried[id] = moved - current
                    if !track.shifted, simd_distance(moved, current) > 0.03 {
                        track.shifted = true
                        Diagnostics.log(String(format: "Line end %d held on its surface: moved %.1f cm to follow the picture, %d matches, %d misses",
                                               end, simd_distance(moved, current) * 100, track.matches, track.misses))
                    }
                    changedAny = true
                }
                tracks[key] = track
                continue
            }
            if let along = FeatureTrack.depthAlong(o1: track.origin, d1: track.direction, o2: second.origin, d2: second.direction,
                                                   minAngle: 0.05, maxGap: 0.05),
               along > track.depth * 0.25, along < track.depth * 4 {
                track.depth = track.depth * 0.8 + along * 0.2
                if !track.reported, abs(track.depth - track.first) > track.first * 0.15 {
                    track.reported = true
                    Diagnostics.log(String(format: "Line end %d refined from two views: %.2f m (depth map) to %.2f m, %d matches, %d misses",
                                           end, track.first, track.depth, track.matches, track.misses))
                }
                let moved = track.origin + track.direction * track.depth
                if end == 0 { measurements[index].a = array(moved) } else { measurements[index].b = array(moved) }
                changedAny = true
            }
            tracks[key] = track
        }
        // An end with nothing to hold on to (a plain mat or floor) rides along with the other end of its line, so
        // the whole line follows the picture instead of one end floating (Phil, 2026-11-08, build 1209 log).
        for (id, shift) in carried {
            guard let i = measurements.firstIndex(where: { $0.id == id }) else { continue }
            let hasA = tracks["\(id.uuidString):0"] != nil, hasB = tracks["\(id.uuidString):1"] != nil
            guard hasA != hasB, simd_length(shift) < 0.3 else { continue }
            if hasA {
                measurements[i].b = array(measurements[i].end + shift)
            } else {
                measurements[i].a = array(measurements[i].start + shift)
            }
        }
        if changedAny {
            // Holding the ends to the picture must not change the length: put them back to it about the middle.
            for (id, rest) in restLength {
                guard let i = measurements.firstIndex(where: { $0.id == id }),
                      tracks["\(id.uuidString):0"] != nil, tracks["\(id.uuidString):1"] != nil else { continue }
                let a = measurements[i].start, b = measurements[i].end
                let d = simd_distance(a, b)
                guard d > 0.001, abs(d - rest) > 0.0005 else { continue }
                let middle = (a + b) / 2, along = (b - a) / d
                measurements[i].a = array(middle - along * rest / 2)
                measurements[i].b = array(middle + along * rest / 2)
            }
            refinedAt = Date()
            rebuild()
            updatePreview()
        }
    }

    /// Every couple of seconds, logs where the newest line's ends sit against the depth the phone
    /// reads there now: a growing gap means the marks are drifting, a gap from the start means
    /// they were placed wrong.
    private var lastHealth: TimeInterval = 0

    /// Every 3 s while measuring: what ARKit itself has found. Build 1221 showed ARKit's raycasts never hit a
    /// surface on Phil's phone (all 72 tries in his logs), so this says whether it finds planes or points at all.
    private func logARKitHealth(_ frame: ARFrame) {
        guard frame.timestamp - lastHealth > 3 else { return }
        lastHealth = frame.timestamp
        let planes = frame.anchors.compactMap { $0 as? ARPlaneAnchor }
        let level = planes.filter { $0.alignment == .horizontal }.count
        let points = frame.rawFeaturePoints?.points.count ?? -1
        let mapping: String
        switch frame.worldMappingStatus {
        case .notAvailable: mapping = "not available"
        case .limited: mapping = "limited"
        case .extending: mapping = "extending"
        case .mapped: mapping = "mapped"
        @unknown default: mapping = "?"
        }
        let centre = CGPoint(x: 0.5, y: 0.5)
        func hits(_ target: ARRaycastQuery.Target) -> String {
            let query = frame.raycastQuery(from: centre, allowing: target, alignment: .any)
            guard let hit = session.raycast(query).first else { return "none" }
            let p = frame.camera.transform.inverse * hit.worldTransform.columns.3
            return String(format: "%.2f m", -p.z)
        }
        let depth = Measurer.depthPoint(frame).map { p -> String in
            let q = frame.camera.transform.inverse * SIMD4(p.x, p.y, p.z, 1)
            return String(format: "%.2f m", -q.z)
        } ?? "none"
        let biggest = planes.map { $0.planeExtent.width * $0.planeExtent.height }.max() ?? 0
        let running = session.configuration as? ARWorldTrackingConfiguration
        let config = running.map { "config planes \($0.planeDetection.rawValue), depth \($0.frameSemantics.contains(.sceneDepth)), video \(Int($0.videoFormat.imageResolution.width))x\(Int($0.videoFormat.imageResolution.height))@\($0.videoFormat.framesPerSecond)" } ?? "config not world tracking: \(String(describing: session.configuration))"
        Diagnostics.log(config)
        Diagnostics.log(String(format: "ARKit: %ld planes (%ld level, biggest %.2f m2), %ld feature points, map %@, anchors %ld; at the crosshair found surface %@, estimated %@, LiDAR %@",
                               planes.count, level, biggest, points, mapping, frame.anchors.count, hits(.existingPlaneGeometry), hits(.estimatedPlane), depth))
    }

    private func logMarkCheck(_ frame: ARFrame) {
        guard frame.timestamp - lastMarkCheck > 2, let mark = measurements.last, let depth = Measurer.depth(of: frame) else { return }
        lastMarkCheck = frame.timestamp
        let shift = root.childNodes.first { $0.name == "mark:\(mark.id.uuidString)" }?.simdTransform ?? matrix_identity_float4x4
        let inverse = frame.camera.transform.inverse
        let k = frame.camera.intrinsics
        let size = frame.camera.imageResolution
        var parts: [String] = []
        for (label, p) in [("A", mark.start), ("B", mark.end)] {
            let world = shift * SIMD4(p.x, p.y, p.z, 1)
            let local = inverse * world
            let z = -local.z
            guard z > 0.05 else { parts.append("\(label) behind the camera"); continue }
            let nx = (k[0][0] * local.x / z + k[2][0]) / Float(size.width)
            let ny = (-k[1][1] * local.y / z + k[2][1]) / Float(size.height)
            guard (0...1).contains(nx), (0...1).contains(ny),
                  let surface = DepthMap.sample(depth.values, width: depth.width, height: depth.height, x: Int(nx * Float(depth.width)), y: Int(ny * Float(depth.height))) else {
                parts.append("\(label) off screen or no depth")
                continue
            }
            parts.append(String(format: "%@ z %.2f m, depth there now %.2f m (%+.0f cm)", label, z, surface, (z - surface) * 100))
        }
        let anchoredNow = anchored[mark.id] != nil
        // How far ARKit has moved the anchor since it was made, how the phone is tracking, and how fast it moves
        // (depth lags a moving phone, so readings taken while it moves mean little).
        let moved = simd_length(SIMD3(shift.columns.3.x, shift.columns.3.y, shift.columns.3.z)) * 100
        let position = frame.camera.transform.columns.3
        var speed: Float = 0
        if let last = lastCameraPosition, frame.timestamp > last.time {
            speed = simd_distance(SIMD3(position.x, position.y, position.z), last.position) / Float(frame.timestamp - last.time) * 100
        }
        lastCameraPosition = (frame.timestamp, SIMD3(position.x, position.y, position.z))
        let held = [0, 1].map { end -> String in
            guard let t = tracks["\(mark.id.uuidString):\(end)"] else { return "no track" }
            return "\(t.matches) matched/\(t.misses) missed\(t.plane != nil ? "" : ", free")"
        }.joined(separator: " | ")
        Diagnostics.log("Mark check: held to the picture: \(held); \(parts.joined(separator: "; ")), \(anchoredNow ? "anchored" : "not anchored") (moved \(String(format: "%.1f", moved)) cm), tracking \(Measurer.reason(frame.camera.trackingState).isEmpty ? "normal" : Measurer.reason(frame.camera.trackingState)), phone \(String(format: "%.0f", speed)) cm/s, age \(Int(Date().timeIntervalSince(mark.created))) s")
    }

    /// While measuring, a tap on a line, its length or a note picks it; a tap elsewhere lets go.
    func attachGestures(to view: ARSCNView) {
        gestureView = view
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        view.addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDraw(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        view.addGestureRecognizer(pinch)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
        hold.minimumPressDuration = 0.6
        hold.delegate = self
        view.addGestureRecognizer(hold)
    }

    /// Pinch to make the dimension and note text bigger or smaller.
    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard active else { return }
        textScale = min(max(textScale * Float(gesture.scale), 0.4), 5)
        gesture.scale = 1
        rebuild()
        updatePreview()
        if gesture.state == .ended { UserDefaults.standard.set(textScale, forKey: "measureTextScale") }
    }

    /// Holding a finger down on an end of a line picks that end up: drag it to where it belongs and
    /// let go. Holding anywhere else puts a note right there, on the surface under the finger or in mid-air.
    @objc private func handleHold(_ gesture: UILongPressGestureRecognizer) {
        guard let view = gesture.view as? ARSCNView else { return }
        let location = gesture.location(in: view)
        switch gesture.state {
        case .began:
            guard active, moving == nil, entry == nil else { return }
            let nearest = nearestEndDistance(to: location, in: view)
            Diagnostics.log(String(format: "Hold at %.0f,%.0f: nearest line end %@, tracking %@", location.x, location.y,
                                   nearest.map { String(format: "%.0f pt away", $0) } ?? "none on screen",
                                   session.currentFrame.map { "\($0.camera.trackingState)" } ?? "no frame"))
            if let picked = lineEnd(near: location, in: view) {
                grab = picked
                grabMoved = false
                selected = picked.id
                tracks["\(picked.id.uuidString):\(picked.end)"] = nil
                Haptics.tap()
                carry(to: location, in: view)
                return
            }
            var spot: SIMD3<Float>?
            if let frame = session.currentFrame, case .normal = frame.camera.trackingState, let depth = Measurer.depth(of: frame) {
                spot = Measurer.point(in: frame, depth: depth, at: location, view: view)
            }
            if spot == nil {
                let near = view.unprojectPoint(SCNVector3(Float(location.x), Float(location.y), 0))
                let far = view.unprojectPoint(SCNVector3(Float(location.x), Float(location.y), 1))
                let direction = simd_normalize(SIMD3(far.x - near.x, far.y - near.y, far.z - near.z))
                spot = SIMD3(near.x, near.y, near.z) + direction * airDistance
            }
            noteSpot = spot
            Haptics.tap()
            entry = .note(nil)
        case .changed:
            if grab != nil { carry(to: location, in: view) }
        case .ended, .cancelled, .failed:
            dropEnd()
        default:
            break
        }
    }

    /// How far the nearest line end shows from a place on the screen (any distance), for the log.
    private func nearestEndDistance(to p: CGPoint, in view: ARSCNView) -> CGFloat? {
        var best: CGFloat?
        for line in measurements {
            for point in [line.start, line.end] {
                let shown = view.projectPoint(SCNVector3(point.x, point.y, point.z))
                guard shown.z > 0, shown.z < 1 else { continue }
                let d = hypot(CGFloat(shown.x) - p.x, CGFloat(shown.y) - p.y)
                best = min(best ?? d, d)
            }
        }
        return best
    }

    /// The end of a line nearest a place on the screen, if one is within reach of a finger.
    private func lineEnd(near p: CGPoint, in view: ARSCNView) -> (id: UUID, end: Int)? {
        var best: (id: UUID, end: Int, distance: CGFloat)?
        for line in measurements {
            for (end, point) in [line.start, line.end].enumerated() {
                let shown = view.projectPoint(SCNVector3(point.x, point.y, point.z))
                guard shown.z > 0, shown.z < 1 else { continue }
                let d = hypot(CGFloat(shown.x) - p.x, CGFloat(shown.y) - p.y)
                if d < 48, d < (best?.distance ?? .infinity) { best = (line.id, end, d) }
            }
        }
        return best.map { ($0.id, $0.end) }
    }

    /// Moves the carried end to the surface under the finger (and its sharp corner, if one is near).
    private func carry(to location: CGPoint, in view: ARSCNView) {
        guard let g = grab, let index = measurements.firstIndex(where: { $0.id == g.id }) else { return }
        guard let frame = session.currentFrame, let depth = Measurer.depth(of: frame),
              let hit = Measurer.locate(in: frame, depth: depth, at: location, view: view, snap: true) else {
            if Date().timeIntervalSince(lastCarryLog) > 1 {
                lastCarryLog = Date()
                Diagnostics.log("Carrying a line end: no depth or frame at the finger, end not moved")
            }
            return
        }
        if g.end == 0 { measurements[index].a = array(hit.point) } else { measurements[index].b = array(hit.point) }
        // A length typed before the end was moved is the truth the new position is checked against.
        if !grabMoved { grabTyped = measurements[index].typed }
        measurements[index].typed = nil
        grabMoved = true
        let other = g.end == 0 ? measurements[index].end : measurements[index].start
        let shown = view.projectPoint(SCNVector3(other.x, other.y, other.z))
        loupe = Measurer.loupeImage(frame: frame, at: location, view: view)
        pointer = Pointer(
            finger: location, aim: location,
            landed: Measurer.screenPoint(of: hit.normalized, frame: frame, view: view),
            start: shown.z > 0 && shown.z < 1 ? CGPoint(x: CGFloat(shown.x), y: CGFloat(shown.y)) : location)
        rebuild()
    }

    /// Lets go of the carried end: the line is saved where it was put, and its length is the phone's
    /// own reading again until a real length is typed.
    private func dropEnd() {
        guard let g = grab else { return }
        grab = nil
        pointer = nil
        loupe = nil
        selected = nil
        if grabMoved, let index = measurements.firstIndex(where: { $0.id == g.id }) {
            measurements[index].edited = Date()
            Haptics.success()
            Diagnostics.log("Line end \(g.end) moved by hand: now \(Measurer.text(measurements[index].measured))")
            // The end sits on a freshly read surface point. If a real length had been typed, the new reading against
            // it improves the correction for later lines, and this line takes it too.
            if let typed = grabTyped {
                learn(from: g.id, metres: typed)
                if Measurer.depthScale != 1, let i = measurements.firstIndex(where: { $0.id == g.id }) { measurements[i].scale = Measurer.depthScale }
            }
            grabTyped = nil
            changed()
            startTracking(measurements[index])
        } else {
            rebuild()
        }
    }

    /// Moves one end of a line to a place worked out elsewhere (a saved frame, in the review screen).
    func moveEnd(_ id: UUID, end: Int, to point: SIMD3<Float>) {
        guard let index = measurements.firstIndex(where: { $0.id == id }) else { return }
        if end == 0 { measurements[index].a = array(point) } else { measurements[index].b = array(point) }
        measurements[index].typed = nil
        measurements[index].edited = Date()
        Haptics.success()
        changed()
    }

    func askLength(_ id: UUID) { entry = .length(id) }

    func askNote(editing id: UUID? = nil) {
        if id == nil { noteSpot = nil }
        entry = .note(id)
    }

    func dismissEntry() {
        entry = nil
        scaleRequest = nil
        tapeLine = nil
        noteSpot = nil
    }

    nonisolated func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer is UIPanGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer || gestureRecognizer is UIPinchGestureRecognizer else { return true }
        return MainActor.assumeIsolated { self.active }
    }

    /// Drag a line across the screen: both ends are read from the same camera frame, so the length
    /// is the LiDAR's own, whatever the phone's tracking is doing. Hold the phone still.
    @objc private func handleDraw(_ gesture: UIPanGestureRecognizer) {
        guard active, let view = gesture.view as? ARSCNView else { return }
        if gesture.state == .began { panSuppressed = grab != nil }
        if panSuppressed {
            if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed { panSuppressed = false }
            return
        }
        let location = gesture.location(in: view)
        switch gesture.state {
        case .began:
            // The pan starts a few points into the drag: the line starts where the finger went down.
            let moved = gesture.translation(in: view)
            drawStart = Measurer.aim(for: CGPoint(x: location.x - moved.x, y: location.y - moved.y), in: view)
            start = nil
            selected = nil
            updateDrag(to: location, in: view)
        case .changed:
            updateDrag(to: location, in: view)
        case .ended:
            updateDrag(to: location, in: view)
            finishDrag(screenLength: hypot(Measurer.aim(for: location, in: view).x - drawStart.x, Measurer.aim(for: location, in: view).y - drawStart.y))
        default:
            endDrag()
        }
    }

    private func endDrag() {
        pointer = nil
        loupe = nil
        drag = nil
        dragLocation = nil
        dragView = nil
        dragSamples = []
        dragTooClose = false
        updatePreview()
    }

    private func updateDrag(to location: CGPoint, in view: ARSCNView) {
        // Moving the finger starts the averaging again; holding it still builds it up.
        let aim = Measurer.aim(for: location, in: view)
        if let last = dragLocation, hypot(last.x - aim.x, last.y - aim.y) > 1.5 { dragSamples = [] }
        dragFinger = location
        dragLocation = aim
        dragView = view
        sampleDrag()
    }

    /// Reads both ends from the newest camera frame and averages the last few, so a hand held
    /// still gives a steadier line than any one frame.
    private func sampleDrag() {
        guard let view = dragView, let location = dragLocation, let frame = session.currentFrame, frame.timestamp != dragSampleTime else { return }
        dragSampleTime = frame.timestamp
        guard case .normal = frame.camera.trackingState, let depth = Measurer.depth(of: frame),
            let a = Measurer.locate(in: frame, depth: depth, at: drawStart, view: view, snap: true),
            let b = Measurer.locate(in: frame, depth: depth, at: location, view: view, snap: true)
        else {
            dragSamples = []
            drag = nil
            pointer = nil
            loupe = nil
            updatePreview()
            return
        }
        loupe = Measurer.loupeImage(frame: frame, at: dragFinger, view: view)
        pointer = Pointer(
            finger: dragFinger, aim: location,
            landed: Measurer.screenPoint(of: b.normalized, frame: frame, view: view),
            start: Measurer.screenPoint(of: a.normalized, frame: frame, view: view))
        var pa = a.point, pb = b.point
        // One plane through the depth under the whole line, when it is mostly flat: both ends then agree.
        let px = Float(depth.width), py = Float(depth.height)
        if let plane = DepthMap.regionPlane(depth.values, width: depth.width, height: depth.height,
                                            from: (Float(a.normalized.x) * px, Float(a.normalized.y) * py),
                                            to: (Float(b.normalized.x) * px, Float(b.normalized.y) * py)),
           plane.inliers >= 0.5,
           let da = plane.depth(x: Float(a.normalized.x) * px, y: Float(a.normalized.y) * py),
           let db = plane.depth(x: Float(b.normalized.x) * px, y: Float(b.normalized.y) * py),
           (0.1...6).contains(da), (0.1...6).contains(db) {
            pa = Measurer.world(in: frame, normalized: a.normalized, metres: da)
            pb = Measurer.world(in: frame, normalized: b.normalized, metres: db)
            planeNote = String(format: ", flat plane %.0f%% of depth, ends %.3f/%.3f m", plane.inliers * 100, da, db)
            // A third point beside the line, to know which way the surface faces.
            let mid = SIMD2(Float(a.normalized.x + b.normalized.x) / 2, Float(a.normalized.y + b.normalized.y) / 2)
            let along = SIMD2(Float(b.normalized.x - a.normalized.x), Float(b.normalized.y - a.normalized.y))
            let side = SIMD2(-along.y, along.x) * (0.1 / max(0.05, simd_length(along)))
            let third = CGPoint(x: Double(mid.x + side.x), y: Double(mid.y + side.y))
            if plane.inliers >= 0.8, let d3 = plane.depth(x: Float(third.x) * px, y: Float(third.y) * py), (0.1...6).contains(d3) {
                let pc = Measurer.world(in: frame, normalized: third, metres: d3)
                let n = simd_cross(pb - pa, pc - pa)
                if simd_length(n) > 1e-6 { dragPlane = (pa, simd_normalize(n)) } else { dragPlane = nil }
            } else { dragPlane = nil }
        } else {
            planeNote = ", no flat plane (own depth at each end)"
            dragPlane = nil
        }
        // First depth from the picture (the network, scaled by the tracked points), then the surface the tracked
        // points lie on, else the recent frames' LiDAR depth agreed: none of them need a working LiDAR but the last.
        if let ga = PictureDepth.shared.point(in: frame, normalized: a.normalized), let gb = PictureDepth.shared.point(in: frame, normalized: b.normalized) {
            let inverse = frame.camera.transform.inverse
            func ahead(_ p: SIMD3<Float>) -> Float { -(inverse * SIMD4(p, 1)).z }
            let fit = PictureDepth.shared.latest
            planeNote += String(format: ", depth from the picture %.3f/%.3f m (LiDAR %.3f/%.3f m), fit %ld points, error %.1f %%", ahead(ga), ahead(gb), ahead(pa), ahead(pb), fit?.points ?? 0, (fit?.error ?? 0) * 100)
            pa = ga
            pb = gb
            dragPlane = nil
        } else if let qa = pictureSurface.point(in: frame, normalized: a.normalized), let qb = pictureSurface.point(in: frame, normalized: b.normalized) {
            let inverse = frame.camera.transform.inverse
            func ahead(_ p: SIMD3<Float>) -> Float { -(inverse * SIMD4(p, 1)).z }
            planeNote += String(format: ", on picture points %ld/%ld, %.3f/%.3f m (LiDAR %.3f/%.3f m)", qa.points, qb.points, ahead(qa.point), ahead(qb.point), ahead(pa), ahead(pb))
            pa = qa.point
            pb = qb.point
            dragPlane = nil
        } else if let fa = fusion.point(in: frame, normalized: a.normalized), let fb = fusion.point(in: frame, normalized: b.normalized),
                  Measurer.agrees(fa.point, pa, frame), Measurer.agrees(fb.point, pb, frame) {
            let inverse = frame.camera.transform.inverse
            func ahead(_ p: SIMD3<Float>) -> Float { -(inverse * SIMD4(p, 1)).z }
            planeNote += String(format: ", agreed over %ld/%ld frames %.3f/%.3f m (this frame %.3f/%.3f m)", fa.frames, fb.frames, ahead(fa.point), ahead(fb.point), ahead(pa), ahead(pb))
            pa = fa.point
            pb = fb.point
            dragPlane = nil
        }
        if Measurer.useRaycast {
            let inverse = frame.camera.transform.inverse
            func along(_ p: SIMD3<Float>) -> Float { -(inverse * SIMD4(p, 1)).z }
            if let fa = Measurer.foundSurfacePoint(frame, session: session, normalized: a.normalized),
               let fb = Measurer.foundSurfacePoint(frame, session: session, normalized: b.normalized) {
                let (da, db) = (along(a.point), along(b.point))
                planeNote += String(format: ", on ARKit's found surface %.3f/%.3f m (LiDAR %.3f/%.3f m)", along(fa), along(fb), da, db)
                pa = fa
                pb = fb
                dragPlane = nil
                dragDoubtful = false
            } else if let ra = Measurer.raycastPoint(frame, session: session, normalized: a.normalized),
               let rb = Measurer.raycastPoint(frame, session: session, normalized: b.normalized) {
                let (da, db, xa, xb) = (along(a.point), along(b.point), along(ra), along(rb))
                let agrees = abs(xa - da) / max(da, 0.1) < 0.35 && abs(xb - db) / max(db, 0.1) < 0.35
                planeNote += String(format: ", ARKit raycast ends %.3f/%.3f m vs depth %.3f/%.3f m, %@", xa, xb, da, db, agrees ? "used" : "disagreed, depth kept")
                if agrees {
                    pa = ra
                    pb = rb
                    dragPlane = nil
                }
                dragDoubtful = !agrees
            } else {
                planeNote += ", ARKit found no surface (depth used)"
                dragDoubtful = false
            }
        }
        // Dark rooms and black or glossy things send the LiDAR's light nowhere: it then reads the wall behind.
        let lux = frame.lightEstimate?.ambientIntensity ?? 1000
        if lux < 300 { dragDoubtful = true }
        planeNote += String(format: ", light %.0f lm%@", lux, dragDoubtful ? ", UNSURE" : "")
        dragSamples.append(DragLine(a: pa, b: pb))
        if dragSamples.count > 8 { dragSamples.removeFirst() }
        let line = DragLine(a: Measurer.median(dragSamples.map(\.a)), b: Measurer.median(dragSamples.map(\.b)))
        drag = line
        let camera = frame.camera.transform.columns.3
        let eye = SIMD3(camera.x, camera.y, camera.z)
        dragTooClose = min(simd_distance(line.a, eye), simd_distance(line.b, eye)) < Measurer.minimumRange
        dragDetail = Measurer.detail(frame: frame, session: session, depth: depth, view: view, from: drawStart, to: location, a: line.a, b: line.b)
            + planeNote + String(format: ", snapped %@/%@, averaged over %ld frames", a.snapped ? "yes" : "no", b.snapped ? "yes" : "no", dragSamples.count)
        updatePreview()
    }

    private func finishDrag(screenLength: CGFloat) {
        defer { endDrag() }
        guard let drag, screenLength > 24, simd_distance(drag.a, drag.b) > 0.005 else { return }
        var line = Measurer.makeLine(a: array(drag.a), b: array(drag.b))
        if dragDoubtful { line.unsure = true }
        measurements.append(line)
        Haptics.success()
        Diagnostics.log("Measured \(Measurer.text(measurements[measurements.count - 1].length)) (drawn on the screen)")
        Diagnostics.log("Drag detail: \(dragDetail)")
        changed()
        startTracking(line, plane: dragPlane)
        if dragDoubtful {
            say("Unsure here: dark, black or shiny. Add light or aim at a lighter surface.")
        }
        if tapeMode {
            tapeMode = false
            tapeLine = line.id
            entry = .length(line.id)
        }
    }

    /// The nearest the LiDAR reads reliably.
    static let minimumRange: Float = 0.25

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard active, moving == nil, let view = gesture.view as? ARSCNView else { return }
        let hits = view.hitTest(gesture.location(in: view), options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
        let picked = hits.lazy.compactMap { Measurer.markID(of: $0.node) }.first
        if picked != nil { Haptics.tap() }
        selected = picked
        // Tapping a dimension or note is how you edit it.
        if let picked { entry = measurements.contains { $0.id == picked } ? .length(picked) : .note(picked) }
    }

    /// The id of the line or note a drawn node belongs to.
    private static func markID(of node: SCNNode) -> UUID? {
        var current: SCNNode? = node
        while let candidate = current {
            if let name = candidate.name, name.hasPrefix("mark:") { return UUID(uuidString: String(name.dropFirst(5))) }
            current = candidate.parent
        }
        return nil
    }

    /// The picked line, if a line (not a note) is picked.
    var selectedMeasurement: RoomMeasurement? {
        measurements.first { $0.id == selected }
    }

    /// Types in a line's real length (nil goes back to what the phone measured).
    func setLength(_ metres: Float?, for id: UUID) {
        guard let index = measurements.firstIndex(where: { $0.id == id }) else { return }
        measurements[index].typed = metres
        measurements[index].edited = Date()
        Diagnostics.log("Measurement edited: measured \(Measurer.text(measurements[index].measured)), shown \(Measurer.text(measurements[index].length))")
        changed()
    }

    /// Every length typed in for a line the phone read with confidence teaches the correction: the
    /// median of the last five real/measured ratios, ignoring any outside 0.8 to 1.25.
    func learn(from id: UUID, metres: Float) {
        guard let line = measurements.first(where: { $0.id == id }), line.unsure != true else { return }
        let raw = simd_distance(line.start, line.end)
        guard raw > 0.05, metres > 0.03 else { return }
        let ratio = metres / raw
        guard (0.8...1.25).contains(ratio) else {
            Diagnostics.log(String(format: "Learn: ratio %.3f (read %.1f cm, typed %.1f cm) is out of range, not used", ratio, raw * 100, metres * 100))
            return
        }
        Measurer.ratios = Array((Measurer.ratios + [ratio]).suffix(5))
        let sorted = Measurer.ratios.sorted()
        let median = sorted[sorted.count / 2]
        Measurer.depthScale = median
        calibration = median
        UserDefaults.standard.set(median, forKey: "measureDepthScale")
        Diagnostics.log(String(format: "Learn: ratio %.3f, last %d ratios, correction now %.3f", ratio, Measurer.ratios.count, median))
    }

    /// Deletes the picked line or note.
    func deleteSelected() {
        guard let id = selected else { return }
        deleteMark(id)
    }

    func deleteMark(_ id: UUID) {
        measurements.removeAll { $0.id == id }
        notes.removeAll { $0.id == id }
        removed.append(id)
        if selected == id { selected = nil }
        entry = nil
        changed()
    }

    /// Shows what a reference has saved.
    func load(measurements: [RoomMeasurement], notes: [RoomNote], removed: [UUID]) {
        self.measurements = measurements
        self.notes = notes
        self.removed = removed
        if let selected, !measurements.contains(where: { $0.id == selected }) && !notes.contains(where: { $0.id == selected }) {
            self.selected = nil
        }
        rebuild()
    }

    /// What the readout under the crosshair says.
    var readout: String {
        if let notice { return notice }
        if let drag { return "~" + Measurer.liveText(simd_distance(drag.a, drag.b)) + (dragTooClose ? " · too close" : dragDoubtful ? " · unsure" : "") }
        if moving != nil { return "Aim where it goes, tap ✓" }
        if selected != nil { return "Edit, move or delete the red one" }
        guard let cursor else { return trackingNote ?? "Aim at a surface" }
        if tooClose { return "Too close: step back a little" }
        if let start { return "~" + Measurer.liveText(simd_distance(start, cursor)) }
        // Phil, 2026-11-08: measuring is for annotating; the phone's sizes are rough, real ones are typed in.
        return measurements.isEmpty && notes.isEmpty ? "Drag a line, or hold to add a note. Sizes are rough: tap one to type the real size." : "Sizes are rough: tap one to type the real size"
    }

    /// Starts a line at the crosshair, or finishes the one started.
    func addPoint() {
        if moving != nil {
            dropNote()
            return
        }
        guard let cursor else {
            Haptics.warning()
            return
        }
        guard let start else {
            start = cursor
            Haptics.tap()
            updatePreview()
            return
        }
        self.start = nil
        guard simd_distance(start, cursor) > 0.005 else {
            updatePreview()
            return
        }
        let line = Measurer.makeLine(a: array(start), b: array(cursor))
        measurements.append(line)
        Haptics.success()
        let camera = session.currentFrame?.camera.transform.columns.3
        let away = camera.map { simd_distance(cursor, SIMD3($0.x, $0.y, $0.z)) }
        Diagnostics.log("Measured \(Measurer.text(measurements[measurements.count - 1].length)) (\(fromLiDAR ? "LiDAR" : "estimated surfaces"), crosshair on \(crosshairSource)), end \(away.map { String(format: "%.2f m", $0) } ?? "?") from the camera")
        changed()
        startTracking(line)
    }

    // MARK: Reviewing saved frames away from the set

    /// Adds a line between two places worked out from a saved frame's depth.
    @discardableResult
    func addLine(from a: SIMD3<Float>, to b: SIMD3<Float>) -> UUID? {
        guard simd_distance(a, b) > 0.005 else { return nil }
        let line = Measurer.makeLine(a: array(a), b: array(b))
        measurements.append(line)
        Haptics.success()
        Diagnostics.log("Measured in a saved frame: \(Measurer.text(line.measured))")
        changed()
        return line.id
    }

    /// Asks for the real length of a line drawn 1 m out on a photo with no depth: it sets the photo's scale.
    func askPlaneScale(_ id: UUID) {
        scaleRequest = id
        entry = .length(id)
    }

    /// The line was drawn 1 m out, so the real length over its length there is how far out the scene really is.
    func finishPlaneScale(_ id: UUID, metres: Float) -> Bool {
        guard let line = measurements.first(where: { $0.id == id }), metres > 0.02 else { return false }
        let raw = simd_distance(line.start, line.end)
        guard raw > 0.001 else { return false }
        scaleRequest = nil
        scaleResult = (id, metres / raw, metres)
        return true
    }

    /// Opens the note window for a note that will go at `spot` in the room.
    func askNote(at spot: SIMD3<Float>) {
        noteSpot = spot
        Haptics.tap()
        entry = .note(nil)
    }

    /// Picks a line or note and opens its window, as tapping it in the room does.
    func open(_ id: UUID) {
        guard measurements.contains(where: { $0.id == id }) || notes.contains(where: { $0.id == id }) else { return }
        Haptics.tap()
        selected = id
        entry = measurements.contains { $0.id == id } ? .length(id) : .note(id)
    }

    func deselect() { selected = nil }

    /// Takes the real length typed for a line (say, against a tape measure laid in the scene) as
    /// the truth: later readings are stretched by the same ratio. Returns false if it can't be used.
    @discardableResult
    func calibrate(_ id: UUID, to metres: Float) -> Bool {
        lastProblem = nil
        guard let line = measurements.first(where: { $0.id == id }), line.measured > 0.03, metres > 0.03 else {
            lastProblem = "That line or length is too short to calibrate with."
            return false
        }
        let raw = simd_distance(line.start, line.end)
        let scale = metres / raw
        // Far from what the phone read means a mistyped length or unit (a bare number is centimetres), not a bias.
        guard (0.8...1.25).contains(scale) else {
            Diagnostics.log(String(format: "Calibration refused: read %.1f cm, typed %.1f cm, ratio %.3f", raw * 100, metres * 100, scale))
            lastProblem = String(format: "Phone read %.0f cm, you typed %.0f cm. Check the number and unit.", raw * 100, metres * 100)
            say(lastProblem ?? "")
            return false
        }
        Measurer.depthScale = scale
        Measurer.ratios = [scale]
        calibration = scale
        UserDefaults.standard.set(scale, forKey: "measureDepthScale")
        Diagnostics.log(String(format: "Calibrated: read %.1f cm, real %.1f cm, length scale now %.3f", raw * 100, metres * 100, scale))
        setLength(metres, for: id)
        return true
    }

    /// Finds a sheet of A4 paper in the camera picture, works out how far away it is from its size
    /// alone (29.7 x 21 cm), compares that with the LiDAR reading there and rescales to agree.
    func calibrateToPaper() {
        guard let frame = session.currentFrame, let depth = Measurer.depth(of: frame) else {
            say("A4: no LiDAR depth yet")
            return
        }
        guard phoneSpeed < 5 else {
            say("Hold the phone still, then try A4 again")
            return
        }
        let buffer = frame.capturedImage
        let width = Float(CVPixelBufferGetWidth(buffer)), height = Float(CVPixelBufferGetHeight(buffer))
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.4
        request.maximumAspectRatio = 1.0
        request.minimumSize = 0.06
        request.minimumConfidence = 0.5
        request.quadratureTolerance = 25
        request.maximumObservations = 6
        try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:]).perform([request])
        let k = frame.camera.intrinsics
        var best: (result: PaperPose.Result, area: Float, centre: SIMD2<Float>, corners: [SIMD2<Float>])?
        for observation in request.results ?? [] {
            let corners = [observation.topLeft, observation.topRight, observation.bottomRight, observation.bottomLeft]
                .map { SIMD2<Float>(Float($0.x) * width, (1 - Float($0.y)) * height) }
            guard let result = PaperPose.solve(corners: corners, longSide: 0.297, shortSide: 0.210,
                                               fx: k[0][0], fy: k[1][1], cx: k[2][0], cy: k[2][1]),
                  result.mismatch < 0.12, result.distance > 0.15, result.distance < 4,
                  Measurer.isBrighterThanSurround(corners, in: buffer) else { continue }
            let area = Float(observation.boundingBox.width * observation.boundingBox.height)
            if best == nil || area > best!.area {
                best = (result, area, corners.reduce(SIMD2<Float>.zero, +) / 4, corners)
            }
        }
        guard let best else {
            say("No A4 sheet found: lay it flat, whole sheet in view")
            return
        }
        if let view = gestureView {
            paperQuad = best.corners.map { Measurer.screenPoint(of: CGPoint(x: Double($0.x / width), y: Double($0.y / height)), frame: frame, view: view) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.paperQuad = [] }
        }
        Diagnostics.log("A4 corners (picture px): " + best.corners.map { String(format: "%.0f,%.0f", $0.x, $0.y) }.joined(separator: " "))
        let px = best.centre.x / width * Float(depth.width), py = best.centre.y / height * Float(depth.height)
        guard let lidar = DepthMap.planeDepth(depth.values, width: depth.width, height: depth.height, x: px, y: py, radius: 10)
                ?? DepthMap.sample(depth.values, width: depth.width, height: depth.height, x: Int(px), y: Int(py)) else {
            say("A4 found, but no LiDAR reading on it")
            return
        }
        let pinhole = best.result.distance
        // Build 123: the first A4 test read 0.861 m against the LiDAR's 0.856 m, the second 0.579 m against 0.890 m
        // (the sheet was really about 0.9 m: Vision had picked a bigger rectangle). Big disagreements are not trusted.
        guard pinhole / lidar > 0.5, pinhole / lidar < 2 else {
            Diagnostics.log(String(format: "A4 check (phone %.1f cm/s) ignored: pinhole %.3f m, LiDAR %.3f m (raw), ratio %.3f, shape mismatch %.3f",
                                   phoneSpeed, pinhole, lidar, pinhole / lidar, best.result.mismatch))
            say(String(format: "A4 %.0f cm, LiDAR %.0f cm: too far apart, not used", pinhole * 100, lidar * 100))
            return
        }
        let scale = pinhole / lidar
        Diagnostics.log(String(format: "A4 check (phone %.1f cm/s): pinhole %.3f m, LiDAR %.3f m (raw), ratio %.3f, shape mismatch %.3f, previous scale %.3f",
                               phoneSpeed, pinhole, lidar, pinhole / lidar, best.result.mismatch, Measurer.depthScale))
        Measurer.depthScale = scale
        Measurer.ratios = [scale]
        calibration = scale
        UserDefaults.standard.set(scale, forKey: "measureDepthScale")
        Haptics.tap()
        say(String(format: "A4 %.0f cm, LiDAR %.0f cm: ×%.2f", pinhole * 100, lidar * 100, scale))
    }

    /// A sheet of paper is brighter than what is round it: the middle of the quad against a ring just outside it.
    static func isBrighterThanSurround(_ c: [SIMD2<Float>], in buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPlaneCount(buffer) >= 1 else { return true }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return true }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        func luma(_ p: SIMD2<Float>) -> Float? {
            let x = Int(p.x), y = Int(p.y)
            guard x >= 0, y >= 0, x < width, y < height else { return nil }
            return Float(bytes[y * rowBytes + x])
        }
        let centre = c.reduce(SIMD2<Float>.zero, +) / 4
        var inside: [Float] = [], outside: [Float] = []
        for i in 0..<5 {
            for j in 0..<5 {
                let u = Float(i) / 4, v = Float(j) / 4
                let top = c[0] + (c[1] - c[0]) * u, bottom = c[3] + (c[2] - c[3]) * u
                let p = top + (bottom - top) * v
                if let l = luma(centre + (p - centre) * 0.6) { inside.append(l) }
            }
        }
        for i in 0..<4 {
            for t: Float in [0, 0.5] {
                let edge = c[i] + (c[(i + 1) % 4] - c[i]) * t
                if let l = luma(centre + (edge - centre) * 1.3) { outside.append(l) }
            }
        }
        guard inside.count >= 15, outside.count >= 4 else { return true }
        let a = inside.reduce(0, +) / Float(inside.count), b = outside.reduce(0, +) / Float(outside.count)
        return a > b * 1.12
    }

    private func say(_ text: String) {
        notice = text
        let shown = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.notice == shown { self?.notice = nil }
        }
    }

    func resetCalibration() {
        Measurer.depthScale = 1
        Measurer.ratios = []
        calibration = 1
        UserDefaults.standard.removeObject(forKey: "measureDepthScale")
        Haptics.tap()
    }

    /// Makes the text on lines and notes bigger or smaller (and remembers it).
    func scaleText(by factor: Float) {
        textScale = min(max(textScale * factor, 0.4), 5)
        UserDefaults.standard.set(textScale, forKey: "measureTextScale")
        rebuild()
    }

    /// What a note currently says, for editing it.
    func noteText(_ id: UUID) -> String? { notes.first { $0.id == id }?.text }

    /// Saves the note from the pop-out: a new one at the held spot, the crosshair or in mid-air,
    /// or new words for one already there.
    func saveNote(_ text: String, editing id: UUID?) {
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        defer { dismissEntry() }
        guard !text.isEmpty else { return }
        if let id, let index = notes.firstIndex(where: { $0.id == id }) {
            notes[index].text = text
            notes[index].edited = Date()
        } else if let spot = noteSpot ?? cursor ?? airPoint() {
            notes.append(RoomNote(text: text, position: array(spot), created: Date()))
        } else {
            Haptics.warning()
            return
        }
        Haptics.success()
        changed()
    }

    /// Picks the selected note up so it follows the crosshair, or puts it down where it is.
    func toggleMove() {
        if moving != nil {
            dropNote()
        } else if let id = selected, notes.contains(where: { $0.id == id }) {
            moving = id
            Haptics.tap()
        }
    }

    private func dropNote() {
        guard let id = moving else { return }
        moving = nil
        if let index = notes.firstIndex(where: { $0.id == id }) { notes[index].edited = Date() }
        Haptics.success()
        changed()
    }

    /// A point straight ahead of the phone, for a note that hangs in the air.
    private func airPoint() -> SIMD3<Float>? {
        guard let t = session.currentFrame?.camera.transform else { return nil }
        let forward = -SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        return SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z) + forward * airDistance
    }

    /// Takes back the line being started, or else the newest measurement or note.
    func undo() {
        if start != nil {
            start = nil
            updatePreview()
            return
        }
        let lastLine = measurements.last?.created ?? .distantPast
        let lastNote = notes.last?.created ?? .distantPast
        if let line = measurements.last, lastLine >= lastNote {
            measurements.removeLast()
            removed.append(line.id)
        } else if let note = notes.last {
            notes.removeLast()
            removed.append(note.id)
        } else {
            return
        }
        changed()
    }

    func clear() {
        start = nil
        selected = nil
        removed += measurements.map(\.id) + notes.map(\.id)
        measurements = []
        notes = []
        changed()
    }

    var isEmpty: Bool { measurements.isEmpty && notes.isEmpty }

    private func changed() {
        revision += 1
        rebuild()
        updatePreview()
    }

    private func activeChanged() {
        timer?.invalidate()
        timer = nil
        start = nil
        cursor = nil
        selected = nil
        fusion.clear()
        pictureSurface.clear()
        loggedFused = nil
        loggedCrosshairSource = ""
        loggedSource = nil
        trackingNote = nil
        loggedNote = nil
        drag = nil
        moving = nil
        entry = nil
        tapeMode = false
        tapeLine = nil
        grab = nil
        noteSpot = nil
        updatePreview()
        guard active else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        if dragLocation != nil { sampleDrag() }
        guard let frame = session.currentFrame else {
            cursor = nil
            updatePreview()
            return
        }
        guard case .normal = frame.camera.trackingState else {
            cursor = nil
            let note = Measurer.reason(frame.camera.trackingState)
            trackingNote = note
            if note != loggedNote {
                loggedNote = note
                Diagnostics.log("Measure: no distance, \(note)")
            }
            updatePreview()
            return
        }
        trackingNote = nil
        loggedNote = nil
        logMarkCheck(frame)
        logARKitHealth(frame)
        var reading: SIMD3<Float>?
        let found = Measurer.foundSurfacePoint(frame, session: session, normalized: CGPoint(x: 0.5, y: 0.5))
        onFoundSurface = found != nil
        fusion.add(frame)
        pictureSurface.add(frame)
        if found == nil { PictureDepth.shared.update(frame, points: pictureSurface.recent) }
        let guessed = found == nil ? PictureDepth.shared.point(in: frame, normalized: CGPoint(x: 0.5, y: 0.5)) : nil
        let pictured = found == nil && guessed == nil ? pictureSurface.point(in: frame, normalized: CGPoint(x: 0.5, y: 0.5)) : nil
        var fused = found == nil && pictured == nil ? fusion.point(in: frame, normalized: CGPoint(x: 0.5, y: 0.5)) : nil
        if let f = fused, let single = Measurer.depthPoint(frame), !Measurer.agrees(f.point, single, frame) { fused = nil }
        onFused = fused != nil
        crosshairSource = found != nil ? "ARKit surface" : guessed != nil ? "depth from the picture" : pictured != nil ? "picture points" : fused != nil ? "LiDAR over frames" : "one LiDAR frame"
        if crosshairSource != loggedCrosshairSource, Date().timeIntervalSince(lastSourceLog) > 3 {
            loggedCrosshairSource = crosshairSource
            lastSourceLog = Date()
            Diagnostics.log("Measure: crosshair on \(crosshairSource)\(pictured.map { " (\($0.points) points)" } ?? "")")
        }
        if let found {
            reading = found
            fromLiDAR = true
        } else if let guessed {
            reading = guessed
            fromLiDAR = true
        } else if let pictured {
            reading = pictured.point
            fromLiDAR = true
        } else if let fused {
            reading = fused.point
            fromLiDAR = true
        } else if let point = Measurer.depthPoint(frame) {
            reading = point
            fromLiDAR = true
        } else {
            reading = Measurer.surfacePoint(frame, session: session)
            fromLiDAR = false
        }
        // Held steady: a gap of under 0.7 s keeps the last reading (the crosshair and its words no longer
        // flicker between "Aim at a surface" and the distance), and a close reading is blended with the last.
        if var point = reading {
            if let last = cursor, simd_distance(last, point) < 0.15 { point = last * 0.6 + point * 0.4 }
            cursor = point
            lastCursorTime = Date()
        } else if Date().timeIntervalSince(lastCursorTime) > 0.7 {
            cursor = nil
        }
        if loggedSource != fromLiDAR {
            loggedSource = fromLiDAR
            Diagnostics.log("Measure: distance from \(fromLiDAR ? "LiDAR depth" : "estimated surfaces (no LiDAR depth)")")
        }
        if loggedFound != onFoundSurface {
            loggedFound = onFoundSurface
            Diagnostics.log("Measure: crosshair \(onFoundSurface ? "on a surface ARKit has found" : "off any found surface (LiDAR depth)")")
        }
        if loggedFused != onFused {
            loggedFused = onFused
            Diagnostics.log("Measure: crosshair \(onFused ? "on LiDAR depth agreed over recent frames" : "on one frame's LiDAR depth")")
        }
        if let cursor, let camera = session.currentFrame?.camera.transform.columns.3 {
            let away = simd_distance(cursor, SIMD3(camera.x, camera.y, camera.z))
            airDistance = min(max(away, 0.4), 4)
            let close = fromLiDAR && away < Measurer.minimumRange
            if tooClose != close { tooClose = close }
        } else if tooClose {
            tooClose = false
        }
        if let id = moving, let index = notes.firstIndex(where: { $0.id == id }), let spot = cursor ?? airPoint() {
            notes[index].position = array(spot)
            rebuild()
        }
        updatePreview()
    }

    /// What to tell the person when ARKit can't place the phone yet.
    static func reason(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .normal: return ""
        case .notAvailable: return "Tracking unavailable"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: return "Moving too fast: slow down"
            case .insufficientFeatures: return "Too dark or plain to track: add light or aim at detail"
            case .initializing: return "Finding position: move slowly"
            case .relocalizing: return "Finding the room again: move slowly"
            @unknown default: return "Tracking limited"
            }
        }
    }

    // MARK: Finding the point under the crosshair

    /// The LiDAR depth in the middle of the picture (the median of the middle 3 by 3 readings),
    /// along the ray through the middle of the screen.
    static func depthPoint(_ frame: ARFrame) -> SIMD3<Float>? {
        guard let depth = depth(of: frame) else { return nil }
        return point(in: frame, depth: depth, normalized: CGPoint(x: 0.5, y: 0.5))
    }

    /// A frame's LiDAR depth as metres, whatever format ARKit sends (32 or 16 bit, depth or disparity).
    struct Depth {
        let values: [Float]
        let width: Int
        let height: Int
    }

    static func depth(of frame: ARFrame) -> Depth? {
        guard let map = (frame.sceneDepth ?? frame.smoothedSceneDepth)?.depthMap else { return nil }
        return Depth(values: DepthMap.floats(DepthMap.copy(map)), width: CVPixelBufferGetWidth(map), height: CVPixelBufferGetHeight(map))
    }

    /// The point in the room under a point of the view, from this frame's depth.
    static func point(in frame: ARFrame, depth: Depth, at location: CGPoint, view: UIView) -> SIMD3<Float>? {
        locate(in: frame, depth: depth, at: location, view: view, snap: false)?.point
    }

    /// Like `point`, and with `snap` first moves the place onto the sharp corner nearest to it in
    /// the camera picture, if there is a clear one. Says whether it moved.
    static func locate(in frame: ARFrame, depth: Depth, at location: CGPoint, view: UIView, snap: Bool) -> (point: SIMD3<Float>, snapped: Bool, normalized: CGPoint)? {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        // From the view's points to the camera picture's own 0 to 1 coordinates.
        let toImage = frame.displayTransform(for: Screen.orientation, viewportSize: size).inverted()
        var n = CGPoint(x: location.x / size.width, y: location.y / size.height).applying(toImage)
        var moved = false
        if snap, let corner = snapped(frame, to: n) {
            n = corner
            moved = true
        }
        guard let point = point(in: frame, depth: depth, normalized: n) else { return nil }
        return (point, moved, n)
    }

    /// The camera picture round a place on the screen, magnified, turned the way the screen shows it.
    static func loupeImage(frame: ARFrame, at finger: CGPoint, view: UIView) -> UIImage? {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let orientation: CGImagePropertyOrientation
        switch Screen.orientation {
        case .portrait: orientation = .right
        case .portraitUpsideDown: orientation = .left
        case .landscapeLeft: orientation = .down
        default: orientation = .up
        }
        let shown = CIImage(cvPixelBuffer: frame.capturedImage).oriented(orientation)
        let w = shown.extent.width, h = shown.extent.height
        guard w > 0, h > 0 else { return nil }
        // The picture fills the screen, the overflow cut off equally at both sides.
        let scale = max(size.width / w, size.height / h)
        let px = (finger.x + (w * scale - size.width) / 2) / scale
        let py = (finger.y + (h * scale - size.height) / 2) / scale
        let side = loupeSize / loupeZoom / scale
        let rect = CGRect(x: px - side / 2, y: h - py - side / 2, width: side, height: side).intersection(shown.extent)
        guard rect.width > 4, rect.height > 4 else { return nil }
        let crop = shown.cropped(to: rect)
        guard let cg = ciContext.createCGImage(crop, from: crop.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// The aim point for a finger: straight above it, kept on the screen.
    static func aim(for finger: CGPoint, in view: UIView) -> CGPoint {
        CGPoint(x: finger.x, y: max(finger.y - aimOffset, 8))
    }

    /// Where a place in the camera picture (0 to 1) shows on the screen, in points.
    static func screenPoint(of normalized: CGPoint, frame: ARFrame, view: UIView) -> CGPoint {
        let size = view.bounds.size
        let shown = normalized.applying(frame.displayTransform(for: Screen.orientation, viewportSize: size))
        return CGPoint(x: shown.x * size.width, y: shown.y * size.height)
    }

    /// The sharp corner nearest `n` (0 to 1 across the camera picture), found in the picture's
    /// brightness around it; nil when there is none that is clear.
    static func snapped(_ frame: ARFrame, to n: CGPoint, radius: Float = 56) -> CGPoint? {
        let buffer = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(buffer) >= 1 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let half = Int(radius) + 10
        let cx = Int(n.x * CGFloat(width)), cy = Int(n.y * CGFloat(height))
        let x0 = max(0, cx - half), y0 = max(0, cy - half)
        let x1 = min(width, cx + half), y1 = min(height, cy + half)
        let w = x1 - x0, h = y1 - y0
        guard w > 24, h > 24 else { return nil }
        var patch = [Float](repeating: 0, count: w * h)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            let row = bytes + (y0 + y) * rowBytes + x0
            for x in 0..<w { patch[y * w + x] = Float(row[x]) }
        }
        guard let corner = CornerSnap.corner(luma: patch, width: w, height: h, near: SIMD2(Float(cx - x0), Float(cy - y0)), within: radius) else { return nil }
        return CGPoint(x: (CGFloat(x0) + CGFloat(corner.x) + 0.5) / CGFloat(width), y: (CGFloat(y0) + CGFloat(corner.y) + 0.5) / CGFloat(height))
    }

    private static func median(_ points: [SIMD3<Float>]) -> SIMD3<Float> {
        func middle(_ values: [Float]) -> Float {
            let sorted = values.sorted()
            return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }
        return SIMD3(middle(points.map(\.x)), middle(points.map(\.y)), middle(points.map(\.z)))
    }

    /// A line of numbers for the log: where each end fell in the picture, the depth there, the
    /// phone's tilt, the height difference, and what the length would be if the depth were the
    /// distance along the ray instead of straight ahead.
    static func detail(frame: ARFrame, session: ARSession, depth: Depth, view: UIView, from p: CGPoint, to q: CGPoint, a: SIMD3<Float>, b: SIMD3<Float>) -> String {
        let size = view.bounds.size
        let toImage = frame.displayTransform(for: Screen.orientation, viewportSize: size).inverted()
        func norm(_ l: CGPoint) -> CGPoint { CGPoint(x: l.x / size.width, y: l.y / size.height).applying(toImage) }
        let na = norm(p), nb = norm(q)
        func metres(_ n: CGPoint) -> Float {
            DepthMap.sample(depth.values, width: depth.width, height: depth.height,
                            x: Int(n.x * CGFloat(depth.width)), y: Int(n.y * CGFloat(depth.height))) ?? 0
        }
        let ma = metres(na), mb = metres(nb)
        let k = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        func ray(_ n: CGPoint) -> SIMD3<Float> {
            SIMD3((Float(n.x) * Float(res.width) - k[2][0]) / k[0][0], -(Float(n.y) * Float(res.height) - k[2][1]) / k[1][1], -1)
        }
        // If the depth were distance along each ray, the points would be along the unit rays.
        func world(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let w = frame.camera.transform * SIMD4(v.x, v.y, v.z, 1)
            return SIMD3(w.x, w.y, w.z)
        }
        // ARKit's own idea of how far the same places are, from its estimated surfaces, to tell
        // whether the LiDAR depth or the phone's tracking is the one that is out.
        let inverse = frame.camera.transform.inverse
        func tracked(_ n: CGPoint) -> String {
            let query = frame.raycastQuery(from: n, allowing: .estimatedPlane, alignment: .any)
            guard let hit = session.raycast(query).first else { return "none" }
            let p = inverse * hit.worldTransform.columns.3
            return String(format: "%.3f", -p.z)
        }
        let raycast = "\(tracked(na))/\(tracked(nb))"
        let rangeLength = simd_distance(world(simd_normalize(ray(na)) * ma), world(simd_normalize(ray(nb)) * mb))
        let t = frame.camera.transform
        let forward = -SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        let pitch = asin(max(-1, min(1, forward.y))) * 180 / .pi
        return String(format: "view %@→%@ image (%.3f,%.3f)→(%.3f,%.3f) depth %.3f/%.3f m, pitch %.0f°, rise %.1f cm, along-ray length %.1f cm, f %.0f/%.0f c %.0f,%.0f res %.0fx%.0f depth %ldx%ld %@, ARKit surface depth %@",
                      "\(Int(p.x)),\(Int(p.y))", "\(Int(q.x)),\(Int(q.y))", na.x, na.y, nb.x, nb.y, ma, mb, pitch,
                      abs(a.y - b.y) * 100, rangeLength * 100, k[0][0], k[1][1], k[2][0], k[2][1], res.width, res.height,
                      depth.width, depth.height, "\(Screen.orientation.rawValue) view \(Int(size.width))x\(Int(size.height))", raycast)
    }

    /// `normalized`: where in the camera picture, 0 to 1 across and down in the sensor's layout.
    static func point(in frame: ARFrame, depth: Depth, normalized n: CGPoint) -> SIMD3<Float>? {
        guard (0...1).contains(n.x), (0...1).contains(n.y) else { return nil }
        // A plane fitted to the depth round the place, falling back to its middle reading.
        // A wide window first (a flat surface reads far more steadily over 20 depth pixels than over 7),
        // then a narrow one for things that aren't flat.
        let px = Float(n.x) * Float(depth.width), py = Float(n.y) * Float(depth.height)
        let metres = DepthMap.planeDepth(depth.values, width: depth.width, height: depth.height, x: px, y: py, radius: 10)
            ?? DepthMap.planeDepth(depth.values, width: depth.width, height: depth.height, x: px, y: py)
            ?? DepthMap.sample(depth.values, width: depth.width, height: depth.height,
                               x: Int(n.x * CGFloat(depth.width)), y: Int(n.y * CGFloat(depth.height)))
        guard let metres else { return nil }
        return world(in: frame, normalized: n, metres: metres)
    }

    /// The room point `metres` straight out (along the camera's viewing direction) at a place in the picture.
    static func world(in frame: ARFrame, normalized n: CGPoint, metres: Float) -> SIMD3<Float> {
        let k = frame.camera.intrinsics
        let size = frame.camera.imageResolution
        // ARKit's camera looks down -z with y up; the picture counts y down.
        let x = (Float(n.x) * Float(size.width) - k[2][0]) / k[0][0]
        let y = -(Float(n.y) * Float(size.height) - k[2][1]) / k[1][1]
        let world = frame.camera.transform * SIMD4(x * metres, y * metres, -metres, 1)
        return SIMD3(world.x, world.y, world.z)
    }

    /// Where a place in the camera picture meets a surface ARKit has already found (a table top, the floor, a wall),
    /// within its known outline. ARKit builds these from many frames, so the point does not swim the way one frame's
    /// LiDAR depth does, and it stays on the surface as you walk round. This is how Apple's Measure places points.
    static func foundSurfacePoint(_ frame: ARFrame, session: ARSession, normalized n: CGPoint) -> SIMD3<Float>? {
        let query = frame.raycastQuery(from: n, allowing: .existingPlaneGeometry, alignment: .any)
        guard let hit = session.raycast(query).first else { return nil }
        let p = hit.worldTransform.columns.3
        return SIMD3(p.x, p.y, p.z)
    }

    /// Where a place in the camera picture meets a surface ARKit has found or estimates.
    static func raycastPoint(_ frame: ARFrame, session: ARSession, normalized n: CGPoint) -> SIMD3<Float>? {
        if let found = foundSurfacePoint(frame, session: session, normalized: n) { return found }
        let query = frame.raycastQuery(from: n, allowing: .estimatedPlane, alignment: .any)
        guard let hit = session.raycast(query).first else { return nil }
        let p = hit.worldTransform.columns.3
        return SIMD3(p.x, p.y, p.z)
    }

    /// Where the middle of the screen meets a surface ARKit has found or estimates.
    static func surfacePoint(_ frame: ARFrame, session: ARSession) -> SIMD3<Float>? {
        let query = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
        guard let hit = session.raycast(query).first else { return nil }
        let p = hit.worldTransform.columns.3
        return SIMD3(p.x, p.y, p.z)
    }

    // MARK: Drawing

    /// Millimetres are noise from a phone: tenths of a centimetre up to a metre, then centimetres.
    static func text(_ metres: Float) -> String { LengthText.format(metres) }

    /// Live readouts while aiming or dragging: to the nearest half centimetre, so the digits stop flickering.
    static func liveText(_ metres: Float) -> String {
        metres < 1 ? String(format: "%.1f cm", (metres * 200).rounded() / 2) : String(format: "%.2f m", metres)
    }

    private func array(_ p: SIMD3<Float>) -> [Float] { [p.x, p.y, p.z] }

    /// How thick lines and note pins are: sized for where the phone is when they are drawn.
    private func thickness(at p: SIMD3<Float>) -> Float {
        guard let camera = session.currentFrame?.camera.transform.columns.3 else { return 0.03 }
        let distance = simd_distance(p, SIMD3(camera.x, camera.y, camera.z))
        return min(max(distance * 0.035 * textScale, 0.008), 0.6)
    }

    /// How tall labels are one metre from the phone. A label is built at this size and scaled up
    /// with its distance from the phone every frame, so it stays readable however far you step back.
    private var unitLabel: Float { 0.035 * textScale }

    /// Hangs a label in a holder at `around`, which `scaleLabels` resizes as the phone moves.
    private static func label(_ node: SCNNode, around: SIMD3<Float>) -> SCNNode {
        let holder = SCNNode()
        holder.name = "label"
        holder.simdPosition = around
        node.simdPosition -= around
        holder.addChildNode(node)
        return holder
    }

    /// Keeps every label the same size on the screen: scaled by its distance from the phone.
    private func scaleLabels(_ parent: SCNNode) {
        guard let camera = session.currentFrame?.camera.transform.columns.3 else { return }
        let eye = SIMD3(camera.x, camera.y, camera.z)
        parent.enumerateChildNodes { node, _ in
            guard node.name == "label" else { return }
            let distance = min(max(simd_distance(node.simdWorldPosition, eye), 0.4), 30)
            node.simdScale = SIMD3(repeating: distance)
        }
    }

    private func rebuild() {
        root.childNodes.forEach { $0.removeFromParentNode() }
        anchorPoints = [:]
        for measurement in measurements {
            anchorPoints[measurement.id] = (measurement.start + measurement.end) / 2
            let picked = measurement.id == selected
            let line = node(
                for: measurement.start, measurement.end, axes: showAxes && !picked,
                colour: picked ? Measurer.pickedColour : Measurer.lineColour,
                scale: simd_distance(measurement.start, measurement.end) > 0 ? measurement.length / simd_distance(measurement.start, measurement.end) : 1,
                approx: measurement.typed == nil)
            line.name = "mark:\(measurement.id.uuidString)"
            root.addChildNode(line)
        }
        for note in notes {
            anchorPoints[note.id] = note.spot
            let pin = SCNNode()
            pin.name = "mark:\(note.id.uuidString)"
            let picked = note.id == selected
            let height = unitLabel
            let pinSize = thickness(at: note.spot)
            pin.addChildNode(Measurer.dot(at: note.spot, radius: max(pinSize * 0.12, 0.003), colour: picked ? Measurer.pickedColour : Measurer.noteColour))
            pin.addChildNode(Measurer.label(
                ModelDimensions.bubble(note.text, picked: picked, height: height * 0.8, at: note.spot + SIMD3(0, height * 0.2, 0)), around: note.spot))
            root.addChildNode(pin)
        }
        ModelDimensions.onTop(root)
        scaleLabels(root)
        followAnchors()
    }

    /// A measured line with its length; with axes, its level part and upright part beside it.
    private func node(for a: SIMD3<Float>, _ b: SIMD3<Float>, axes: Bool, colour: UIColor = Measurer.lineColour, scale: Float = 1, approx: Bool = false) -> SCNNode {
        let guess = approx ? "~" : ""
        let node = SCNNode()
        let middle = (a + b) / 2
        let height = unitLabel
        let radius = max(thickness(at: middle) * 0.05, 0.0012)
        node.addChildNode(Measurer.line(from: a, to: b, radius: radius, colour: colour))
        // Arrowheads at both ends, like a drawing's dimension line.
        node.addChildNode(Measurer.arrowhead(tip: a, towards: b, radius: radius, colour: colour))
        node.addChildNode(Measurer.arrowhead(tip: b, towards: a, radius: radius, colour: colour))
        node.addChildNode(Measurer.label(
            ModelDimensions.tag(guess + Measurer.text(simd_distance(a, b) * scale), colour: colour, height: height, at: middle + SIMD3(0, height * 0.9, 0)), around: middle))
        guard axes else { return node }
        let low = a.y <= b.y ? a : b
        let high = a.y <= b.y ? b : a
        let corner = SIMD3(high.x, low.y, high.z)
        let level = simd_distance(low, corner)
        let rise = high.y - low.y
        // Only when the line really slopes; a level or upright line is its own axis.
        guard level > 0.01, rise > 0.01 else { return node }
        node.addChildNode(Measurer.line(from: low, to: corner, radius: radius * 0.6, colour: ModelDimensions.depth.withAlphaComponent(0.85)))
        node.addChildNode(Measurer.line(from: corner, to: high, radius: radius * 0.6, colour: ModelDimensions.height.withAlphaComponent(0.85)))
        node.addChildNode(Measurer.label(ModelDimensions.tag("↔ " + guess + Measurer.text(level * scale), colour: ModelDimensions.depth, height: height * 0.8,
                                              at: (low + corner) / 2 - SIMD3(0, height * 0.8, 0)), around: (low + corner) / 2))
        node.addChildNode(Measurer.label(ModelDimensions.tag("↕ " + guess + Measurer.text(rise * scale), colour: ModelDimensions.height, height: height * 0.8,
                                              at: (corner + high) / 2 + simd_normalize(corner - low) * height * 1.6), around: (corner + high) / 2))
        return node
    }

    /// The line being drawn: from where it started to the crosshair, with its length.
    private func updatePreview() {
        preview.childNodes.forEach { $0.removeFromParentNode() }
        guard active else { return }
        if let drag {
            preview.addChildNode(node(for: drag.a, drag.b, axes: false, approx: true))
            ModelDimensions.onTop(preview)
            return
        }
        guard let start else { return }
        if let cursor, simd_distance(start, cursor) > 0.002 {
            preview.addChildNode(node(for: start, cursor, axes: false, approx: true))
        }
        ModelDimensions.onTop(preview)
    }

    static func line(from a: SIMD3<Float>, to b: SIMD3<Float>, radius: Float, colour: UIColor) -> SCNNode {
        let length = simd_distance(a, b)
        let node = SCNNode(geometry: SCNCylinder(radius: CGFloat(radius), height: CGFloat(max(length, 0.0005))))
        node.geometry?.materials = [ModelDimensions.flat(colour)]
        node.simdPosition = (a + b) / 2
        if length > 0 {
            // Cylinders stand along y; straight down needs a half turn, which from(_:to:) can't pick.
            let direction = (b - a) / length
            node.simdOrientation = simd_dot(direction, SIMD3(0, 1, 0)) < -0.9999
                ? simd_quatf(angle: .pi, axis: SIMD3(1, 0, 0))
                : simd_quatf(from: SIMD3(0, 1, 0), to: direction)
        }
        return node
    }

    /// A cone whose point is at `tip`, pointing away from `towards` (so it caps the end of a line).
    static func arrowhead(tip: SIMD3<Float>, towards other: SIMD3<Float>, radius: Float, colour: UIColor) -> SCNNode {
        let span = simd_distance(tip, other)
        let length = min(radius * 14, span * 0.3)
        let cone = SCNCone(topRadius: 0, bottomRadius: CGFloat(length * 0.3), height: CGFloat(max(length, 0.0005)))
        let node = SCNNode(geometry: cone)
        node.geometry?.materials = [ModelDimensions.flat(colour)]
        guard span > 0 else { return node }
        let outward = (tip - other) / span
        node.simdPosition = tip - outward * (length / 2)
        node.simdOrientation = simd_dot(outward, SIMD3(0, 1, 0)) < -0.9999
            ? simd_quatf(angle: .pi, axis: SIMD3(1, 0, 0))
            : simd_quatf(from: SIMD3(0, 1, 0), to: outward)
        return node
    }

    static func dot(at p: SIMD3<Float>, radius: Float, colour: UIColor) -> SCNNode {
        let node = SCNNode(geometry: SCNSphere(radius: CGFloat(radius)))
        node.geometry?.materials = [ModelDimensions.flat(colour)]
        node.simdPosition = p
        return node
    }
}

/// Over the camera while measuring: the crosshair and what it reads.
struct MeasureReticle: View {
    @ObservedObject var measurer: Measurer

    var body: some View {
        if measurer.active {
            let found = measurer.cursor != nil
            // The crosshair's middle sits on the middle of the screen, the reading just under it.
            ZStack {
                Circle().stroke(found ? Theme.accent : Color.white.opacity(0.6), lineWidth: 2).frame(width: 34, height: 34)
                Circle().fill(found ? Theme.accent : Color.white.opacity(0.6)).frame(width: 6, height: 6)
            }
            .shadow(color: .black.opacity(0.5), radius: 2)
            .allowsHitTesting(false)
        }
    }
}

/// What the measuring readout says ("Drag a line, or hold to add a note", the size while dragging),
/// at the bottom of the frame just above the measuring buttons (Phil, 2026-11-02), not over the picture's middle.
struct MeasureHint: View {
    @ObservedObject var measurer: Measurer

    var body: some View {
        if measurer.active {
            Text(measurer.readout)
                .font(Theme.caption.bold().monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.25), in: Capsule())
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                // Phil, 2026-11-21: compact and at the edge, one short line over the bottom buttons.
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: 360)
                .shadow(color: .black.opacity(0.5), radius: 2)
                .allowsHitTesting(false)
        }
    }
}

/// The measuring buttons, above the bottom controls while measuring.
struct MeasureBar: View {
    @ObservedObject var measurer: Measurer
    @State private var confirmingClear = false
    @State private var showingGuide = false
    /// Phil, 2026-11-11: menus did nothing on its side, so Exact and Text size open choices from a plain button.
    @State private var choosingExact = false
    @State private var choosingTextSize = false
    /// iPhone on its side: the buttons stand in a column at the left edge instead of a row over the picture.
    @Environment(\.verticalSizeClass) private var verticalSize

    var body: some View {
        if measurer.active {
            let sideways = verticalSize == .compact
            let layout = sideways ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 16))
            layout {
                if measurer.selected != nil && measurer.moving == nil {
                    if let line = measurer.selectedMeasurement {
                        small("pencil", "Size", tint: Theme.accent) { measurer.askLength(line.id) }
                    } else if let id = measurer.selected {
                        small("pencil", "Edit", tint: Theme.accent) { measurer.askNote(editing: id) }
                        small("arrow.up.and.down.and.arrow.left.and.right", "Move", tint: Theme.accent) { measurer.toggleMove() }
                    }
                } else if measurer.moving == nil {
                    small("arrow.uturn.backward", "Undo", enabled: !(measurer.start == nil && measurer.isEmpty)) { measurer.undo() }
                    fineTune
                }
                Button { TapGate.run("Measure point") { measurer.addPoint() } } label: {
                    Image(systemName: measurer.start == nil && measurer.moving == nil ? "plus" : "checkmark")
                        .font(Theme.title3.bold())
                        .frame(width: 46, height: 46)
                        .background(Theme.accent.opacity(0.9), in: Circle())
                        .foregroundStyle(.black)
                }
                .accessibilityLabel(measurer.moving != nil ? "Put the note down here" : measurer.start == nil ? "Start a line here" : "End the line here")
                .caughtTap("Measure point") { measurer.addPoint() }
                if measurer.moving == nil {
                    small("text.bubble", "Note") { measurer.askNote() }
                    small("textformat.size", "Text size") { choosingTextSize = true }
                    if measurer.selected != nil {
                        small("trash.fill", "Delete", tint: .red) { measurer.deleteSelected() }
                    } else {
                        small("trash", "Delete", enabled: !measurer.isEmpty) { confirmingClear = true }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: sideways ? .infinity : nil, alignment: .leading)
            .shadow(color: .black.opacity(0.7), radius: 2)
            .confirmationDialog("Delete every dimension and note?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Delete all", role: .destructive) { measurer.clear() }
            }
            .confirmationDialog("Text size", isPresented: $choosingTextSize) {
                Button("Bigger text") { measurer.scaleText(by: 1.25) }
                Button("Smaller text") { measurer.scaleText(by: 0.8) }
            }
            .confirmationDialog("Make sizes exact", isPresented: $choosingExact) {
                Button(measurer.tapeMode ? "Stop calibrating with a tape" : "Calibrate with a tape") { measurer.tapeMode.toggle() }
                Button("Calibrate with A4 paper") { measurer.calibrateToPaper() }
                if measurer.calibration != 1 {
                    Button(String(format: "Remove correction ×%.2f", measurer.calibration), role: .destructive) { measurer.resetCalibration() }
                }
                Button("How it works") { showingGuide = true }
            }
            .sheet(isPresented: $showingGuide) { MeasureGuideSheet().themed() }
        }
    }

    /// Everything about making sizes exact in one place, so the bar stays short.
    private var fineTune: some View {
        small(measurer.tapeMode ? "ruler.fill" : "slider.horizontal.3",
              measurer.tapeMode ? "Drag on tape" : measurer.calibration != 1 ? String(format: "Exact ×%.2f", measurer.calibration) : "Exact",
              tint: measurer.tapeMode ? .green : .white, key: "Exact") { choosingExact = true }
            .accessibilityLabel("Make sizes exact")
    }

    private func small(_ symbol: String, _ title: String, tint: Color = .white, enabled: Bool = true, key: String? = nil,
                       action: @escaping () -> Void) -> some View {
        let name = "Measure " + (key ?? title)
        return Button { TapGate.run(name, action) } label: {
            VStack(spacing: 1) {
                Image(systemName: symbol).font(Theme.body)
                Text(title).font(Theme.font(size: 9, weight: .semibold))
            }
            .frame(minWidth: 36)
            .foregroundStyle(tint.opacity(0.95))
        }
        .disabled(!enabled)
        .accessibilityLabel(title)
        .caughtTap(name, enabled: enabled, perform: action)
    }
}

/// Pop-up explaining how to make measurements exact. Shown the first time the ruler is on, and from the "How" button.
struct MeasureGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("The app's readings are estimates, good to a few per cent. Check them against the real thing: measure something on set with a tape, then correct the app to match.", systemImage: "exclamationmark.triangle")
                        .font(Theme.body)
                }
                Section("Calibrate with a tape measure") {
                    step("1", "Stretch a tape measure along a flat surface in the picture.")
                    step("2", "Tap Exact, then Calibrate with a tape. The button turns green.")
                    step("3", "Drag a line along the tape, between two marks you can read.")
                    step("4", "Type what the tape says. Every size is corrected to match.")
                }
                Section("Calibrate with an A4 sheet") {
                    step("1", "Lay a sheet of A4 paper flat, the whole sheet in view.")
                    step("2", "Hold the phone still, a little over arm's length away.")
                    step("3", "Tap Exact, then Calibrate with A4 paper. A green outline shows the sheet it found.")
                    step("4", "The correction shows on the button as ×1.0x. Exact, then Remove correction, undoes it.")
                }
                Section("Edit a size any time") {
                    step("•", "Tap a line, then tap Size and type the real length.")
                    step("•", "Hold the end of a line, then drag, to move it.")
                    step("•", "Tap Note to write a comment on the picture.")
                }
            }
            .navigationTitle("Making sizes exact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.large])
    }

    private func step(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(number).font(Theme.headline).foregroundStyle(Theme.accent).frame(width: 18)
            Text(text).font(Theme.body)
        }
    }
}

/// While a line is being drawn: the aim point above the finger with a ring on it, a thin line down
/// to the finger, and a yellow ring where the corner snap put the point.
struct MeasurePointer: View {
    @ObservedObject var measurer: Measurer

    var body: some View {
        GeometryReader { geometry in
            if measurer.paperQuad.count == 4 {
                Path { path in
                    path.addLines(measurer.paperQuad)
                    path.closeSubpath()
                }
                .stroke(Color.green, lineWidth: 3)
                .shadow(color: .black.opacity(0.7), radius: 2)
            }
            if let pointer = measurer.pointer {
                ZStack {
                    ring(at: pointer.start, colour: .white)
                    if hypot(pointer.landed.x - pointer.aim.x, pointer.landed.y - pointer.aim.y) > 3 {
                        ring(at: pointer.landed, colour: Theme.accent)
                    }
                    loupe(pointer, in: geometry.size)
                }
                .shadow(color: .black.opacity(0.7), radius: 2)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .hiddenInScreenshots()
    }

    /// A magnified window up and to the left of the finger (below it near the top of the screen),
    /// with a dot where the finger really is and a yellow ring where the corner snap moved the point.
    @ViewBuilder
    private func loupe(_ pointer: Measurer.Pointer, in size: CGSize) -> some View {
        let d = Measurer.loupeSize
        let half = d / 2 + 6
        let above = pointer.finger.y > d + 80
        let centre = CGPoint(
            x: min(max(pointer.finger.x - 70, half), max(size.width - half, half)),
            y: min(max(above ? pointer.finger.y - 90 : pointer.finger.y + 100, half), max(size.height - half, half)))
        let snap = CGSize(width: (pointer.landed.x - pointer.aim.x) * Measurer.loupeZoom, height: (pointer.landed.y - pointer.aim.y) * Measurer.loupeZoom)
        ZStack {
            if let image = measurer.loupe {
                Image(uiImage: image).resizable().scaledToFill().frame(width: d, height: d)
            } else {
                Color.black.opacity(0.4)
            }
            if hypot(snap.width, snap.height) > 6 {
                Circle().stroke(Theme.accent, lineWidth: 2).frame(width: 16, height: 16).offset(snap)
            }
            Circle().fill(Color.red).frame(width: 7, height: 7)
                .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
        }
        .frame(width: d, height: d)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.white, lineWidth: 3))
        .position(centre)
    }

    private func ring(at point: CGPoint, colour: Color) -> some View {
        ZStack {
            Circle().stroke(colour, lineWidth: 2).frame(width: 28, height: 28)
            Circle().fill(colour).frame(width: 4, height: 4)
        }
        .position(point)
    }
}

/// The large pop-outs over the camera: one for typing a line's real length, one for writing a
/// note in a comic-book speech bubble. They zoom in from the middle of the screen.
struct MeasureEntry: View {
    @ObservedObject var measurer: Measurer
    @State private var text = ""
    @AppStorage("lengthUnit") private var unit = "cm"
    @FocusState private var focused: Bool
    /// Why Set or Tape did nothing, shown under the number.
    @State private var problem: String?

    private static let units: [(name: String, metres: Float)] = [("cm", 0.01), ("mm", 0.001), ("m", 1), ("in", 0.0254), ("ft", 0.3048)]

    private func comic(_ size: CGFloat) -> Font { .custom("MarkerFelt-Wide", size: size) }

    var body: some View {
        ZStack(alignment: .top) {
            if let entry = measurer.entry {
                Color.black.opacity(0.35).ignoresSafeArea()
                Group {
                    switch entry {
                    case .length(let id): lengthCard(id)
                    case .note(let id): noteCard(id)
                    }
                }
                .transition(.scale(scale: 0.2).combined(with: .opacity))
                .id(entry)
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.7), value: measurer.entry)
        .onChange(of: measurer.entry, initial: true) { _, entry in prepare(entry) }
    }

    private func prepare(_ entry: Measurer.Entry?) {
        switch entry {
        case .length(let id)?:
            if let typed = measurer.measurements.first(where: { $0.id == id })?.typed {
                text = String(format: "%.4g", Double(typed / factor))
            } else {
                text = ""
            }
        case .note(let id)?:
            text = id.flatMap { measurer.noteText($0) } ?? ""
        case nil:
            text = ""
        }
        if entry != nil { DispatchQueue.main.async { focused = true } }
    }

    private var factor: Float { Self.units.first { $0.name == unit }?.metres ?? 0.01 }

    /// Small and at the top, so the keyboard never covers the buttons, even on its side.
    private func lengthCard(_ id: UUID) -> some View {
        let guess = measurer.measurements.first { $0.id == id }?.measured
        let tape = measurer.tapeLine == id
        let scaling = measurer.scaleRequest == id
        return VStack(spacing: 10) {
            if scaling {
                Text("No depth in this photo. How long is this line in real life?")
                    .font(Theme.subheadline.weight(.semibold)).foregroundStyle(.green).multilineTextAlignment(.center)
            }
            if tape {
                Text("How long is the tape between those points?")
                    .font(Theme.subheadline.weight(.semibold)).foregroundStyle(.green)
            }
            HStack(spacing: 8) {
                plainButton("Delete", fill: Color.red.opacity(0.85), text: .white) { measurer.deleteMark(id) }
                plainButton("Cancel", fill: Color.white.opacity(0.15), text: .white) { measurer.dismissEntry() }
                if !scaling { plainButton("Tape", fill: Color.green.opacity(0.85), text: .black) {
                    var typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let last = typed.last, last.isNumber || last == "." { typed += unit }
                    guard let metres = LengthText.parse(typed) else {
                        Diagnostics.log("Tape pressed: could not read '\(typed)'")
                        problem = "Can't read that. Type a number like 30."
                        Haptics.warning()
                        return
                    }
                    guard measurer.calibrate(id, to: metres) else {
                        problem = measurer.lastProblem ?? "That doesn't fit the line. Check the number and unit."
                        Haptics.warning()
                        return
                    }
                    measurer.dismissEntry()
                } }
                plainButton("Set", fill: Theme.accent, text: .black) {
                    var typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Nothing typed keeps the phone's guess.
                    if typed.isEmpty {
                        measurer.dismissEntry()
                        return
                    }
                    if let last = typed.last, last.isNumber || last == "." { typed += unit }
                    guard let metres = LengthText.parse(typed) else {
                        Diagnostics.log("Set pressed: could not read '\(typed)'")
                        problem = "Can't read that. Type a number like 30."
                        Haptics.warning()
                        return
                    }
                    Diagnostics.log("Set pressed: '\(typed)' = \(Measurer.text(metres))")
                    if scaling {
                        guard measurer.finishPlaneScale(id, metres: metres) else {
                            problem = "That length is too short. Type the real length of the line."
                            Haptics.warning()
                            return
                        }
                        measurer.dismissEntry()
                        return
                    }
                    measurer.learn(from: id, metres: metres)
                    measurer.setLength(metres, for: id)
                    measurer.dismissEntry()
                }
            }
            TextField(guess.map { String(format: "%.4g", Double($0 / factor)) } ?? "0", text: $text)
                .keyboardType(.decimalPad)
                .focused($focused)
                .font(Theme.font(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .trailing) {
                    if !text.isEmpty {
                        Button { text = ""; problem = nil } label: {
                            Image(systemName: "xmark.circle.fill").font(Theme.title2).foregroundStyle(.white.opacity(0.6))
                                .padding(.trailing, 8)
                        }
                        .accessibilityLabel("Clear")
                    }
                }
                .onChange(of: text) { _, _ in problem = nil }
            if let problem {
                Text(problem).font(Theme.subheadline.weight(.semibold)).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 6) {
                ForEach(Self.units, id: \.name) { item in
                    Button { unit = item.name } label: {
                        Text(item.name).font(Theme.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(unit == item.name ? Theme.accent : Color.white.opacity(0.12), in: Capsule())
                            .foregroundStyle(unit == item.name ? Color.black : Color.white)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 460)
        .background(Color(white: 0.1).opacity(0.94), in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func plainButton(_ title: String, fill: Color, text color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.subheadline.weight(.bold))
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(fill, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(color)
        }
    }

    private func noteCard(_ id: UUID?) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                if let id {
                    comicButton("DELETE", fill: Color(red: 1, green: 0.4, blue: 0.4)) { measurer.deleteMark(id) }
                }
                comicButton("CANCEL", fill: .white) { measurer.dismissEntry() }
                comicButton(id == nil ? "PLACE IT!" : "SAVE IT!", fill: Theme.accent) { measurer.saveNote(text, editing: id) }
            }
            ZStack {
                SpeechBubble().fill(Color.black).offset(x: 4, y: 4)
                SpeechBubble().fill(Color.white)
                SpeechBubble().stroke(Color.black, style: StrokeStyle(lineWidth: 4, lineJoin: .round))
                TextField("WRITE SOMETHING!", text: $text, axis: .vertical)
                    .lineLimit(1...3)
                    .focused($focused)
                    .textInputAutocapitalization(.characters)
                    .font(comic(22))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22)
                    .padding(.top, 10)
                    .padding(.bottom, 40)
                    .onChange(of: text) { _, value in
                        if value.count > 120 { text = String(value.prefix(120)) }
                    }
            }
            .frame(maxWidth: 420, minHeight: 92)
        }
        .frame(maxWidth: 460)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func comicButton(_ title: String, fill: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(comic(17))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(fill, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(Color.black)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black, lineWidth: 3))
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.black).offset(x: 3, y: 3))
        }
    }
}

/// A rounded speech bubble with a tail at the bottom left.
struct SpeechBubble: Shape {
    func path(in rect: CGRect) -> Path {
        let tail: CGFloat = 24
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - tail)
        let c: CGFloat = 22
        var p = Path()
        p.move(to: CGPoint(x: body.minX + c, y: body.minY))
        p.addLine(to: CGPoint(x: body.maxX - c, y: body.minY))
        p.addQuadCurve(to: CGPoint(x: body.maxX, y: body.minY + c), control: CGPoint(x: body.maxX, y: body.minY))
        p.addLine(to: CGPoint(x: body.maxX, y: body.maxY - c))
        p.addQuadCurve(to: CGPoint(x: body.maxX - c, y: body.maxY), control: CGPoint(x: body.maxX, y: body.maxY))
        p.addLine(to: CGPoint(x: body.minX + 80, y: body.maxY))
        p.addLine(to: CGPoint(x: body.minX + 38, y: rect.maxY))
        p.addLine(to: CGPoint(x: body.minX + 48, y: body.maxY))
        p.addLine(to: CGPoint(x: body.minX + c, y: body.maxY))
        p.addQuadCurve(to: CGPoint(x: body.minX, y: body.maxY - c), control: CGPoint(x: body.minX, y: body.maxY))
        p.addLine(to: CGPoint(x: body.minX, y: body.minY + c))
        p.addQuadCurve(to: CGPoint(x: body.minX + c, y: body.minY), control: CGPoint(x: body.minX, y: body.minY))
        p.closeSubpath()
        return p
    }
}

/// A comic-book starburst for the "NOTE!" flash.
struct Starburst: Shape {
    func path(in rect: CGRect) -> Path {
        let points = 12
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        for i in 0..<(points * 2) {
            let angle = Double(i) * .pi / Double(points)
            let radius = i % 2 == 0 ? 1.0 : 0.72
            let point = CGPoint(x: centre.x + CGFloat(cos(angle) * radius) * rect.width / 2,
                                y: centre.y + CGFloat(sin(angle) * radius) * rect.height / 2)
            if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
        }
        p.closeSubpath()
        return p
    }
}

/// The top-bar ruler that turns measuring on and off.
struct MeasureToggle: View {
    @ObservedObject var measurer: Measurer
    /// Named in plain words (capture screen, redesign item 2): under the icon, or beside it when not `vertical`.
    var word = false
    var vertical = true
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        if word {
            Button {
                TapGate.run("Measure") { toggle() }
            } label: {
                ToolLabel(title: "Measure", systemImage: measurer.active ? "ruler.fill" : "ruler",
                          vertical: vertical, on: measurer.active)
            }
            .accessibilityLabel(measurer.active ? "Stop measuring" : "Measure")
            .caughtTap("Measure", enabled: enabled) { toggle() }
        } else {
            icon
        }
    }

    private var icon: some View {
        Button {
            TapGate.run("Measure") { toggle() }
        } label: {
            // On: dark ruler on a mint pill, like the LiDAR button, so it reads at a glance (Phil, 2026-11-08).
            Image(systemName: measurer.active ? "ruler.fill" : "ruler").font(Theme.title3)
                .foregroundStyle(measurer.active ? Theme.onAccent : Color.white)
                .padding(.horizontal, measurer.active ? 8 : 0).padding(.vertical, measurer.active ? 4 : 0)
                .background(Capsule().fill(measurer.active ? Theme.accent : Color.clear))
        }
        .accessibilityLabel(measurer.active ? "Stop measuring" : "Measure")
        .caughtTap("Measure", enabled: enabled) { toggle() }
    }

    private func toggle() {
        Haptics.tap()
        measurer.active.toggle()
    }
}
