import ARKit
import CoreImage
import ImageIO
import SceneKit
import Foundation

/// Records a reference: walk around the set and the recorder keeps a photo (plus LiDAR depth when
/// switched on) every time the camera has moved a little, then saves ARKit's map of the room so
/// the reference can be found again later, offline.
@MainActor
final class Recorder: NSObject, ObservableObject, ARSessionDelegate {
    @Published var keyframeCount = 0
    @Published var mappingStatus: ARFrame.WorldMappingStatus = .notAvailable
    @Published var trackingNormal = false
    @Published var saving = false
    @Published var error: String?
    /// Off for a quick snapshot: keyframes are only kept when the shutter is tapped.
    @Published var autoCapture = true

    let session = ARSession()
    /// 3D models placed before recording; each reference saved afterwards keeps them.
    let modelsNode = SCNNode()
    lazy var placer: ModelPlacer = {
        let placer = ModelPlacer(session: session, root: modelsNode, folder: Recorder.staging)
        // One-finger drags draw measurements while measuring, instead of moving models.
        placer.isSuspended = { [unowned self] in self.measurer.active }
        return placer
    }()
    /// Measurements and notes made while recording go into each reference saved.
    lazy var measurer = Measurer(session: session, parent: modelsNode)

    /// Where model files wait until a reference is saved.
    static var staging: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Staging", isDirectory: true)
    }
    private var reference: Reference?
    private var lastSaved: (position: SIMD3<Float>, forward: SIMD3<Float>)?
    private let writeQueue = DispatchQueue(label: "keyframe-writer")
    private let ciContext = CIContext()
    private var pendingWrites = 0
    private var captureNext = false

    /// A new keyframe is kept after the camera moves this far or turns this much.
    private let minMove: Float = 0.2  // metres
    private let minTurn: Float = 12 * .pi / 180
    private let maxKeyframes = 300

    nonisolated static var lidarAvailable: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    /// Called with each reference once it is saved.
    var onSaved: ((Reference) -> Void)?
    /// Set when the person has asked to save; the save happens as soon as ARKit's map is ready.
    @Published var pendingSave = false
    /// How far ARKit has got mapping the room, 0 to 1, for the scanning overlay.
    @Published var scanProgress = 0.0
    /// Points of the room ARKit is tracking now, shown on the scanning overlay.
    @Published var pointCount = 0
    /// Whether a reference is being captured (the shutter was tapped and it is not saved yet).
    @Published var capturing = false
    /// The phone is moving too fast for sharp views while an Auto scan records (Phil, 2026-11-16: better scanning).
    @Published private(set) var tooFastNow = false
    /// The scan has all the views it can hold.
    var full: Bool { keyframeCount >= maxKeyframes }
    /// Dots on everything the scan has covered, laid over the screen and building up as you
    /// walk round: dense from the LiDAR when it is on, from ARKit's tracked points otherwise.
    @Published private(set) var scanDots: UIImage?
    /// Set by the screen: dots are drawn only while this is on, and start afresh each scan.
    var showDots = false {
        didSet {
            guard showDots != oldValue else { return }
            if !showDots, scanDots != nil { scanDots = nil }
            let cloud = scanCloud
            dotsQueue.async { cloud.reset() }
        }
    }
    /// The camera view's size, for laying the dots over it.
    var viewport: CGSize = .zero
    private var dotsBusy = false
    private var lastDots = Date.distantPast
    private let dotsQueue = DispatchQueue(label: "scan-dots")
    private let scanCloud = ScanCloud()

    /// Starts the camera and mapping the room, before any reference exists, so the map is
    /// usually ready by the time the shutter is tapped.
    private var lastUseLiDAR = false

    private var watchingSurfaceTest = false

    /// The Surface test in Help runs its own ARKit session; this one steps aside for it and comes back after.
    private func watchSurfaceTest() {
        guard !watchingSurfaceTest else { return }
        watchingSurfaceTest = true
        NotificationCenter.default.addObserver(forName: SurfaceTest.willStart, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.capturing, !self.pendingSave, !self.saving else { return }
                self.measurer.active = false
                self.session.pause()
            }
        }
        NotificationCenter.default.addObserver(forName: SurfaceTest.didEnd, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.capturing, !self.pendingSave, !self.saving else { return }
                self.prepare(useLiDAR: self.lastUseLiDAR, keepModels: true)
            }
        }
    }

    /// Where things placed in the old session sit in a new one. A new session starts at the phone, level,
    /// looking the way the phone points; the old camera's place and heading say how the old room maps onto that.
    static func intoNewSession(from camera: simd_float4x4) -> simd_float4x4 {
        var forward = SIMD3(-camera.columns.2.x, 0, -camera.columns.2.z)
        // Pointing straight down or up: the top of the phone gives the heading instead.
        if simd_length(forward) < 0.2 { forward = SIMD3(camera.columns.1.x, 0, camera.columns.1.z) }
        guard simd_length(forward) > 0.01 else { return matrix_identity_float4x4 }
        forward = simd_normalize(forward)
        let heading = atan2(-forward.x, -forward.z)
        var shift = matrix_identity_float4x4
        shift.columns.3 = SIMD4(-camera.columns.3.x, -camera.columns.3.y, -camera.columns.3.z, 1)
        return simd_float4x4(simd_quatf(angle: -heading, axis: SIMD3(0, 1, 0))) * shift
    }

    /// `keepModels`: the camera is only starting again (a sensor failure, a call, the LiDAR switch), so the
    /// models and cut-outs stay where they were in the room instead of being lost (Phil, 2026-11-11).
    func prepare(useLiDAR: Bool, keepModels: Bool = false) {
        watchSurfaceTest()
        lastUseLiDAR = useLiDAR
        // A new session has new coordinates: models placed in the old one are carried over into them, or cleared.
        var carried = false
        if keepModels, !placer.models.isEmpty {
            placer.rebase(session.currentFrame.map { Self.intoNewSession(from: $0.camera.transform) } ?? matrix_identity_float4x4)
            carried = true
            Diagnostics.log("Camera restart: \(placer.models.count) models kept")
        } else {
            placer.removeAll()
        }
        measurer.load(measurements: [], notes: [], removed: [])
        if carried {
            // Their files live in the staging folder: clear everything else in it.
            let items = (try? FileManager.default.contentsOfDirectory(at: Recorder.staging, includingPropertiesForKeys: nil)) ?? []
            for item in items where item.lastPathComponent != "models" { try? FileManager.default.removeItem(at: item) }
        } else {
            try? FileManager.default.removeItem(at: Recorder.staging)
        }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        if useLiDAR && Recorder.lidarAvailable {
            config.frameSemantics.insert(.sceneDepth)
        }
        BehindReal.addPeople(to: config)
        session.delegate = self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        Torch.shared.applySoon()
        Diagnostics.log("Camera start: LiDAR \(config.frameSemantics.contains(.sceneDepth))")
    }

    // MARK: Tiling guide (Phil, 2026-11-13)

    /// Rings round the phone, 1.6 m out, three rows (down, level, up) of twelve: turn on the spot until each one fills,
    /// and the frames overlap enough to hang as a seamless view from this place (see Backdrop, WalkView).
    private let tileNode = SCNNode()
    private var tileDots: [(node: SCNNode, direction: SIMD3<Float>)] = []
    @Published private(set) var tilesFilled = 0
    var tilesTotal: Int { tileDots.count }
    private static let tileEmpty = tileImage(filled: false)
    private static let tileFull = tileImage(filled: true)

    private static func tileImage(filled: Bool) -> UIImage {
        let size = CGSize(width: 64, height: 64)
        return UIGraphicsImageRenderer(size: size).image { _ in
            let box = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
            if filled {
                UIColor(red: 0.45, green: 0.95, blue: 0.75, alpha: 0.9).setFill()
                UIBezierPath(ovalIn: box).fill()
            } else {
                UIColor.white.withAlphaComponent(0.8).setStroke()
                let ring = UIBezierPath(ovalIn: box)
                ring.lineWidth = 5
                ring.stroke()
            }
        }
    }

    private func buildTiles() {
        clearTiles()
        guard let frame = session.currentFrame else { return }
        let camera = frame.camera.transform
        var ahead = -camera.columns.2.xyz
        ahead.y = 0
        if simd_length(ahead) < 0.2 { ahead = camera.columns.1.xyz; ahead.y = 0 }
        let start = atan2(-ahead.x, -ahead.z)
        tileNode.simdPosition = camera.columns.3.xyz
        if tileNode.parent == nil { modelsNode.addChildNode(tileNode) }
        for pitchDegrees in [Float(-35), 0, 35] {
            let pitch = pitchDegrees * .pi / 180
            for step in 0..<12 {
                let yaw = start + Float(step) * (.pi / 6)
                let direction = SIMD3<Float>(-sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch))
                let plane = SCNPlane(width: 0.17, height: 0.17)
                let material = SCNMaterial()
                material.diffuse.contents = Self.tileEmpty
                material.lightingModel = .constant
                material.isDoubleSided = true
                material.readsFromDepthBuffer = false
                plane.materials = [material]
                let node = SCNNode(geometry: plane)
                node.simdPosition = direction * 1.6
                node.constraints = [SCNBillboardConstraint()]
                node.renderingOrder = 150
                tileNode.addChildNode(node)
                tileDots.append((node, direction))
            }
        }
        tilesFilled = 0
    }

    private func clearTiles() {
        tileNode.childNodes.forEach { $0.removeFromParentNode() }
        tileDots = []
        tilesFilled = 0
    }

    /// Fills the rings the frames kept so far point at (within 20°).
    private func updateTiles() {
        guard !tileDots.isEmpty, let frames = reference?.keyframes else { return }
        let limit = cos(20 * Float.pi / 180)
        var filled = 0
        for dot in tileDots {
            let covered = frames.contains { simd_dot($0.forward, dot.direction) > limit }
            if covered { filled += 1 }
            dot.node.geometry?.firstMaterial?.diffuse.contents = covered ? Self.tileFull : Self.tileEmpty
        }
        if filled != tilesFilled { tilesFilled = filled }
    }

    /// Starts a new reference in the running session.
    func begin(scene: String, setup: String, name: String, shot: String = "") {
        guard reference == nil else { return }
        let id = UUID()
        do {
            try FileManager.default.createDirectory(at: ReferenceStore.folder(for: id), withIntermediateDirectories: true)
        } catch {
            self.error = error.localizedDescription
            return
        }
        reference = Reference(id: id, scene: scene, setup: setup, name: name, created: Date(), keyframes: [])
        reference?.shot = shot
        lastSaved = nil
        lastPose = nil
        blurredKept = 0
        tooFastNow = false
        keyframeCount = 0
        capturing = true
        error = nil
        Diagnostics.log("Record start: \(scene)\(setup) \(name), auto \(autoCapture)")
        // Off unless asked for (Phil, 2026-11-13): Help, Tiling guide.
        if autoCapture, UserDefaults.standard.bool(forKey: "tileGuide") { buildTiles() }
    }

    /// Saves as soon as there is at least one view and the map is ready.
    func saveWhenReady() {
        // A second tap while it is still waiting for the map saves now, map or not.
        if pendingSave { saveAnyway = true }
        if !pendingSave { pendingSince = Date() }
        pendingSave = true
        autoCapture = false
        saveIfReady()
    }

    private var pendingSince = Date()
    private var saveAnyway = false
    /// How long it waits for ARKit's map before saving without it, so the shutter never hangs on
    /// plain surfaces or too close up, where the map never gets good enough.
    static let mapWait: TimeInterval = 12

    /// Waiting too long for the map: save the views as a photo-only reference.
    private func saveIfStuck() {
        guard pendingSave, !saving, keyframeCount > 0, saveAnyway || Date().timeIntervalSince(pendingSince) > Self.mapWait else { return }
        pendingSave = false
        saveAnyway = false
        Diagnostics.log("Record: no good room map after \(Int(Date().timeIntervalSince(pendingSince))) s (mapping \(mappingStatus.rawValue)), saving without it")
        Task {
            if let saved = await finish(withoutMap: true) { onSaved?(saved) }
        }
    }

    private func saveIfReady() {
        guard pendingSave, !saving, canSaveMap, keyframeCount > 0 else { return }
        pendingSave = false
        saveAnyway = false
        Task {
            if let saved = await finish() { onSaved?(saved) }
        }
    }

    /// ARKit's map is only reliable once it has seen enough; Apple's guidance is to save then.
    var canSaveMap: Bool {
        mappingStatus == .mapped || mappingStatus == .extending
    }

    /// Saves the room map and the keyframe list. Returns the finished reference.
    func finish(withoutMap: Bool = false) async -> Reference? {
        guard var reference else { return nil }
        saving = true
        defer { saving = false }
        // Let queued photo writes finish first.
        await withCheckedContinuation { continuation in writeQueue.async { continuation.resume() } }
        do {
            do {
                let map: ARWorldMap = try await withCheckedThrowingContinuation { continuation in
                    session.getCurrentWorldMap { map, error in
                        if let map {
                            continuation.resume(returning: map)
                        } else {
                            continuation.resume(throwing: error ?? CocoaError(.fileWriteUnknown))
                        }
                    }
                }
                try ReferenceStore.saveWorldMap(map, for: reference.id)
            } catch where withoutMap {
                // Saved as a photo reference: the ghost works, finding the room by map does not.
                reference.photoOnly = true
                Diagnostics.log("Record: room map unavailable (\(error.localizedDescription)), saved as a photo reference")
            }
            reference.keyframes = self.reference?.keyframes ?? []
            if !placer.models.isEmpty {
                try placer.copyFiles(to: ReferenceStore.folder(for: reference.id))
                // A model still waiting for Place here is not in the room yet.
                reference.models = placer.models.filter { !placer.waiting.contains($0.id) }
            }
            reference.measurements = measurer.measurements
            reference.torch = Torch.shared.savedLevel
            reference.notes = measurer.notes
            try ReferenceStore.save(reference)
            // The session keeps running, so the next reference starts with the room already mapped.
            self.reference = nil
            capturing = false
            keyframeCount = 0
            clearTiles()
            tooFastNow = false
            Diagnostics.log("Record saved: \(reference.keyframes.count) keyframes, \(blurredKept) kept while still moving fast, \(Diagnostics.memory())")
            return reference
        } catch {
            // Short, and gone after a few seconds (Phil, 2026-11-18: a long warning stayed on the screen).
            let message = "Not enough detail yet. Move slowly, then tap the shutter again."
            self.error = message
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                if self.error == message { self.error = nil }
            }
            Diagnostics.log("Record save failed: \(error), \(Diagnostics.memory())")
            return nil
        }
    }

    /// Keeps the next camera frame as a keyframe, wherever the camera is.
    func captureNow() {
        captureNext = true
    }

    /// Stops the camera and throws away a reference that was started but not saved.
    func stop() {
        measurer.active = false
        session.pause()
        if let reference { ReferenceStore.delete(reference) }
        reference = nil
        capturing = false
        pendingSave = false
        showDots = false
        clearTiles()
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // The session delivers frames on the main queue (no delegateQueue is set).
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { self.handle(frame) }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = ARErrors.message(for: error)
        Diagnostics.log("Record session failed: \(error)")
        Task { @MainActor in
            self.error = message
            self.retryAfterFailure()
        }
    }

    private var failures = 0
    private var lastFailure = Date.distantPast

    /// A sensor that failed (another app took the camera, the phone got hot, a call) usually comes
    /// back within seconds. Try again up to three times instead of leaving a frozen screen.
    private func retryAfterFailure() {
        if Date().timeIntervalSince(lastFailure) > 60 { failures = 0 }
        lastFailure = Date()
        guard failures < 3, !capturing, !pendingSave, !saving else { return }
        failures += 1
        let attempt = failures
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !self.capturing, !self.pendingSave, !self.saving else { return }
            Diagnostics.log("Record: restarting the camera after a failure (try \(attempt))")
            self.error = nil
            self.prepare(useLiDAR: self.lastUseLiDAR, keepModels: true)
        }
    }

    /// When the camera was last taken away (the app in the background, a call), to tell a blink from a long absence.
    private var interruptedAt: Date?

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Diagnostics.log("Record interrupted")
        Task { @MainActor in self.interruptedAt = Date() }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Diagnostics.log("Record interruption ended")
        // After the app was away, ARKit tries to find its way back into the old coordinates and,
        // somewhere new, never does: the camera shows "Finding the room again" and measuring is
        // dead. With no reference being recorded there is nothing to get back to, so start fresh.
        Task { @MainActor in
            let away = self.interruptedAt.map { Date().timeIntervalSince($0) } ?? 0
            self.interruptedAt = nil
            // A recording that was running when the phone went away (and was not just waiting to save)
            // cannot carry on: the room map before and after would not line up, and ARKit sat on
            // "Finding the room again" for good. A short blink is fine; a long one starts over.
            if self.capturing, !self.pendingSave, !self.saving, away > 2.5 {
                Diagnostics.log("Record: thrown away after \(Int(away)) s away, starting the camera afresh")
                self.stop()
                self.prepare(useLiDAR: self.lastUseLiDAR, keepModels: true)
                self.error = "The recording was interrupted, so it was stopped. Tap the shutter to start again."
                return
            }
            guard !self.capturing, !self.pendingSave, !self.saving else { return }
            Diagnostics.log("Record: starting the camera afresh after the interruption")
            self.prepare(useLiDAR: self.lastUseLiDAR, keepModels: true)
        }
    }

    /// Without this, ARKit starts a new coordinate system after an interruption (a call, the app
    /// going to the background) and the keyframes before and after would not line up.
    nonisolated func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        true
    }

    /// Mapping status in steps, filled in between by how many points of the room ARKit has found.
    private func updateScanProgress(_ frame: ARFrame) {
        let count = frame.rawFeaturePoints?.points.count ?? 0
        if abs(count - pointCount) > 20 { pointCount = count }
        let points = Double(count)
        let progress: Double
        switch frame.worldMappingStatus {
        case .mapped: progress = 1
        case .extending: progress = 0.8 + min(0.15, points / 4000)
        case .limited: progress = 0.2 + min(0.5, points / 1000)
        default: progress = min(0.2, points / 1000)
        }
        // Only forwards while waiting to save, so the ring does not jump back.
        let next = pendingSave ? max(scanProgress, progress) : progress
        if abs(next - scanProgress) > 0.01 { scanProgress = next }
    }

    private var lastPose: (position: SIMD3<Float>, forward: SIMD3<Float>, time: TimeInterval)?
    /// Views kept while the phone was still swinging (it never slowed down in time): for the log.
    private var blurredKept = 0
    private var fastSince: Date?
    private var slowSince = Date.distantPast

    /// "Slower" shows after a third of a second of going too fast and stays for a second and a half, so it never flickers.
    private func noteSpeed(tooFast: Bool) {
        let now = Date()
        if tooFast {
            if fastSince == nil { fastSince = now }
            if let since = fastSince, now.timeIntervalSince(since) > 0.35 {
                slowSince = now
                if !tooFastNow { tooFastNow = true }
            }
        } else {
            fastSince = nil
            if tooFastNow, now.timeIntervalSince(slowSince) > 1.5 { tooFastNow = false }
        }
    }

    /// Something else (a free scan) that wants every camera frame.
    var frameTap: ((ARFrame) -> Void)?

    private func handle(_ frame: ARFrame) {
        frameTap?(frame)
        let isNormal: Bool
        if case .normal = frame.camera.trackingState { isNormal = true } else { isNormal = false }
        if trackingNormal != isNormal { trackingNormal = isNormal }
        if mappingStatus != frame.worldMappingStatus { mappingStatus = frame.worldMappingStatus }
        updateScanProgress(frame)
        saveIfReady()
        saveIfStuck()
        updateDots(frame)
        guard isNormal, var reference, reference.keyframes.count < maxKeyframes, pendingWrites < 3 else { return }

        let transform = frame.camera.transform
        let position = transform.columns.3.xyz
        let forward = -transform.columns.2.xyz
        // How fast the phone is moving and turning now, from the frame before: a view kept mid-swing is blurred.
        var turning: Float = 0
        var moving: Float = 0
        if let before = lastPose {
            let dt = Float(frame.timestamp - before.time)
            if dt > 0.001, dt < 0.5 {
                turning = acos(min(1, max(-1, simd_dot(forward, before.forward)))) / dt
                moving = simd_distance(position, before.position) / dt
            }
        }
        lastPose = (position, forward, frame.timestamp)
        // A long exposure (dim light) blurs at a slower swing: the limit comes down with it.
        let exposure = Float(min(max(frame.camera.exposureDuration, 1.0 / 120), 1.0 / 15))
        let turnLimit = min(0.5, 0.012 / exposure)
        let steady = turning < turnLimit && moving < 0.35
        if autoCapture { noteSpeed(tooFast: turning > turnLimit * 2.2 || moving > 0.9) }
        if captureNext {
            captureNext = false
        } else {
            guard autoCapture else { return }
            if let last = lastSaved {
                let moved = simd_distance(position, last.position)
                let turned = acos(min(1, max(-1, simd_dot(forward, last.forward))))
                if moved < minMove && turned < minTurn { return }
                // Due: wait for a steady moment, but not past half as far again, so no part of the sweep is missed.
                if !steady && moved < minMove * 1.6 && turned < minTurn * 1.6 { return }
                if !steady { blurredKept += 1 }
            }
            // Somewhere already kept (sweeping back over the same part): nothing new, and the views are limited.
            let seen = reference.keyframes.contains { kept in
                let pose = matrix4(kept.transform)
                return simd_distance(pose.columns.3.xyz, position) < minMove * 0.75
                    && simd_dot(-pose.columns.2.xyz, forward) > cos(minTurn * 0.75)
            }
            if seen {
                lastSaved = (position, forward)
                return
            }
        }
        lastSaved = (position, forward)
        // Copy what the keyframe needs now; never keep the frame itself.
        let snapshot = FrameSnapshot(frame)

        let index = reference.keyframes.count
        let keyframe = snapshot.keyframe(
            imageFile: String(format: "frame_%04d.jpg", index),
            depthFile: String(format: "depth_%04d.bin", index),
            transform: transform)
        reference.keyframes.append(keyframe)
        self.reference = reference
        keyframeCount = reference.keyframes.count
        updateTiles()

        let folder = ReferenceStore.folder(for: reference.id)
        let context = ciContext
        pendingWrites += 1
        writeQueue.async {
            snapshot.write(keyframe, to: folder, context: context)
            Task { @MainActor in self.pendingWrites -= 1 }
        }
    }
}

/// The points a scan has covered so far. Only touched on the recorder's dots queue.
final class ScanCloud: @unchecked Sendable {
    static let maxPoints = 100_000
    /// One dot per cube this size, so the dots stay spaced out and the set shows between them.
    static let spacing: Float = 0.03
    static let color = SIMD3<Float>(1, 0.84, 0.1)
    private(set) var cloud = GhostCore.Cloud()
    private var filled = [SIMD3<Int32>: Int32]()

    func reset() {
        cloud = GhostCore.Cloud()
        filled = [:]
    }

    func add(depth: [Float], camera: PinholeCamera) {
        let w = camera.width
        let h = camera.height
        guard depth.count == w * h else { return }
        var points: [SIMD3<Float>] = []
        for v in stride(from: 0, to: h, by: 4) {
            for u in stride(from: 0, to: w, by: 4) {
                let d = depth[v * w + u]
                guard d > 0.1, d < GhostCore.maxRange else { continue }
                points.append(camera.unproject(u: Float(u), v: Float(v), depth: d))
            }
        }
        add(points: points)
    }

    func add(points: [SIMD3<Float>]) {
        for point in points where cloud.positions.count < ScanCloud.maxPoints {
            let q = (point / ScanCloud.spacing).rounded(.down)
            let c = SIMD3<Int32>(Int32(q.x), Int32(q.y), Int32(q.z))
            guard filled[c] == nil else { continue }
            filled[c] = Int32(cloud.positions.count)
            cloud.positions.append(point)
            cloud.colors.append(ScanCloud.color)
        }
    }
}

extension Recorder {
    /// Adds what the camera sees now to the scan's dots and draws them all, a few times a
    /// second on a background queue.
    fileprivate func updateDots(_ frame: ARFrame) {
        guard showDots, !dotsBusy, viewport != .zero, Date().timeIntervalSince(lastDots) > 0.2 else { return }
        if case .normal = frame.camera.trackingState {} else { return }
        lastDots = Date()
        dotsBusy = true
        let full = CVPixelBufferGetWidth(frame.capturedImage)
        let fullHeight = CVPixelBufferGetHeight(frame.capturedImage)
        let transform = frame.camera.transform
        let intrinsics = frame.camera.intrinsics
        var depth: (values: [Float], width: Int, height: Int)?
        if let depthMap = frame.sceneDepth?.depthMap {
            depth = (DepthMap.floats(DepthMap.copy(depthMap)), CVPixelBufferGetWidth(depthMap), CVPixelBufferGetHeight(depthMap))
        }
        let tracked = frame.rawFeaturePoints?.points ?? []
        let placement = Restorer.Placement(
            display: frame.displayTransform(for: Screen.orientation, viewportSize: viewport), viewport: viewport)
        let context = ciContext
        let scan = scanCloud
        dotsQueue.async {
            if let depth {
                scan.add(depth: depth.values, camera: PinholeCamera(
                    cameraToWorld: transform, intrinsics: intrinsics, imageWidth: full, width: depth.width, height: depth.height))
            }
            scan.add(points: tracked)
            // A third of the camera's size, one pixel per dot: small dots with the set between them.
            let screen = PinholeCamera(
                cameraToWorld: transform, intrinsics: intrinsics, imageWidth: full, width: full / 3, height: fullHeight / 3)
            var cloud = scan.cloud
            cloud.colors = Array(repeating: ScanCloud.color, count: cloud.positions.count)
            let drawn = GhostCore.renderDots(surface: cloud, states: nil, camera: screen, strength: 0.9, size: 0)
            let image = Ghost3D.image(drawn, width: screen.width, height: screen.height)
                .flatMap { Restorer.render($0, placement: placement, context: context) }
            Task { @MainActor in
                self.dotsBusy = false
                if self.showDots { self.scanDots = image }
            }
        }
    }
}

/// The parts of an ARFrame a keyframe needs, copied out so the frame can be released.
struct FrameSnapshot: @unchecked Sendable {
    let image: CIImage
    let intrinsics: simd_float3x3
    let imageWidth: Int
    let imageHeight: Int
    let depth: Data?
    let depthWidth: Int
    let depthHeight: Int
    /// The first saved depth map's format and contents go in the feedback log once per launch.
    static var loggedDepth = false

    init(_ frame: ARFrame) {
        let pixels = frame.capturedImage
        // Copy the camera image so ARKit can reuse its buffer.
        image = CIImage(cvPixelBuffer: pixels).copyRendered()
        intrinsics = frame.camera.intrinsics
        imageWidth = CVPixelBufferGetWidth(pixels)
        imageHeight = CVPixelBufferGetHeight(pixels)
        if let sceneDepth = frame.sceneDepth {
            let depthMap = sceneDepth.depthMap
            // Unsure LiDAR readings (edges, dark or shiny surfaces) are dropped: they cause false
            // highlights and stray 3D ghost points.
            let kept = DepthMap.copy(depthMap, keepingOnly: sceneDepth.confidenceMap)
            if !FrameSnapshot.loggedDepth {
                FrameSnapshot.loggedDepth = true
                let raw = DepthMap.floats(DepthMap.copy(depthMap))
                let confidence = sceneDepth.confidenceMap.map(DepthMap.bytes)
                let format = sceneDepth.confidenceMap.map(DepthMap.describe) ?? "none"
                Diagnostics.log("Depth \(DepthMap.describe(depthMap)): raw \(DepthMap.stats(raw, confidence: confidence)); confidence \(format), trusted \(DepthMap.confidence(sceneDepth.confidenceMap) != nil); kept \(DepthMap.stats(DepthMap.floats(kept), confidence: nil))")
            }
            depth = kept
            depthWidth = CVPixelBufferGetWidth(depthMap)
            depthHeight = CVPixelBufferGetHeight(depthMap)
        } else {
            depth = nil
            depthWidth = 0
            depthHeight = 0
        }
    }
}

extension FrameSnapshot {
    /// Describes this frame as a keyframe; `depthFile` is dropped when there is no LiDAR depth.
    func keyframe(imageFile: String, depthFile: String, transform: simd_float4x4) -> Keyframe {
        Keyframe(
            imageFile: imageFile,
            depthFile: depth == nil ? nil : depthFile,
            transform: flatten(transform),
            intrinsics: flatten(intrinsics),
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            depthWidth: depthWidth,
            depthHeight: depthHeight)
    }

    /// Saves the photo (and depth) under the keyframe's file names. Slow: call off the main thread.
    /// Photos are stored at most 1280 pixels wide, enough for the ghost, to save space; the
    /// keyframe keeps the camera's full size, which its intrinsics refer to.
    func write(_ keyframe: Keyframe, to folder: URL, context: CIContext) {
        let scale = min(1, 1280 / max(image.extent.width, 1))
        let stored = scale < 1 ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : image
        if let jpeg = context.jpegRepresentation(
            of: stored, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.85])
        {
            try? jpeg.write(to: folder.appendingPathComponent(keyframe.imageFile))
        }
        if let depthFile = keyframe.depthFile, let depth {
            try? depth.write(to: folder.appendingPathComponent(depthFile))
        }
    }
}

private let snapshotContext = CIContext()

extension CIImage {
    /// Renders the image into a new bitmap-backed CIImage, detaching it from the source buffer.
    func copyRendered() -> CIImage {
        guard let cg = snapshotContext.createCGImage(self, from: extent) else { return self }
        return CIImage(cgImage: cg)
    }
}
