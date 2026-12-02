import Foundation
import RealityKit
import SwiftUI

/// One scan on disk: Documents/Scans/<name>/ holds Images/, Checkpoint/ and, once built, model.usdz.
struct ScanFolder: Identifiable, Hashable {
    let url: URL
    var id: URL { url }
    var name: String { url.lastPathComponent }
    private var titleFile: URL { url.appendingPathComponent("title.txt") }
    /// What the scan is called on screen: the name the person gave it, else its folder's name (Phil, 2026-11-18:
    /// rename scans). The folder and files keep their names, so nothing that refers to them breaks.
    var title: String {
        let given = (try? String(contentsOf: titleFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return given.isEmpty ? name : given
    }
    func rename(to text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean == name {
            try? FileManager.default.removeItem(at: titleFile)
        } else {
            try? clean.write(to: titleFile, atomically: true, encoding: .utf8)
        }
    }
    /// The name a scan model file goes by when placed: its title.
    static func title(ofModelAt file: URL) -> String? {
        guard file.path.contains("/Scans/") else { return nil }
        let given = (try? String(contentsOf: file.deletingLastPathComponent().appendingPathComponent("title.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return given.isEmpty ? nil : given
    }
    var images: URL { url.appendingPathComponent("Images", isDirectory: true) }
    var checkpoint: URL { url.appendingPathComponent("Checkpoint", isDirectory: true) }
    var model: URL { url.appendingPathComponent("\(name).usdz") }
    var hasModel: Bool { FileManager.default.fileExists(atPath: model.path) }
    /// The first build: everything the pictures saw, before cropping.
    var full: URL { url.appendingPathComponent("\(name) full.usdz") }
    var hasFull: Bool { FileManager.default.fileExists(atPath: full.path) }
    private var boundsFile: URL { url.appendingPathComponent("session-bounds.json") }

    func saveSessionBounds(_ box: CropBox) {
        try? JSONEncoder().encode(box).write(to: boundsFile)
    }

    var sessionBounds: CropBox? {
        (try? Data(contentsOf: boundsFile)).flatMap { try? JSONDecoder().decode(CropBox.self, from: $0) }
    }
    var created: Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }
    var imageCount: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: images.path).filter { $0.lowercased().hasSuffix(".heic") || $0.lowercased().hasSuffix(".jpg") }.count) ?? 0
    }

    static var root: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Scans", isDirectory: true)  // Files > Reset > Scans
    }

    static func new() throws -> ScanFolder {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let folder = ScanFolder(url: root.appendingPathComponent("Scan \(f.string(from: Date()))", isDirectory: true))
        try FileManager.default.createDirectory(at: folder.images, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.checkpoint, withIntermediateDirectories: true)
        return folder
    }

    static func all() -> [ScanFolder] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        return urls.filter { $0.hasDirectoryPath }.map { ScanFolder(url: $0) }.sorted { $0.created > $1.created }
    }
}

/// Scan lines go into Reset's feedback log.
enum ScanLog {
    static func add(_ line: String) { Diagnostics.log("Scan: " + line) }
}

/// Drives Apple's Object Capture: ObjectCaptureSession takes the pictures (with its own guidance
/// dial and point cloud), then PhotogrammetrySession builds a real-size USDZ on the phone.
/// This follows the flow of Apple's "Guided Capture" sample rather than our own scanning maths.
@MainActor
final class ScanModel: ObservableObject {
    enum Phase: Equatable {
        case unsupported(String)
        case starting
        case ready          // camera on, nothing chosen yet
        case detecting      // box around the object, adjustable
        case capturing      // pictures being taken automatically
        case passDone       // a full turn is done: another pass, flip, or finish
        case finishing      // session writing its last pictures
        case building(Double) // photogrammetry progress 0...1
        case cropping(ScanFolder) // whole area built; choose what to keep
        case person(ScanFolder)   // "Scan a person": the person's dots, to make a posable person
        case done(ScanFolder)
        case failed(String)
    }

    @Published var phase: Phase = .starting
    @Published var hint: String = ""
    @Published var shots = 0
    @Published var maxShots = 0
    @Published var passes = 1
    @Published var library: [ScanFolder] = ScanFolder.all()
    /// Phil, 2026-11-20: "Should we have a scan a person mode". After the build the room is cut away and just the
    /// person is built again from the same photos, then the dots for making a posable person open. Remembered.
    @Published var personMode = UserDefaults.standard.bool(forKey: "scanPersonMode") {
        didSet {
            UserDefaults.standard.set(personMode, forKey: "scanPersonMode")
            if personMode != oldValue { switchedMode() }
        }
    }
    /// Person mode: the phone stands still and the person turns on the spot (back camera, body tracking), instead of
    /// someone walking round them. Remembered.
    @Published var personTurn = UserDefaults.standard.bool(forKey: "scanPersonTurn") && OwnCapture.turningSupported {
        didSet {
            UserDefaults.standard.set(personTurn, forKey: "scanPersonTurn")
        }
    }
    /// Turning on the spot in front of the selfie camera, to watch yourself on the screen (Phil, 2026-11-22).
    @Published var personSelfie = UserDefaults.standard.bool(forKey: "scanPersonSelfie") && OwnCapture.selfieTurnSupported {
        didSet {
            UserDefaults.standard.set(personSelfie, forKey: "scanPersonSelfie")
        }
    }
    /// The Person ways: 0 walk round, 1 turn on the spot (back camera), 2 selfie turn.
    var personWay: Int {
        get { !personTurn ? 0 : personSelfie ? 2 : 1 }
        set {
            ScanLog.add("Person: \(["walk round", "turn on the spot", "selfie turn"][max(0, min(2, newValue))])")
            // Both changed, then the camera restarts once.
            let before = personWay
            personTurn = newValue != 0
            personSelfie = newValue == 2
            if personWay != before, ownCamera, phase == .ready, let folder {
                own.session.pause()
                startOwn(folder, recording: false)
            }
        }
    }
    var turningOnSpot: Bool { ownCamera && own.turning }
    static let personWords = "Building just the person in more detail"
    /// Words under the progress ring while building.
    @Published var buildingWords = "Building the 3D model on the phone"
    /// A line on the done screen: a Person scan with no person in the pictures was kept as an object.
    @Published var doneNote: String?

    @Published private(set) var session: ObjectCaptureSession?
    /// Reset's own camera is taking the pictures (Apple's capture took none on this phone).
    @Published private(set) var ownCamera = false
    let own = OwnCapture()
    /// Remembered once Apple's capture has stalled on this phone, so later scans start with Reset's camera.
    private static var prefersOwn: Bool {
        get { UserDefaults.standard.bool(forKey: "scanOwnCamera") }
        set { UserDefaults.standard.set(newValue, forKey: "scanOwnCamera") }
    }
    private var folder: ScanFolder?
    private var tasks: [Task<Void, Never>] = []
    private var poll: Timer?
    private var buildTask: Task<Void, Never>?

    /// iOS 17 needs Apple's box round the object; from iOS 18 capture starts without one.
    static var usesBox: Bool {
        if #available(iOS 18.0, *) { return false }
        return true
    }

    static var supported: Bool { ObjectCaptureSession.isSupported }

    func start(retry: Bool = false) {
        if !retry { retried = false }
        doneNote = nil
        startedAt = Date()
        lastPolled = ""
        guard ObjectCaptureSession.isSupported else {
            phase = .unsupported(DeviceSupport.apology("3D scanning"))
            ScanLog.add("Object Capture not supported on this device")
            return
        }
        stopSession()
        // Scans started and abandoned before any picture leave empty folders; tidy them away.
        for old in ScanFolder.all() where old.imageCount == 0 && !old.hasModel && !old.hasFull {
            try? FileManager.default.removeItem(at: old.url)
        }
        library = ScanFolder.all()
        do {
            let folder = try ScanFolder.new()
            self.folder = folder
            // A person scan needs to know where each photo was taken, which only Reset's own camera records.
            if Self.prefersOwn || personMode {
                startOwn(folder, recording: false)
                return
            }
            var config = ObjectCaptureSession.Configuration()
            config.checkpointDirectory = folder.checkpoint
            config.isOverCaptureEnabled = false
            let session = ObjectCaptureSession()
            session.start(imagesDirectory: folder.images, configuration: config)
            self.session = session
            lastState = ""
            shots = 0
            passes = 1
            phase = .starting
            hint = ""
            ScanLog.add("Session start: \(folder.name)")
            watch(session)
        } catch {
            phase = .failed("Couldn't make the scan folder: \(error.localizedDescription)")
            ScanLog.add("Folder error: \(error)")
        }
    }

    /// Reset's own camera takes over: for a new scan, or in the middle of one where Apple's capture took nothing.
    private func startOwn(_ folder: ScanFolder, recording: Bool) {
        ownCamera = true
        shots = 0
        maxShots = OwnCapture.maxShots
        passes = 1
        hint = ""
        own.begin(folder, turning: personMode && personTurn, selfie: personSelfie)
        // Phil, 2026-11-24: an object scan came out upside down and then offered a skeleton. How the pictures are
        // taken is written down with them, so the finished model is handled for what it really is.
        folder.setKind(ownKind)
        own.recording = recording
        phase = recording ? .capturing : .ready
        ScanLog.add("Own camera start: \(folder.name), recording \(recording)")
        poll?.invalidate()
        poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// How Reset's own camera is taking the pictures, from the mode chosen now.
    private var ownKind: ScanFolder.Kind {
        own.selfieTurn ? .selfie : own.turning ? .turn : personMode ? .person : .object
    }

    /// Person mode needs Reset's own camera: Apple's capture, not yet recording, is swapped for it.
    private func switchedMode() {
        ScanLog.add("Mode: \(personMode ? "person" : "object")")
        if ownCamera, phase == .ready, let folder, own.turning != (personMode && personTurn) || own.selfieTurn != (personMode && personTurn && personSelfie) {
            own.session.pause()
            startOwn(folder, recording: false)
            return
        }
        guard personMode, session != nil, phase == .ready || phase == .starting else { return }
        session?.cancel()
        stopSession()
        phase = .starting
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard let self, let folder = self.folder else { return }
            self.startOwn(folder, recording: false)
        }
    }

    private func switchToOwn() {
        guard let session, let folder else { return }
        ScanLog.add("Apple's capture is taking no pictures: switching to Reset's own camera")
        Self.prefersOwn = true
        session.cancel()
        stopSession()
        phase = .starting
        hint = ""
        Task { [weak self] in
            // Apple's session lets go of the camera first.
            try? await Task.sleep(nanoseconds: 900_000_000)
            self?.startOwn(folder, recording: true)
        }
    }

    private func watch(_ session: ObjectCaptureSession) {
        tasks.append(Task { [weak self] in
            for await state in session.stateUpdates {
                self?.stateChanged(state)
            }
        })
        tasks.append(Task { [weak self] in
            for await feedback in session.feedbackUpdates {
                self?.hint = Self.text(for: feedback)
                ScanLog.add("Feedback: \(feedback.map { "\($0)" }.sorted().joined(separator: ", "))")
            }
        })
        poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private var lastPolled = ""
    private var startedAt = Date()
    private var retried = false

    private func tick() {
        if ownCamera {
            shots = own.shots
            let text: String
            if own.turning {
                text = !own.seesBody ? "Whole body in view" : own.tooFast ? "Turn slower" : phase == .capturing ? String(format: "%.0f°", min(360, abs(own.turned) * 180 / .pi)) : ""
            } else {
                // Phil's 1422 scan was taken at ISO 3152: dim light gives noisy, blurred pictures and a builder that
                // places some of them wrongly. Before recording (once it starts, the light is held) the torch is offered.
                let dim = phase == .ready && Torch.shared.available && !Torch.shared.on && OwnCapture.dim
                text = !own.tracking ? "Move slowly" : own.tooFast ? "Slow down" : dim ? "Dim light: turn the torch on" : ""
            }
            if hint != text { hint = text }
            if phase == .capturing, shots >= OwnCapture.maxShots || own.turnedRound { finish() }
            return
        }
        guard let session else { return }
        // The state is read here as well as listened for: on Phil's phone (build 1306) no state ever arrived and the
        // camera stayed black.
        let polled = "\(session.state)"
        if polled != lastPolled {
            lastPolled = polled
            ScanLog.add("Polled state: \(polled)")
            stateChanged(session.state)
        }
        if phase == .starting, Date().timeIntervalSince(startedAt) > 6 {
            if retried {
                ScanLog.add("Camera never started (state \(polled)), giving up")
                session.cancel()
                stopSession()
                phase = .failed("The scanning camera didn't start. Close other camera apps, then tap Start again.")
            } else {
                ScanLog.add("Camera not started after 6 s (state \(polled)), trying once more")
                retried = true
                session.cancel()
                stopSession()
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    self?.start(retry: true)
                }
            }
            return
        }
        let taken = session.numberOfShotsTaken
        if taken != shots { lastShotAt = Date() }
        shots = taken
        maxShots = session.maximumNumberOfInputImages
        // Apple takes pictures by itself as the phone moves, but on Phil's phone (build 1307) it took none in 44 s.
        // When a second goes by with no picture, one is asked for here, so a scan always fills.
        if phase == .capturing, Date().timeIntervalSince(lastShotAt) > 1.0 {
            if session.canRequestImageCapture {
                if ownShots == 0 {
                    var auto = "unknown"
                    if #available(iOS 18.0, *) { auto = "\(session.isAutoCaptureEnabled)" }
                    ScanLog.add("No automatic pictures: taking one a second (auto capture \(auto))")
                }
                ownShots += 1
                lastShotAt = Date()
                session.requestImageCapture()
            } else if !loggedCannot, Date().timeIntervalSince(lastShotAt) > 5 {
                loggedCannot = true
                ScanLog.add("Pictures can't be asked for either (tracking \(session.cameraTracking), feedback \(hint))")
                switchToOwn()
                return
            }
        }
        if phase == .capturing && Self.usesBox && session.userCompletedScanPass {
            phase = .passDone
            ScanLog.add("Pass \(passes) done, \(shots) pictures")
        }
    }

    private var lastState = ""
    private var lastShotAt = Date()
    private var ownShots = 0
    private var loggedCannot = false

    private func stateChanged(_ state: ObjectCaptureSession.CaptureState) {
        // Heard and polled: act once on each.
        let name = "\(state)"
        guard name != lastState else { return }
        lastState = name
        ScanLog.add("State: \(state)")
        switch state {
        case .initializing: phase = .starting
        case .ready: phase = .ready
        case .detecting: phase = .detecting
        case .capturing:
            if phase != .passDone {
                if phase != .capturing {
                    lastShotAt = Date()
                    ownShots = 0
                    loggedCannot = false
                }
                phase = .capturing
            }
        case .finishing: phase = .finishing
        case .completed: build()
        case .failed(let error):
            ScanLog.add("Session failed: \(error)")
            stopSession()
            phase = .failed("Scanning stopped: \(error.localizedDescription)")
        @unknown default: break
        }
    }

    // MARK: Shutter actions

    /// One button does the next step, like a camera shutter.
    func shutter() {
        if ownCamera {
            switch phase {
            case .ready:
                // Written again now: Phil (2026-11-25, 1421) chose Object after the camera had started in Person, and
                // the scan was still marked a person, so the object cut-outs were never used.
                if let folder { folder.setKind(ownKind) }
                own.recording = true
                phase = .capturing
                ScanLog.add("Own camera: record start, \(ownKind.rawValue)")
            case .capturing:
                finish()
            default: break
            }
            return
        }
        guard let session else { return }
        switch phase {
        case .ready:
            // Area mode (iOS 18+): no box, just record and walk round, like Scaniverse.
            if #available(iOS 18.0, *) {
                session.startCapturing()
                ScanLog.add("Record start (area mode, no box)")
            } else if !session.startDetecting() {
                hint = "Point at the object, then tap again."
            }
        case .detecting:
            session.startCapturing()
        case .capturing, .passDone:
            finish()
        default: break
        }
    }

    func resetBox() { session?.resetDetection() }

    func anotherPass(flipped: Bool) {
        guard let session else { return }
        if flipped { session.beginNewScanPassAfterFlip() } else { session.beginNewScanPass() }
        passes += 1
        phase = flipped ? .detecting : .capturing
        ScanLog.add("Pass \(passes) begins\(flipped ? " after flip" : "")")
    }

    func finish() {
        if ownCamera {
            guard let folder, phase == .capturing else { return }
            phase = .finishing
            let count = own.shots
            ScanLog.add("Own camera: finish with \(count) pictures")
            Task { [weak self] in
                guard let self else { return }
                await self.own.end()
                self.stopSession()
                if count < 10 {
                    try? FileManager.default.removeItem(at: folder.url)
                    self.folder = nil
                    self.phase = .failed("Only \(count) pictures were taken, too few for a model. Walk slowly all the way round the object before stopping.")
                } else {
                    self.build(folder)
                }
            }
            return
        }
        guard let session else { return }
        ScanLog.add("Finish with \(session.numberOfShotsTaken) pictures, \(ownShots) asked for here")
        if session.numberOfShotsTaken < 10 {
            // Too few to build anything: say so instead of a failed build.
            let count = session.numberOfShotsTaken
            session.cancel()
            stopSession()
            if let folder { try? FileManager.default.removeItem(at: folder.url) }
            folder = nil
            phase = .failed("Only \(count) pictures were taken, too few for a model. Walk slowly all the way round the object before stopping.")
            return
        }
        session.finish()
        phase = .finishing
    }

    func cancel() {
        if ownCamera {
            own.recording = false
            own.session.pause()
        }
        session?.cancel()
        stopSession()
        if let folder { try? FileManager.default.removeItem(at: folder.url) }
        folder = nil
        // Only one capture session may exist; give the old one a moment to shut down.
        phase = .starting
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self?.start()
        }
    }

    /// Leaving the scanner: the camera is given back, and a scan with no pictures leaves nothing behind. A build
    /// that is running carries on.
    func close() {
        if ownCamera {
            own.recording = false
            own.session.pause()
            stopSession()
            if let folder, !folder.hasModel, !folder.hasFull, phase == .ready || phase == .capturing || phase == .starting {
                try? FileManager.default.removeItem(at: folder.url)
            }
            ScanLog.add("Closed (own camera)")
            return
        }
        guard session != nil else { return }
        session?.cancel()
        stopSession()
        if let folder, folder.imageCount == 0, !folder.hasModel, !folder.hasFull { try? FileManager.default.removeItem(at: folder.url) }
        ScanLog.add("Closed")
    }

    private func stopSession() {
        tasks.forEach { $0.cancel() }
        tasks = []
        poll?.invalidate()
        poll = nil
        session = nil
        ownCamera = false
    }

    // MARK: Building the model

    /// The capture session must be gone before photogrammetry runs (both need the GPU and memory).
    private func build() {
        guard let folder else { return }
        stopSession()
        build(folder)
    }

    /// Builds a model from a scan's pictures. Without a crop, the whole area is built into
    /// `full` and the crop screen opens; with one, Apple rebuilds just what is inside the box
    /// (reusing the first build's checkpoint) into the final model.
    func build(_ folder: ScanFolder, crop: CropBox? = nil) {
        if session != nil {
            // Started from the library: drop the live capture and its empty folder first.
            session?.cancel()
            stopSession()
            if let live = self.folder, live != folder, live.imageCount == 0 { try? FileManager.default.removeItem(at: live.url) }
        }
        self.folder = folder
        phase = .building(0)
        buildingWords = "Building the 3D model on the phone"
        hint = ""
        let out = crop == nil ? folder.full : folder.model
        try? FileManager.default.removeItem(at: out)
        if let crop {
            ScanLog.add("Crop build start: \(folder.name), box \(crop.min) to \(crop.max)")
        } else {
            ScanLog.add("Build start: \(folder.name), \(folder.imageCount) pictures")
        }
        buildTask = Task { [weak self] in
            // Let the capture session release the camera and memory before photogrammetry starts.
            try? await Task.sleep(nanoseconds: 500_000_000)
            do {
                guard PhotogrammetrySession.isSupported else {
                    throw NSError(domain: "Scan", code: 1, userInfo: [NSLocalizedDescriptionKey: DeviceSupport.apology("building 3D models")])
                }
                defer {
                    try? FileManager.default.removeItem(at: ScanCutOut.marker(folder))
                    try? FileManager.default.removeItem(at: ScanCutOut.images(folder))
                }
                // An object from Reset's own pictures: the builder gets pictures with the room round the object
                // painted out (2026-11-24), written to their own folder (2026-11-28, see ScanCutOut).
                var cutOuts: ScanCutOut.Prepared?
                if crop == nil, folder.cameras != nil, folder.kind == .object {
                    self?.buildingWords = "Finding the object in each picture"
                    let owner = self
                    let report: @Sendable (Double) -> Void = { fraction in
                        Task { @MainActor in owner?.phase = .building(fraction) }
                    }
                    cutOuts = await Task.detached(priority: .userInitiated) { () -> ScanCutOut.Prepared? in
                        ScanCutOut.noteStops()
                        return ScanCutOut.prepare(folder, progress: report)
                    }.value
                    guard !Task.isCancelled else { return }
                    self?.buildingWords = "Building the 3D model on the phone"
                    if cutOuts == nil { ScanLog.add("Cut-outs: not used, building from the whole pictures") }
                }
                if let cutOuts {
                    var config = PhotogrammetrySession.Configuration()
                    let cutCheckpoint = folder.url.appendingPathComponent("Checkpoint cut-outs", isDirectory: true)
                    try? FileManager.default.removeItem(at: cutCheckpoint)
                    try? FileManager.default.createDirectory(at: cutCheckpoint, withIntermediateDirectories: true)
                    config.checkpointDirectory = cutCheckpoint
                    // Left behind only if the app stops while building (ScanCutOut.noteStops counts it next time).
                    try? Data().write(to: ScanCutOut.marker(folder))
                    ScanLog.add("Cut-outs: building from \(cutOuts.found) cut-out pictures, " + Diagnostics.memory())
                    do {
                        if try await self?.runBuilder(input: cutOuts.images, config: config, folder: folder, out: out, crop: nil) == true,
                           FileManager.default.fileExists(atPath: out.path) {
                            // Phil's 1430 scan: with the room painted out the builder placed only 63 of 99 pictures
                            // and the model came out the wrong size. Then the whole pictures are built instead.
                            if self?.fitSaved == true {
                                try? FileManager.default.removeItem(at: cutCheckpoint)
                                self?.built(folder, cropped: false)
                                return
                            }
                            ScanLog.add("Cut-outs: too few pictures lined up, building from the whole pictures")
                        } else {
                            ScanLog.add("Cut-outs: the build gave no model, building from the whole pictures")
                        }
                    } catch {
                        ScanLog.add("Cut-outs: the build failed (\(error)), building from the whole pictures")
                    }
                    try? FileManager.default.removeItem(at: ScanCutOut.marker(folder))
                    try? FileManager.default.removeItem(at: cutCheckpoint)
                    try? FileManager.default.removeItem(at: out)
                    try? FileManager.default.removeItem(at: folder.fitFile)
                    try? FileManager.default.removeItem(at: ScanCutOut.images(folder))
                    guard !Task.isCancelled else { return }
                    self?.phase = .building(0)
                }
                var config = PhotogrammetrySession.Configuration()
                config.checkpointDirectory = folder.checkpoint
                guard try await self?.runBuilder(input: folder.images, config: config, folder: folder, out: out, crop: crop) == true else {
                    if !Task.isCancelled { self?.phase = .failed("Building was cancelled.") }
                    return
                }
                self?.built(folder, cropped: crop != nil)
            } catch {
                ScanLog.add("Build failed: \(error)")
                self?.phase = .failed("Couldn't build the model: \(error.localizedDescription). The pictures are kept; try Build again from the library.")
                self?.library = ScanFolder.all()
            }
        }
    }

    /// The last build lined up with Reset's own camera places (with three quarters of the pictures or more).
    private var fitSaved = false

    /// One run of Apple's builder on a folder of pictures. True when it finished, false when it was cancelled.
    private func runBuilder(input: URL, config: PhotogrammetrySession.Configuration, folder: ScanFolder, out: URL, crop: CropBox?) async throws -> Bool {
        fitSaved = false
        let session = try PhotogrammetrySession(input: input, configuration: config)
        if let crop {
            let geometry = PhotogrammetrySession.Request.Geometry(bounds: BoundingBox(min: crop.min, max: crop.max))
            try session.process(requests: [.modelFile(url: out, detail: .reduced, geometry: geometry)])
        } else {
            // Bounds come back in the session's own space, which the crop box must be in.
            // Pictures from Reset's own camera carry no size or which way is up: the builder's idea of where
            // each was taken is asked for too (by picture name), to line the model up with the room afterwards.
            try session.process(requests: folder.cameras == nil ? [.modelFile(url: out), .bounds] : [.modelFile(url: out), .bounds, .poses])
        }
        for try await output in session.outputs {
            switch output {
            case .requestProgress(_, let fraction):
                phase = .building(fraction)
            case .requestComplete(_, let result):
                if case .bounds(let b) = result {
                    ScanLog.add("Session bounds: \(b.min) to \(b.max)")
                    folder.saveSessionBounds(CropBox(min: b.min, max: b.max))
                } else if case .poses(let poses) = result {
                    fitSaved = Self.saveFit(poses, folder: folder)
                } else {
                    ScanLog.add("Model saved: \(out.lastPathComponent)")
                }
            case .requestError(_, let error):
                throw error
            case .processingComplete:
                return true
            case .processingCancelled:
                return false
            default:
                break
            }
        }
        return !Task.isCancelled
    }

    private func built(_ folder: ScanFolder, cropped: Bool) {
        library = ScanFolder.all()
        doneNote = nil
        if !cropped, folder.hasFull, folder.cameras != nil {
            // Reset's own pictures: no crop step yet (the builder's space is not upright), the model is made real
            // size and upright and that is it. A Person scan first checks there is a person in the pictures: Phil
            // (2026-11-24) scanned an object with Person still chosen from before and was offered a skeleton.
            let kind: ScanFolder.Kind = folder.kind ?? (personMode ? ScanFolder.Kind.person : ScanFolder.Kind.object)
            guard kind == .person else {
                finishOwn(folder, person: kind != .object)
                return
            }
            buildingWords = "Looking for the person"
            phase = .building(1)
            buildTask = Task { [weak self] in
                let seen = await Task.detached(priority: .userInitiated) { ScanPersonCheck.picturesShowPerson(folder) }.value
                guard !Task.isCancelled else { return }
                if !seen {
                    ScanLog.add("Person mode, but no person in the pictures: kept as an object scan")
                    self?.doneNote = "No person in the pictures, so it's kept as an object."
                }
                self?.finishOwn(folder, person: seen)
            }
            return
        }
        if cropped {
            phase = folder.hasModel ? .done(folder) : .failed("The cropped model wasn't written. Try Crop again from the library.")
        } else if folder.hasFull {
            phase = .cropping(folder)
        } else {
            phase = .failed("The model file wasn't written. The pictures are kept; try Build again from the library.")
        }
    }

    /// Own-camera scan built: written real size and upright, then the person's steps for a person, else done.
    private func finishOwn(_ folder: ScanFolder, person: Bool) {
        buildingWords = "Building the 3D model on the phone"
        var fit = folder.fit
        var ok = ScanBake.bake(folder.full, to: folder.model, fit: fit)
        // Phil, 2026-11-22: a Selfie turn person came out upside down. Pictures taken by a phone standing still
        // while the person turns lie in a flat ring round them, and a flat ring fits just as well either way up.
        // Then the model's own shape decides: a standing person is wider at the shoulders than at the ankles.
        // Only for people: an object can be wider at the bottom (a lamp, a vase) and was turned over (2026-11-24).
        if person, ok, var known = fit, let cameras = folder.cameras, ScanBake.flatRing(cameras), let upright = ScanBake.standsUpright(folder.model), !upright {
            let q = simd_quatf(angle: .pi, axis: SIMD3(1, 0, 0)) * known.quaternion
            known.rotation = [q.imag.x, q.imag.y, q.imag.z, q.real]
            if let data = try? JSONEncoder().encode(known) { try? data.write(to: folder.fitFile) }
            fit = known
            ok = ScanBake.bake(folder.full, to: folder.model, fit: fit)
            ScanLog.add("Own camera model: pictures in a flat ring and the model stood on its head, turned the right way up")
        }
        ScanLog.add("Own camera model: fit \(fit.map { String(format: "scale %.3f, error %.3f m", $0.scale, $0.error) } ?? "none"), written \(ok), \(person ? "person" : "object")")
        library = ScanFolder.all()
        guard ok else { phase = .failed("The model couldn't be saved."); return }
        if person, ScanPersonDetail.canRebuild(folder) {
            buildPerson(folder)
        } else {
            phase = .done(folder)
        }
    }

    /// "Scan a person": the room is cut away round the person and just the person is built again from the same photos
    /// (about four times the detail on the face), then the person's dots open. Anything that goes wrong leaves the
    /// scan as it is, ready for Place or for Make a posable person from the gallery.
    private func buildPerson(_ folder: ScanFolder) {
        phase = .building(0)
        buildingWords = Self.personWords
        buildTask = Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) { () -> (SIMD3<Float>, SIMD3<Float>)? in
                guard let person = ScanPersonDetail.personBox(folder) else { return nil }
                return ScanPersonDetail.builderBox(folder, low: person.0, high: person.1)
            }.value
            guard let box else {
                self?.phase = .person(folder)
                return
            }
            do {
                try await ScanPersonDetail.rebuild(folder, box: box) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        if case .building = self?.phase { self?.phase = .building(fraction) }
                    }
                }
                // A detailed build that doesn't read as a person goes; the scan as it is is used instead.
                let check = await Task.detached(priority: .userInitiated) { ScanCharacterMaker.prepare(folder) }.value
                if case .failure(let failure) = check {
                    try? FileManager.default.removeItem(at: ScanPersonDetail.file(folder))
                    ScanPersonDetail.skip(folder)
                    ScanLog.add("Person build didn't read as a person (\(failure)), using the scan as it is")
                }
            } catch {
                ScanPersonDetail.skip(folder)
                ScanLog.add("Person build failed: \(error)")
            }
            self?.library = ScanFolder.all()
            self?.phase = .person(folder)
        }
    }

    /// Skip on the person build: the scan as it is goes straight to the dots.
    func skipPerson() {
        guard let folder, case .building = phase else { return }
        ScanPersonDetail.skip(folder)
        buildTask?.cancel()
        ScanLog.add("Person build skipped")
        phase = .person(folder)
    }

    /// Where the builder thinks each picture was taken, against where ARKit knows it was: the model's real size and
    /// which way is up come from fitting one to the other.
    /// `names`: sample number to picture file name, for builds fed picture by picture (no file names come back).
    /// True when a fit was written: the builder placed most pictures and they line up with Reset's own.
    @discardableResult
    private static func saveFit(_ poses: PhotogrammetrySession.Poses, folder: ScanFolder, names: [Int: String] = [:]) -> Bool {
        guard let cameras = folder.cameras else { return false }
        var from: [SIMD3<Float>] = []
        var to: [SIMD3<Float>] = []
        for (sample, pose) in poses.posesBySample {
            guard let name = names[sample] ?? poses.urlsBySample[sample]?.lastPathComponent, let place = cameras[name], place.count == 3 else { continue }
            from.append(pose.translation)
            to.append(SIMD3(place[0], place[1], place[2]))
        }
        // Vision's places from a selfie picture can come out mirror-wise; the size and which way is up are the same
        // either way, so the mirrored places are tried too and the better fit kept.
        // Only selfie places can be mirrored. Elsewhere the mirrored try did harm: for pictures taken going round
        // at one height (a flat ring) the mirrored fit is as good as the true one turned upside down, so an object
        // scan could come out on its head (Phil, 2026-11-24). Scans from before the kind was written keep the try.
        // Pictures the builder placed far off are left out of the fit (Phil, 2026-11-25: a dim object scan had a
        // few, the whole fit was refused and the model came out the wrong way up).
        let robust = ScanAlign.robustFit(from: from, to: to)
        var fitted = robust?.fit
        if let robust, robust.kept < from.count {
            ScanLog.add("Poses: \(from.count - robust.kept) pictures the builder placed far off left out of the fit")
        }
        let mayBeMirrored = folder.kind == nil || folder.kind == .selfie
        if mayBeMirrored, let mirrored = ScanAlign.robustFit(from: from, to: to.map { SIMD3(-$0.x, $0.y, $0.z) })?.fit, mirrored.error < (fitted?.error ?? .greatestFiniteMagnitude) {
            ScanLog.add(String(format: "Poses: fit better mirrored (error %.3f against %.3f m)", mirrored.error, fitted?.error ?? -1))
            fitted = mirrored
        }
        guard let fit = fitted else {
            ScanLog.add("Poses: \(poses.posesBySample.count) from the builder, \(from.count) matched, no fit")
            return false
        }
        ScanLog.add(String(format: "Poses: %d matched of %d pictures, scale %.3f, error %.3f m", from.count, cameras.count, fit.scale, fit.error))
        // A fit that leaves the cameras more than a hand's width out is not to be trusted.
        // A phone standing still while the person turns is a metre or two away and placed from the body's turn, which
        // ARKit or Vision read a few degrees out (Phil's 1414 log: 20 to 27 cm left at about 2 m), so there the fit
        // may be out by a sixth of the distance. Without a fit the model stood on its head.
        var middle = SIMD3<Float>(0, 0, 0)
        for p in to { middle += p }
        middle /= Float(max(1, to.count))
        var reach: Float = 0
        for p in to { reach += simd_distance(p, middle) }
        reach /= Float(max(1, to.count))
        let allowed = max(0.15, 0.18 * reach)
        guard fit.error < allowed, let data = try? JSONEncoder().encode(fit) else {
            ScanLog.add(String(format: "Poses: fit not used (error %.3f m, %.3f allowed)", fit.error, allowed))
            return false
        }
        try? data.write(to: folder.fitFile)
        return from.count * 4 >= cameras.count * 3
    }

    /// Crop screen: keep the whole area as it is.
    func keepAll(_ folder: ScanFolder) {
        try? FileManager.default.removeItem(at: folder.model)
        do {
            try FileManager.default.copyItem(at: folder.full, to: folder.model)
            ScanLog.add("Kept the whole area: \(folder.name)")
            library = ScanFolder.all()
            phase = .done(folder)
        } catch {
            phase = .failed("Couldn't save the model: \(error.localizedDescription)")
        }
    }

    func openCrop(_ folder: ScanFolder) {
        guard folder.hasFull else { return }
        if session != nil {
            session?.cancel()
            stopSession()
            if let live = self.folder, live != folder, live.imageCount == 0 { try? FileManager.default.removeItem(at: live.url) }
        }
        self.folder = folder
        phase = .cropping(folder)
    }

    func delete(_ folder: ScanFolder) {
        try? FileManager.default.removeItem(at: folder.url)
        library = ScanFolder.all()
    }

    /// Short feedback in the style of the Camera app: one line, most urgent first.
    static func text(for feedback: Set<ObjectCaptureSession.Feedback>) -> String {
        if feedback.contains(.environmentTooDark) { return "Too dark" }
        if feedback.contains(.movingTooFast) { return "Slow down" }
        if feedback.contains(.objectTooClose) { return "Move back" }
        if feedback.contains(.objectTooFar) { return "Move closer" }
        if feedback.contains(.outOfFieldOfView) { return "Aim at the object" }
        if feedback.contains(.environmentLowLight) { return "More light helps" }
        return ""
    }
}
