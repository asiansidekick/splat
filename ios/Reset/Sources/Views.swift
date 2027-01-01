import ARKit
import Combine
import PhotosUI
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ResetApp: App {
    /// What to tell the person after an object arrives by AirDrop (or Open in Reset).
    @State private var notice: String?

    init() {
        Diagnostics.logLaunch()
        Theme.installAppearance()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in Diagnostics.log("Memory warning: \(Diagnostics.memory())") }
    }

    var body: some Scene {
        WindowGroup {
            CameraHome()
                .font(Theme.body)
                .tint(Theme.accent)
                .onOpenURL { url in
                    guard let text = AssetShare.receive(url) else { return }
                    notice = text
                    Haptics.success()
                    Task {
                        try? await Task.sleep(for: .seconds(4))
                        if notice == text { notice = nil }
                    }
                }
                .overlay(alignment: .top) {
                    if let notice {
                        Text(notice)
                            .font(Theme.headline)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.black.opacity(0.75), in: Capsule())
                            .padding(.top, 60)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}

/// Shows the live camera for an ARSession.
struct CameraView: UIViewRepresentable {
    let session: ARSession
    /// 3D content placed in ARKit's world coordinates, such as the 3D ghost.
    var content: SCNNode?
    /// Called once with the view, for example to add gestures.
    var onMake: ((ARSCNView) -> Void)?
    /// Drawn in the Storyboard look when it is on (StoryboardLook.swift): the recording and reset screens.
    var storyboardLook = false

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.automaticallyUpdatesLighting = false
        view.autoenablesDefaultLighting = true  // lights imported models
        if let content { view.scene.rootNode.addChildNode(content) }
        onMake?(view)
        if storyboardLook { StoryboardLook.shared.attach(view) }
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {}
}

/// A photo to sketch on. The sheet is opened with the photo inside it, so it can never open empty (grey).
struct SketchPhoto: Identifiable {
    let id = UUID()
    let image: UIImage
}

enum Screen {
    /// The current interface orientation of the app's window.
    @MainActor static var orientation: UIInterfaceOrientation {
        let scene = UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene
        let value = scene?.interfaceOrientation ?? .portrait
        return value == .unknown ? .portrait : value
    }
}

// MARK: - Camera home

/// The one screen, opened straight into the camera like the Camera app. With no reference picked
/// it records new ones; tap a reference's thumbnail and it shows that reference's ghost.
struct CameraHome: View {
    @Environment(\.verticalSizeClass) private var homeVerticalSize
    @State private var references: [Reference] = []
    @State private var selectedID: UUID?
    @State private var panel: Panel?
    @State private var deleting: Reference?
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
    @StateObject private var thumbnails = Thumbnails()
    @AppStorage("seenCameraHelp") private var seenHelp = false
    @State private var loaded = false
    // The slate the next reference gets, carried on from the existing references.
    @State private var nextScene = "1"
    @State private var nextShot = ""
    /// Review opened from the gallery's Dimensions and notes button starts with the ruler on.
    @State private var reviewMeasuring = false
    @State private var nextSetup = "1"
    @State private var nextName = ""
    /// The last shutter photo, offered for sending straight away.
    @State private var lastPhoto: UIImage?
    @State private var lastPhotoTask: Task<Void, Never>?
    @State private var sharingPhoto: UIImage?
    @State private var sketching: SketchPhoto?
    /// The Edit window (PhotoEditor.swift), on a snapshot or a reference's photo.
    @State private var editing: EditTarget?
    @AppStorage("saveToPhotos") private var saveToPhotos = true
    /// The newest reference jiggles after it is recorded, to say "load me" (Phil, 2026-11-05).
    @State private var nudgeLoad = false
    /// Whether anything has been saved since the app opened, for the "not saved yet" reminder.
    @State private var anySaved = false
    @State private var nudgeTask: Task<Void, Never>?
    /// Phil, 2026-11-09: a snapshot becomes the overlay in one tap. "Use as overlay" shows for a few seconds after
    /// one saves; the Recent strip by the thumbnail offers the last few.
    @State private var justSaved: UUID?
    @State private var justSavedTask: Task<Void, Never>?
    @State private var showingRecent = false

    enum Panel: Identifiable {
        case takeLog(UUID), compare(UUID), review(UUID), explore(UUID), walk(UUID), slate(UUID), pdf(UUID), cutoutScan(UUID), nextSlate, help, gallery, sharePhoto, sync, sketch

        var id: String {
            switch self {
            case .takeLog(let id): return "log-\(id)"
            case .compare(let id): return "compare-\(id)"
            case .review(let id): return "review-\(id)"
            case .explore(let id): return "explore-\(id)"
            case .walk(let id): return "walk-\(id)"
            case .cutoutScan(let id): return "cutscan-\(id)"
            case .slate(let id): return "slate-\(id)"
            case .pdf(let id): return "pdf-\(id)"
            case .nextSlate: return "next"
            case .help: return "help"
            case .gallery: return "gallery"
            case .sharePhoto: return "share"
            case .sync: return "sync"
            case .sketch: return "sketch"
            }
        }
    }

    var body: some View {
        Group {
            if let id = selectedID, let reference = binding(for: id) {
                ResetStage(
                    reference: reference, others: references.filter { $0.id != id }, added: added, thumbnails: thumbnails, open: { panel = $0 },
                    close: { selectedID = nil }, showToast: show, onPhoto: took)
                    .id(id)
            } else {
                CaptureStage(
                    scene: nextScene, shot: nextShot, setup: nextSetup, name: nextName, thumbnail: thumbnail,
                    open: { panel = $0 }, onSaved: saved, onPhoto: took, showToast: show,
                    recent: references.count > 1 ? RecentWord(on: showingRecent, toggle: toggleRecent) : nil)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(Theme.subheadline.bold())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding(.horizontal, 12)
                    .padding(.top, 52)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .hiddenInScreenshots()
            }
        }
        .overlay(alignment: .bottomLeading) { afterShutter }
        .overlay(alignment: .bottom) {
            if showingRecent, selectedID == nil {
                RecentStrip(references: Array(references.prefix(8)), thumbnails: thumbnails,
                            pick: { useAsOverlay($0, from: "the Recent strip") },
                            close: { withAnimation(.snappy) { showingRecent = false } })
                    .padding(.bottom, 150)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .hiddenInScreenshots()
            }
        }
        .overlay(alignment: .topTrailing) {
            // The Reset screen keeps Edit, Sketch and Share at the top right; the capture screen has them in the row above.
            if lastPhoto != nil, selectedID != nil {
                HStack(spacing: 8) {
                    Button {
                        TapGate.run("Edit last photo") { editLastPhoto() }
                    } label: {
                        Label("Edit", systemImage: "wand.and.stars")
                            .font(Theme.subheadline.bold())
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.white, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .caughtTap("Edit last photo") { editLastPhoto() }
                    Button {
                        TapGate.run("Sketch last photo") { sketchLastPhoto() }
                    } label: {
                        Label("Sketch", systemImage: "pencil.tip")
                            .font(Theme.subheadline.bold())
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.white, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .caughtTap("Sketch last photo") { sketchLastPhoto() }
                    Button {
                        TapGate.run("Share last photo") { shareLastPhoto() }
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .font(Theme.subheadline.bold())
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Theme.accent, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .caughtTap("Share last photo") { shareLastPhoto() }
                }
                .padding(.trailing, 16)
                .padding(.top, 112)
                .transition(.scale.combined(with: .opacity))
                .hiddenInScreenshots()
            }
        }
        .sheet(item: $panel, onDismiss: { reviewMeasuring = false }) { panel in sheet(for: panel).themed() }
        .sheet(item: $sketching) { SketchEditor(photo: $0.image).themed() }
        .fullScreenCover(item: $editing) { target in
            PhotoEditorSheet(target: target, scene: nextScene, setup: nextSetup, onNewReference: { added($0) })
        }
        .confirmationDialog(
            "Delete \(deleting?.title ?? "reference")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete reference and its takes", role: .destructive) {
                if let reference = deleting { delete(reference) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReferenceSyncView.changed)) { _ in
            // A teammate's reference or edit arrived: show it.
            references = ReferenceStore.all()
            nextSetup = Slate.nextSetup(scene: nextScene, in: references)
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            references = ReferenceStore.all()
            nextScene = Slate.currentScene(in: references)
            nextSetup = Slate.nextSetup(scene: nextScene, in: references)
            if !seenHelp { panel = .help }
            Task {
                // Nothing is saved until the shutter: say so if the camera has just sat there.
                try? await Task.sleep(for: .seconds(14))
                let shown = UserDefaults.standard.integer(forKey: "tip.unsaved")
                if panel == nil, !anySaved, shown < 3 {
                    UserDefaults.standard.set(shown + 1, forKey: "tip.unsaved")
                    show("Nothing is saved until you tap the shutter.", seconds: 5)
                }
            }
            if let warning = InstallExpiry.warning {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { show(warning, seconds: 8) }
            }
        }
    }

    /// Redesign item 6 (Phil, 2027-01-01): after the shutter, Use as overlay, Edit, Sketch and Share stand together in
    /// one row by the Reference thumbnail, above the lens choice, then fade. (Apart from `body` for the compiler's sake.)
    @ViewBuilder private var afterShutter: some View {
        if selectedID == nil, !showingRecent, justSaved != nil || lastPhoto != nil {
            let compact: Bool = homeVerticalSize == .compact
            let overlay: (() -> Void)? = justSaved.map { id in { useAsOverlay(id, from: "the button after a snapshot") } }
            let photo: Bool = lastPhoto != nil
            let edit: (() -> Void)? = photo ? { editLastPhoto() } : nil
            let sketch: (() -> Void)? = photo ? { sketchLastPhoto() } : nil
            let share: (() -> Void)? = photo ? { shareLastPhoto() } : nil
            AfterShutterRow(useAsOverlay: overlay, edit: edit, sketch: sketch, share: share)
                // On its side: clear of the 3D models button in the bottom corner and of the control column.
                // Upright: 174 = the bottom controls (CameraLayout.bottomHeight, 108) plus the lens choice above the shutter.
                .padding(.leading, compact ? 112 : 12)
                .padding(.trailing, 12)
                .padding(.bottom, compact ? 20 : 174)
                .transition(.opacity)
                .hiddenInScreenshots()
        }
    }

    private func editLastPhoto() { if let lastPhoto { editing = EditTarget(photo: lastPhoto) } }
    private func sketchLastPhoto() { if let lastPhoto { sketching = SketchPhoto(image: lastPhoto) } }
    private func shareLastPhoto() {
        sharingPhoto = lastPhoto
        panel = .sharePhoto
    }

    /// Just recorded: one tap loads it, the next step anyone wants. Otherwise the gallery. Hold for all references.
    private func openReferences() {
        guard !CaptureStage.capturing else { return }
        Haptics.tap()
        if nudgeLoad, let newest = references.first {
            endNudge()
            selectedID = newest.id
        } else {
            panel = .gallery
        }
    }

    private func toggleRecent() {
        Haptics.tap()
        withAnimation(.snappy) { showingRecent.toggle() }
    }

    /// The newest reference, bottom left like the last photo in the Camera app; opens the gallery.
    private var thumbnail: AnyView {
        AnyView(Button {
            TapGate.run("Reference") { openReferences() }
        } label: {
            // The title hangs under the thumbnail so it stays level with the shutter.
            ReferenceThumbnail(reference: references.first, thumbnails: thumbnails, size: 50)
                .modifier(LoadNudge(active: nudgeLoad))
                .overlay(alignment: .bottom) {
                    Text(nudgeLoad ? "Tap to load" : "Reference")
                        .font(Theme.font(size: 14, weight: .semibold))
                        .foregroundStyle(nudgeLoad ? Theme.accent : Color.white)
                        .shadow(color: .black.opacity(0.9), radius: 2)
                        .lineLimit(1)
                        .fixedSize()
                        .offset(y: 18)
                }
        }
        .buttonStyle(PressScale())
        .overlay(alignment: .top) {
            if references.count > 1, homeVerticalSize == .compact {
                // Phil, 2026-11-10: plain words like MANUAL SCAN, no pill or shadow, and off the thumbnail.
                // On its side it sits under "Reference"; upright it stands in the mode line (CaptureStage.recent).
                RecentWord(on: showingRecent, toggle: toggleRecent)
                    .offset(y: 68)
            }
        }
        .caughtTap("Reference") { openReferences() }
        .holdHint("captureThumb", "Hold: options", above: true, delay: 4)
        .contextMenu {
            // Hold the thumbnail for the newest reference's options, the same ones the gallery has.
            if let newest = references.first {
                Button { endNudge(); selectedID = newest.id } label: { Label("Load \(newest.slate.isEmpty ? "it" : newest.slate)", systemImage: "arrow.down.circle") }
                Button { endNudge(); perform(.hero, newest) } label: { Label(newest.hero ? "Remove hero star" : "Hero", systemImage: newest.hero ? "star.slash" : "star") }
                Button { endNudge(); perform(.review, newest) } label: { Label("Review frames", systemImage: "rectangle.stack") }
                if !newest.photoOnly { Button { endNudge(); panel = .walk(newest.id) } label: { Label("Walk through", systemImage: "figure.walk") } }
                Button { endNudge(); perform(.slate, newest) } label: { Label("Edit slate", systemImage: "pencil") }
                Button { endNudge(); perform(.takeLog, newest) } label: { Label("Take log", systemImage: "list.number") }
                Button { endNudge(); perform(.compare, newest) } label: { Label("Compare", systemImage: "rectangle.split.2x1") }
                Button { endNudge(); perform(.pdf, newest) } label: { Label("PDF report", systemImage: "doc.richtext") }
                Button(role: .destructive) { endNudge(); perform(.delete, newest) } label: { Label("Delete", systemImage: "trash") }
            }
            Button { endNudge(); panel = .gallery } label: { Label("All references", systemImage: "square.grid.2x2") }
        }
        .accessibilityLabel(nudgeLoad ? "Load the reference you just recorded" : "References"))
    }

    /// What the gallery's and the thumbnail's option menus do.
    private func perform(_ action: Gallery.Action, _ reference: Reference) {
        switch action {
        case .takeLog: panel = .takeLog(reference.id)
        case .compare: panel = .compare(reference.id)
        case .review:
            reviewMeasuring = false
            panel = .review(reference.id)
        case .measure:
            reviewMeasuring = true
            panel = .review(reference.id)
        case .explore: panel = .explore(reference.id)
        case .cutout: panel = .cutoutScan(reference.id)
        case .slate: panel = .slate(reference.id)
        case .pdf: panel = .pdf(reference.id)
        case .delete: deleting = reference
        case .photos: exportPhotos(reference)
        case .storyboardPhotos: exportStoryboard(reference)
        case .hero: toggleHero(reference)
        case .sketch:
            if let photo = PhotoLibrary.images(of: reference).first {
                sketching = SketchPhoto(image: photo)
            }
        case .edit:
            if let photo = PhotoLibrary.images(of: reference).first {
                editing = EditTarget(photo: photo, reference: reference)
            }
        }
    }

    /// A reference made elsewhere (the Edit window): shown first, without the "saved" fuss of a recording.
    private func added(_ reference: Reference) {
        guard !references.contains(where: { $0.id == reference.id }) else { return }
        references.insert(reference, at: 0)
    }

    /// Stars a reference as a hero, or takes the star off.
    private func toggleHero(_ reference: Reference) {
        guard let index = references.firstIndex(where: { $0.id == reference.id }) else { return }
        references[index].hero.toggle()
        references[index].slateEdited = Date()
        try? ReferenceStore.save(references[index])
        Haptics.success()
        show(references[index].hero ? "Starred as a hero" : "Star removed")
    }

    /// Starts the "load me" cue, which stops when tapped or after 20 seconds.
    private func startNudge() {
        nudgeTask?.cancel()
        withAnimation(.snappy) { nudgeLoad = true }
        nudgeTask = Task {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { nudgeLoad = false }
        }
    }

    private func endNudge() {
        nudgeTask?.cancel()
        withAnimation(.snappy) { nudgeLoad = false }
    }

    /// A binding to one reference that stays safe if the reference is deleted.
    private func binding(for id: UUID) -> Binding<Reference>? {
        guard let current = references.first(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { references.first { $0.id == id } ?? current },
            set: { updated in
                if let index = references.firstIndex(where: { $0.id == id }) { references[index] = updated }
            })
    }

    /// Puts references into a sub-group of their scene (or out of it, with an empty name).
    private func group(_ ids: [UUID], as name: String) {
        for id in ids {
            guard let index = references.firstIndex(where: { $0.id == id }) else { continue }
            references[index].group = name
            references[index].slateEdited = Date()
            try? ReferenceStore.save(references[index])
        }
        Haptics.success()
        show(name.isEmpty ? "Taken out of its group" : "Grouped in \(name)")
    }

    private func saved(_ reference: Reference) {
        references.insert(reference, at: 0)
        anySaved = true
        startNudge()
        Haptics.success()
        show("Saved \(reference.slate.isEmpty ? "reference" : reference.slate)")
        nextSetup = Slate.nextSetup(scene: nextScene, in: references)
        nextName = ""
        justSavedTask?.cancel()
        withAnimation(.snappy) { justSaved = reference.id }
        justSavedTask = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { justSaved = nil }
        }
    }

    /// Opens a reference over the camera, from the Use as overlay button or the Recent strip.
    private func useAsOverlay(_ id: UUID, from place: String) {
        Diagnostics.log("Reference used as the overlay from \(place)")
        endNudge()
        justSaved = nil
        showingRecent = false
        selectedID = id
    }

    /// A shutter photo (with any 3D models in it): saved to Photos and offered for sending.
    private func took(_ image: UIImage) {
        if saveToPhotos {
            Task {
                // On the reset screen the photo belongs to the reference open there; otherwise to the next slate.
                let stamp = selectedID.flatMap { id in references.first { $0.id == id } }.map { PhotoStamp($0) }
                    ?? PhotoStamp(scene: nextScene, shot: nextShot, take: nextSetup, name: nextName)
                let saved = await PhotoLibrary.save([image], stamp: stamp)
                if !saved { show("Allow Photos in Settings, Reset, Photos to save there") }
            }
        }
        lastPhotoTask?.cancel()
        withAnimation(.snappy) { lastPhoto = image }
        lastPhotoTask = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { lastPhoto = nil }
        }
    }

    /// Each photo picked from Photos becomes a photo reference with the next setup letter.
    private func importPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        show("Importing \(items.count == 1 ? "photo" : "\(items.count) photos")…")
        Task {
            var imported: [Reference] = []
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                let setup = Slate.nextSetup(scene: nextScene, in: references + imported)
                if let reference = try? PhotoLibrary.makeReference(from: data, scene: nextScene, setup: setup) {
                    imported.append(reference)
                }
            }
            references = ReferenceStore.all()
            nextSetup = Slate.nextSetup(scene: nextScene, in: references)
            Diagnostics.log("Imported \(imported.count) of \(items.count) photos")
            if imported.isEmpty {
                show("Could not import those photos")
            } else {
                show(imported.count == 1 ? "Imported \(imported[0].slate)" : "Imported \(imported.count) photos")
                selectedID = imported.last?.id
            }
        }
    }

    /// Phil, 2026-12-06: photos picked with "Stitch photos into one" are joined where they overlap into one photo
    /// reference; any that overlap no other come in on their own, as with Import photos.
    private func stitchPhotos(_ items: [PhotosPickerItem]) {
        guard items.count > 1 else { importPhotos(items); return }
        let count = min(items.count, PhotoStitch.maxPictures)
        show(items.count > count ? "Stitching the first \(count) photos…" : "Stitching \(count) photos…", seconds: 180)
        Task {
            var photos: [Data] = []
            for item in items.prefix(count) {
                if let data = try? await item.loadTransferable(type: Data.self) { photos.append(data) }
            }
            let gathered = photos
            let outcome = await Task.detached(priority: .userInitiated) { PhotoStitchImport.run(gathered) }.value
            var imported: [Reference] = []
            for panorama in outcome.panoramas {
                let setup = Slate.nextSetup(scene: nextScene, in: references + imported)
                let taken = panorama.members.first.flatMap { PhotoLibrary.takenDate(photos[$0]) }
                if let reference = try? PhotoLibrary.makeReference(
                    from: panorama.jpeg, scene: nextScene, setup: setup, maxSide: 4096,
                    name: "Stitched from \(panorama.members.count) photos", taken: taken) {
                    imported.append(reference)
                }
            }
            let stitched = imported.count
            for k in outcome.loose {
                let setup = Slate.nextSetup(scene: nextScene, in: references + imported)
                if let reference = try? PhotoLibrary.makeReference(from: photos[k], scene: nextScene, setup: setup) {
                    imported.append(reference)
                }
            }
            references = ReferenceStore.all()
            nextSetup = Slate.nextSetup(scene: nextScene, in: references)
            let alone = imported.count - stitched
            if stitched == 0 {
                show(alone > 0 ? "Those photos don't overlap, so they came in one by one" : "Could not import those photos", seconds: 4)
            } else if alone > 0 {
                show("Stitched into \(stitched == 1 ? "one photo" : "\(stitched) photos"). \(alone) didn't overlap and came in on \(alone == 1 ? "its" : "their") own", seconds: 4)
            } else {
                show(stitched == 1 ? "Stitched into one photo" : "Stitched into \(stitched) photos", seconds: 3)
            }
            selectedID = imported.first?.id ?? selectedID
        }
    }

    private func exportPhotos(_ reference: Reference) {
        Task {
            let images = PhotoLibrary.images(of: reference)
            let saved = await PhotoLibrary.save(images, stamp: PhotoStamp(reference))
            show(saved ? "Saved \(images.count) \(images.count == 1 ? "photo" : "photos") to Photos" : "Allow Photos in Settings, Reset, Photos")
        }
    }

    /// Phil, 2026-11-19: any reference drawn in the current Storyboard look style, saved to Photos.
    private func exportStoryboard(_ reference: Reference) {
        let look = StoryboardLook.shared
        let style = look.style
        let name = look.styleName
        show("Drawing in \(name)…", seconds: 30)
        Task {
            let images = PhotoLibrary.images(of: reference)
            var count = 0
            var saved = true
            // A few at a time, so a long scan's photos are never all held drawn at once.
            for start in stride(from: 0, to: images.count, by: 4) {
                let batch = Array(images[start..<min(start + 4, images.count)])
                let drawn = await Task.detached(priority: .userInitiated) {
                    batch.compactMap { StoryboardRenderer.shared.render($0, style: style, maxSide: 2400) }
                }.value
                guard await PhotoLibrary.save(drawn, stamp: PhotoStamp(reference)) else { saved = false; break }
                count += drawn.count
            }
            Diagnostics.log("Storyboard look export: \(count) of \(images.count) photos drawn, \(name)")
            show(saved ? "Saved \(count) \(count == 1 ? "drawing" : "drawings") to Photos" : "Allow Photos in Settings, Reset, Photos")
        }
    }

    private func delete(_ reference: Reference) {
        if selectedID == reference.id { selectedID = nil }
        ReferenceStore.delete(reference)
        references.removeAll { $0.id == reference.id }
        nextSetup = Slate.nextSetup(scene: nextScene, in: references)
    }

    private func show(_ message: String) { show(message, seconds: 2) }

    private func show(_ message: String, seconds: Double) {
        toastTask?.cancel()
        withAnimation(.snappy) { toast = message }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { toast = nil }
        }
    }

    @ViewBuilder
    private func sheet(for panel: Panel) -> some View {
        switch panel {
        case .takeLog(let id):
            if let reference = binding(for: id) { TakeLogView(reference: reference) }
        case .compare(let id):
            if let reference = references.first(where: { $0.id == id }) { CompareView(reference: reference) }
        case .review(let id):
            if let reference = references.first(where: { $0.id == id }) {
                FrameReview(reference: reference, startMeasuring: reviewMeasuring, onOverlay: { newID in
                    // The frame's overlay is a new photo reference: add it to the list and open it over the camera.
                    if let made = ReferenceStore.all().first(where: { $0.id == newID }), !references.contains(where: { $0.id == newID }) {
                        references.insert(made, at: 0)
                    }
                    self.panel = nil
                    useAsOverlay(newID, from: "a frame in Review")
                }) { updated in
                    if let saved = binding(for: id) { saved.wrappedValue = updated }
                    try? ReferenceStore.save(updated)
                }
            }
        case .explore(let id):
            if let reference = references.first(where: { $0.id == id }) { ExploreView(reference: reference) }
        case .walk(let id):
            if let reference = references.first(where: { $0.id == id }) { WalkView(reference: reference) }
        case .cutoutScan(let id):
            if let reference = references.first(where: { $0.id == id }) { CutoutFromScan(reference: reference) }
        case .slate(let id):
            if let reference = references.first(where: { $0.id == id }) {
                SlateEditor(reference: reference) { updated in
                    if let saved = binding(for: id) { saved.wrappedValue = updated }
                    try? ReferenceStore.save(updated)
                }
            }
        case .pdf(let id):
            if let reference = references.first(where: { $0.id == id }) {
                if let url = try? ReportPDF.make(for: reference) {
                    ShareSheet(items: [url])
                } else {
                    Text("Could not make the PDF.").padding()
                }
            }
        case .nextSlate:
            NextSlateSheet(scene: $nextScene, shot: $nextShot, setup: $nextSetup, name: $nextName, references: references)
        case .help:
            HelpView().onDisappear { seenHelp = true }
        case .gallery:
            Gallery(
                references: references, selectedID: $selectedID, thumbnails: thumbnails, onImport: importPhotos, onStitch: stitchPhotos,
                onSync: { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.panel = .sync } },
                onGroup: group
            ) { action, reference in
                // Let the gallery close before the next sheet opens.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { perform(action, reference) }
            }
        case .sharePhoto:
            if let sharingPhoto { ShareSheet(items: [sharingPhoto]) }
        case .sync:
            ReferenceSyncView()
        case .sketch:
            EmptyView()  // the sketch has its own sheet, which carries the photo with it
        }
    }
}

/// The slate for the next reference: scene, setup letter and an optional description.
struct NextSlateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var scene: String
    @Binding var shot: String
    @Binding var setup: String
    @Binding var name: String
    let references: [Reference]
    @ObservedObject private var callSheet = CallSheetStore.shared
    @State private var showingCallSheet = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { showingCallSheet = true } label: { Label("Scan a call sheet", systemImage: "doc.text.viewfinder") }
                    if !callSheet.scenes.isEmpty {
                        Picker("From call sheet", selection: $scene) {
                            ForEach(callSheet.scenes) { item in
                                Text(item.title.isEmpty ? item.scene : "\(item.scene) · \(item.title)").tag(item.scene)
                            }
                            if !callSheet.scenes.contains(where: { $0.scene == scene }) { Text("Pick a scene").tag(scene) }
                        }
                    }
                }
                SlateFields(scene: $scene, shot: $shot, setup: $setup, name: $name)
            }
            .sheet(isPresented: $showingCallSheet) { CallSheetSheet().themed() }
            .onChange(of: scene) { _, newScene in
                setup = Slate.nextSetup(scene: newScene, in: references)
            }
            .navigationTitle("Next reference")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Layout

/// The Camera app's layout: the preview fills the whole screen, with the top bar and the shutter
/// controls floating over it, along the bottom when upright or down the side when the phone is
/// turned. The preview stays the same view whichever way the phone is held, so turning it does
/// not restart the camera. Things drawn over the preview keep clear of the controls with
/// `chromeInsets`.
struct CameraLayout<Top: View, Preview: View, Modes: View, Leading: View, Shutter: View, Trailing: View>: View {
    /// Dark bars behind the controls. Without them the controls float straight on the picture.
    var bars = true
    /// Phone upright: reference, two buttons and the shutter in four equal cells (the capture screen).
    var evenRow = false
    /// Phone upright: reference-side control, shutter, then `trailing` as two equal cells (the Reset screen).
    var shutterSecond = false
    /// Left-handed: in landscape the control column runs down the left edge instead.
    @AppStorage("leftHanded") var leftHanded = false
    @ViewBuilder let top: () -> Top
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let modes: (_ vertical: Bool) -> Modes
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let shutter: () -> Shutter
    @ViewBuilder let trailing: () -> Trailing

    static var topHeight: CGFloat { 44 }
    static var bottomHeight: CGFloat { 108 }
    static var sideWidth: CGFloat { 100 }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let safe = geometry.safeAreaInsets
            let left = leftHanded
            let insets = landscape
                ? (left
                    ? EdgeInsets(top: safe.top + Self.topHeight, leading: max(safe.leading, Self.sideWidth), bottom: safe.bottom, trailing: safe.trailing)
                    : EdgeInsets(top: safe.top + Self.topHeight, leading: safe.leading, bottom: safe.bottom, trailing: max(safe.trailing, Self.sideWidth)))
                : EdgeInsets(top: safe.top + Self.topHeight, leading: safe.leading, bottom: safe.bottom + Self.bottomHeight, trailing: safe.trailing)
            ZStack {
                VStack(spacing: 0) {
                    top()
                        // A top row that is too wide must not widen the whole screen's layout.
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .frame(height: Self.topHeight)
                        .background(shade(.bottom, .top).ignoresSafeArea(edges: .top))
                    Spacer(minLength: 0)
                    if !landscape {
                        VStack(spacing: 4) {
                            modes(false)
                            Group {
                              if shutterSecond {
                                HStack(spacing: 0) {
                                    leading().frame(maxWidth: .infinity)
                                    shutter().frame(maxWidth: .infinity)
                                    trailing()
                                }
                              } else if evenRow {
                                // Four equal cells: reference, the two buttons in `trailing`, then the shutter.
                                HStack(spacing: 0) {
                                    leading().frame(maxWidth: .infinity)
                                    trailing()
                                    shutter().frame(maxWidth: .infinity)
                                }
                            } else {
                                ZStack {
                                    shutter()
                                    HStack {
                                        leading().frame(width: 84)
                                        Spacer(minLength: 0)
                                        trailing().frame(minWidth: 84, alignment: .trailing)
                                    }
                                }
                              }
                            }
                            .padding(.horizontal, 16)
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 2)
                        .frame(maxWidth: .infinity, minHeight: Self.bottomHeight)
                        .background(shade(.top, .bottom).ignoresSafeArea(edges: .bottom))
                    }
                }
                .padding(.trailing, landscape && !left ? max(0, Self.sideWidth - safe.trailing) : 0)
                .padding(.leading, landscape && left ? max(0, Self.sideWidth - safe.leading) : 0)
                .hiddenInScreenshots()
                if landscape {
                    HStack(spacing: 0) {
                        if !left { Spacer(minLength: 0) }
                        // Grouped round the shutter in the middle, like the Camera app, so nothing
                        // sits in the screen's top corner (taps there went unanswered).
                        // Phil, 2026-11-12: RECENT hung down into the home-indicator strip, where taps never reach the app.
                        // Closer spacing and a lift keep the whole column, RECENT too, clear of the bottom edge.
                        // Phil, 2026-11-13: screenshot in the top corner, the Reference thumbnail (with RECENT)
                        // in the bottom corner, the shutter and mode words between them.
                        VStack(spacing: 10) {
                            trailing().environment(\.chromeVertical, true)
                            Spacer(minLength: 0)
                            modes(true)
                            shutter()
                            Spacer(minLength: 0)
                            leading()
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 48)
                        .frame(width: Self.sideWidth)
                        .frame(maxHeight: .infinity)
                        .background((left ? shade(.trailing, .leading) : shade(.leading, .trailing)).ignoresSafeArea(edges: [.top, .bottom]))
                        if left { Spacer(minLength: 0) }
                    }
                    // Right against the edge of the screen, like the Camera app, not inset by the
                    // safe area, which only leaves an empty strip.
                    .ignoresSafeArea(edges: left ? .leading : .trailing)
                    .hiddenInScreenshots()
                }
            }
            .background {
                preview()
                    .environment(\.chromeInsets, insets)
                    .clipped()
                    .ignoresSafeArea()
            }
        }
        .background(Color.black)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)  // big accessibility text would push the controls off screen
    }

    /// Shading behind the controls that fades into the picture instead of ending in a hard edge:
    /// clear on the picture side, darkest at the screen edge.
    private func shade(_ from: UnitPoint, _ to: UnitPoint) -> LinearGradient {
        LinearGradient(
            colors: bars ? [.black.opacity(0), .black.opacity(0.1), .black.opacity(0.25)] : [.clear],
            startPoint: from, endPoint: to)
    }
}

/// Keeps things drawn over the full-screen preview clear of the floating controls.
struct ClearOfControls: ViewModifier {
    @Environment(\.chromeInsets) private var insets

    func body(content: Content) -> some View {
        content.padding(insets)
    }
}

extension View {
    func clearOfControls() -> some View { modifier(ClearOfControls()) }
}

private struct ChromeInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    /// How far the floating controls reach in from each edge of the full-screen preview.
    var chromeInsets: EdgeInsets {
        get { self[ChromeInsetsKey.self] }
        set { self[ChromeInsetsKey.self] = newValue }
    }
}

/// The mode names above the shutter: tap one, or swipe across them.
struct ModePicker<Mode: Hashable>: View {
    let modes: [Mode]
    let label: (Mode) -> String
    @Binding var selection: Mode
    var vertical = false
    /// The capture screen's words (Photo, Walk round): a size larger, with a dot under the chosen one (redesign item 4).
    var large = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 24))
        layout {
            ForEach(modes, id: \.self) { mode in
                Button {
                    TapGate.run("Mode " + label(mode)) { choose(mode) }
                } label: {
                    Text(label(mode))
                        .font(large ? Theme.callout.weight(.bold) : Theme.footnote.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(selection == mode ? Theme.active : Color.white)
                        .overlay(alignment: .bottom) {
                            if large, selection == mode {
                                Circle().fill(Theme.active).frame(width: 5, height: 5).offset(y: 7)
                            }
                        }
                }
                .caughtTap("Mode " + label(mode), enabled: enabled) { choose(mode) }
            }
        }
        .frame(minHeight: 22)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let distance = vertical ? drag.translation.height : drag.translation.width
            guard abs(distance) > 30, let index = modes.firstIndex(of: selection) else { return }
            let next = index + (distance < 0 ? 1 : -1)
            if modes.indices.contains(next) { choose(modes[next]) }
        })
    }

    private func choose(_ mode: Mode) {
        guard mode != selection else { return }
        Haptics.tap()
        withAnimation(.snappy) { selection = mode }
    }
}

struct ShutterButton: View {
    enum Style { case photo, record, stop }
    let style: Style
    var busy = false
    /// The outer ring: green when the ghost is lined up.
    var ring: Color = .white
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            ZStack {
                Circle().stroke(ring, lineWidth: 4).frame(width: 74, height: 74)
                switch style {
                case .photo: Circle().fill(Color.white).frame(width: 60, height: 60)
                case .record:
                    Circle().fill(Color.red).frame(width: 60, height: 60)
                    Image(systemName: "video.fill").font(Theme.font(size: 26, weight: .semibold)).foregroundStyle(.white)
                case .stop: RoundedRectangle(cornerRadius: 6).fill(Color.red).frame(width: 30, height: 30)
                }
                if busy { ProgressView().tint(style == .photo ? .black : .white) }
            }
        }
        .buttonStyle(PressScale())
    }
}

/// A round button beside the shutter, with a word under it.
struct SideButton: View {
    let title: String
    let systemImage: String
    var tint: Color = .white
    /// The word hangs under the circle like the Reference thumbnail's, so the circle's centre and the word's
    /// line match the thumbnail's in the bottom row (Phil, 2026-11-13: "Align the icons").
    var hanging = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if hanging {
                Image(systemName: systemImage)
                    .font(Theme.title3)
                    .frame(width: 50, height: 50)
                    .background(GlassCircle())
                    .overlay(alignment: .bottom) {
                        Text(title)
                            .font(Theme.font(size: 14, weight: .semibold))
                            .shadow(color: .black.opacity(0.9), radius: 2)
                            .lineLimit(1)
                            .fixedSize()
                            .offset(y: 18)
                    }
                    .foregroundStyle(tint)
            } else {
                VStack(spacing: 4) {
                    Image(systemName: systemImage)
                        .font(Theme.title3)
                        .frame(width: 50, height: 50)
                        .background(GlassCircle())
                    Text(title).font(Theme.caption.bold()).lineLimit(1).minimumScaleFactor(0.7).softShadow()
                }
                .foregroundStyle(tint)
            }
        }
        .buttonStyle(PressScale())
    }
}

/// The 3D models button in the bottom row (phone upright); on its side it moves to the far edge instead.
struct ModelsBesideScreenshot: View {
    let action: () -> Void
    @Environment(\.chromeVertical) private var vertical

    var body: some View {
        if !vertical {
            SideButton(title: "3D models", systemImage: "cube", hanging: true) { TapGate.run("3D models", action) }
                .caughtTap("3D models", perform: action)
        }
    }
}

/// The 3D models button at the screen's far edge when the phone is on its side, out of the way
/// while measuring (the measuring buttons stand there).
struct ModelsEdgeButton: View {
    @ObservedObject var measurer: Measurer
    /// Hidden while a model is picked: its tools run down that edge then.
    @ObservedObject var placer: ModelPlacer
    let action: () -> Void

    var body: some View {
        if !measurer.active, placer.selectedModel == nil {
            // Bottom corner, its circle level with the Reference thumbnail across the screen (48 up, like the
            // column's bottom padding), the word above the home-indicator strip.
            SideButton(title: "3D models", systemImage: "cube", hanging: true) { TapGate.run("3D models", action) }
                .caughtTap("3D models", perform: action)
                .padding(.horizontal, 24)
                .padding(.bottom, 48)
                .hiddenInScreenshots()
        }
    }
}

struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// A small pill in the top bar.
struct TopPill: View {
    let text: String
    var systemImage: String?
    var highlighted = false
    /// A shorter wording used when the full one has no room (never cut short with "…").
    var short: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage { Image(systemName: systemImage) }
                // Never cut short (Phil, 2026-11-10): the shorter wording, or the row around it, gives way instead.
                if !text.isEmpty {
                    if let short {
                        ViewThatFits(in: .horizontal) {
                            Text(text).lineLimit(1).fixedSize()
                            Text(short).lineLimit(1).fixedSize()
                        }
                    } else {
                        Text(text).lineLimit(1).fixedSize()
                    }
                }
            }
            .font(Theme.footnote.bold())
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(highlighted ? Theme.active : Color.white.opacity(0.15), in: Capsule())
            .foregroundStyle(highlighted ? Color.black : Color.white)
        }
    }
}

enum Haptics {
    @MainActor static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    @MainActor static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    @MainActor static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    /// A felt bump when an object is picked (Phil, 2026-11-18), and a firmer one when a hold takes it up.
    @MainActor static func bump() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    @MainActor static func firm() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 1) }
}

/// A status line over the camera.
struct Banner: View {
    let text: String
    var tint: Color = .black
    /// Hints fade away a few seconds after they change; what the person must act on stays.
    var fadesAfter: Double? = nil
    /// Left-aligned under the slate (capture screen, phone upright) instead of centred.
    var leading = false
    @State private var shown = true

    var body: some View {
        // Redesign item 3 (Phil, 2027-01-01): hints are shadowed words with no dark box; only a coloured
        // status (red while recording) keeps its tint behind it.
        Text(text)
            .font(Theme.subheadline.weight(.semibold))
            .multilineTextAlignment(leading ? .leading : .center)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .dynamicTypeSize(...DynamicTypeSize.large)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(tint == .black ? Color.clear : tint.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: 440, alignment: leading ? .leading : .center)
            .foregroundStyle(.white)
            .softShadow()
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 0.4), value: shown)
            .task(id: text) {
                shown = true
                guard let fadesAfter else { return }
                try? await Task.sleep(for: .seconds(fadesAfter))
                if !Task.isCancelled { shown = false }
            }
            .allowsHitTesting(false)
    }
}

// MARK: - Thumbnails

/// One reference's first photo, square, with its slate on it.
/// The last few references in a row over the camera: tap one and it is the overlay (Phil, 2026-11-09).
/// The Reset screen's two sections (Phil, 2026-11-15): the place (ghost, backdrop, walk) and the things in it.
enum ResetSection: String, CaseIterable, Hashable {
    case background, edit
    var label: String { self == .background ? "BACKGROUND" : "EDIT" }
}

/// One plain word in the BACKGROUND row.
struct BackgroundWord: View {
    let title: String
    var on = false
    let action: () -> Void

    var body: some View {
        Button {
            TapGate.run("Background " + title, action)
        } label: {
            Text(title)
                .font(Theme.footnote.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(on ? Theme.active : Color.white)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
                .fixedSize()
        }
        .caughtTap("Background " + title, perform: action)
    }
}

/// One word names the view (GHOST, BACKDROP or WALK); tap it for the next. BACK TO LIVE appears once the view has been
/// moved by hand (Phil, 2026-11-16: a quieter screen).
struct BackgroundRow: View {
    @ObservedObject var restorer: Restorer

    private var next: Restorer.Look {
        switch restorer.look {
        case .ghost: return .backdrop
        case .backdrop: return .walk
        case .walk: return .ghost
        }
    }

    private var name: String {
        switch restorer.look {
        case .ghost: return "GHOST"
        case .backdrop: return "BACKDROP"
        case .walk: return "WALK"
        }
    }

    var body: some View {
        HStack(spacing: 20) {
            BackgroundWord(title: name + " ›", on: true) { restorer.setLook(next) }
            if restorer.hasOffset {
                BackgroundWord(title: "BACK TO LIVE", on: false) { restorer.backToLive() }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// EDIT: what changes the set's content, as round buttons at the two screen edges. They step aside while a model is
/// picked (its own tools stand there) and while measuring.
struct EditTools: View {
    @ObservedObject var placer: ModelPlacer
    @ObservedObject var measurer: Measurer
    let gallery: () -> Void
    let model: () -> Void
    let cutout: () -> Void
    let example: () -> Void

    var body: some View {
        if placer.selectedModel == nil {
            HStack(alignment: .center) {
                if !measurer.active {
                    VStack(spacing: 20) {
                        tool("Gallery", "square.grid.2x2", gallery)
                        tool("3D model", "cube", model)
                        tool("Cut-out", "figure.stand", cutout)
                        tool("Example", "figure.stand.dress", example)
                    }
                }
                Spacer(minLength: 0)
                VStack(spacing: 20) {
                    if measurer.active {
                        tool("Done", "checkmark", tint: Theme.accent) { measurer.active = false }
                    } else {
                        tool("Measure", "ruler") { measurer.active = true }
                    }
                }
            }
            .shadow(color: .black.opacity(0.6), radius: 3)
        }
    }

    private func tool(_ title: String, _ icon: String, tint: Color = .white, _ action: @escaping () -> Void) -> some View {
        SideButton(title: title, systemImage: icon, tint: tint) { TapGate.run("Edit " + title, action) }
            .caughtTap("Edit " + title, perform: action)
    }
}

/// Simple touch mode's one + button: add a model, cut-out, example or measure. Steps aside while measuring or a model is picked.
struct AddTool: View {
    @ObservedObject var placer: ModelPlacer
    @ObservedObject var measurer: Measurer
    let action: () -> Void

    var body: some View {
        if placer.selectedModel == nil {
            HStack {
                if !measurer.active {
                    SideButton(title: "Add", systemImage: "plus") { TapGate.run("Add", action) }
                        .caughtTap("Add", perform: action)
                }
                Spacer(minLength: 0)
                if measurer.active {
                    SideButton(title: "Done", systemImage: "checkmark", tint: Theme.accent) { TapGate.run("Done measuring") { measurer.active = false } }
                        .caughtTap("Done measuring") { measurer.active = false }
                }
            }
            .shadow(color: .black.opacity(0.6), radius: 3)
        }
    }
}

/// The word GUIDE: tap to switch the tiling guide (rings to fill by turning on the spot) on or off in Auto scan.
/// Phil, 2026-11-18: with an object selected, GUIDE sat on top of Done. It then stands at the top of the screen
/// (`top`), and goes back down beside the shutter once nothing is selected.
struct GuidePlaced: View {
    @ObservedObject var placer: ModelPlacer
    let top: Bool
    let on: Bool
    let action: () -> Void

    var body: some View {
        if (placer.selectedModel != nil) == top {
            GuideWord(on: on, toggle: action)
        }
    }
}

struct GuideWord: View {
    let on: Bool
    let toggle: () -> Void

    var body: some View {
        Button {
            TapGate.run("Guide", toggle)
        } label: {
            Text("GUIDE")
                .font(Theme.footnote.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(on ? Theme.active : Color.white)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .fixedSize()
        }
        .caughtTap("Guide", perform: toggle)
        .accessibilityLabel(on ? "Tiling guide on" : "Tiling guide off")
    }
}

/// The word RECENT: tap to show or hide the strip of the last few references.
struct RecentWord: View {
    let on: Bool
    let toggle: () -> Void

    var body: some View {
        Button {
            TapGate.run("Recent", toggle)
        } label: {
            // The same type as Photo and Walk round (Phil, 2026-11-12; sentence case in the 2027-01-01 redesign).
            Text("Recent")
                .font(Theme.callout.weight(.bold))
                .lineLimit(1)
                .foregroundStyle(on ? Theme.active : Color.white)
                .frame(minHeight: 22)
                .contentShape(Rectangle())
                .fixedSize()
        }
        .caughtTap("Recent", perform: toggle)
    }
}

private struct RecentStrip: View {
    let references: [Reference]
    @ObservedObject var thumbnails: Thumbnails
    let pick: (UUID) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Tap one to use as the overlay")
                    .font(Theme.subheadline.bold())
                Spacer()
                Button("Close") { TapGate.run("Recent close", close) }.font(Theme.subheadline)
                    .caughtTap("Recent close", perform: close)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(references) { reference in
                        Button { TapGate.run("Recent \(reference.id)") { pick(reference.id) } } label: {
                            VStack(spacing: 4) {
                                ReferenceThumbnail(reference: reference, thumbnails: thumbnails, size: 64)
                                Text(reference.slate.isEmpty ? "Reference" : reference.slate)
                                    .font(Theme.font(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        .buttonStyle(PressScale())
                        .caughtTap("Recent \(reference.id)") { pick(reference.id) }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 12)
    }
}

struct ReferenceThumbnail: View {
    let reference: Reference?
    @ObservedObject var thumbnails: Thumbnails
    var size: CGFloat = 50
    var selected = false
    /// The whole slate ("Sc 12 · Shot A · Tk 3", the take circled when a take is circled) on its own line, for the
    /// big tiles of all references (redesign item 10).
    var fullSlate = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let reference, let image = thumbnails.images[reference.id] {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.12)
                        .overlay(Image(systemName: "photo.on.rectangle").foregroundStyle(.white.opacity(0.6)))
                }
            }
            .frame(width: size, height: size)
            .clipped()
            if let reference {
                // The take number, big enough to read at a glance (Phil, 2026-11-05), with what the photo
                // is called and any note under it, since the photo itself is already showing (Phil, 2026-11-07).
                VStack(alignment: .leading, spacing: 0) {
                if fullSlate, reference.slateHasNumbers {
                    slateLine(reference)
                    Text(timestamp(reference.created)).font(Theme.font(size: 13, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                } else {
                HStack(alignment: .lastTextBaseline, spacing: 3) {
                    Text(reference.number)
                        .font(Theme.font(size: max(14, size * (size >= 100 ? 0.2 : 0.32)), weight: .heavy).monospacedDigit())
                    if size >= 100 {
                        Spacer(minLength: 0)
                        Text(timestamp(reference.created)).font(Theme.font(size: 13).monospacedDigit())
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                }
                ForEach(Array(reference.captionLines(count: fullSlate ? 1 : size >= 80 ? 2 : 1).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(Theme.font(size: size >= 100 ? 12 : size >= 80 ? 12 : 10, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(Theme.accent)
                }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .frame(width: size)
                .foregroundStyle(.white)
                // Soft shadows round the letters instead of a hard block behind them (Phil, 2026-11-08).
                .shadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 1)
                .shadow(color: .black.opacity(0.8), radius: 5, x: 0, y: 0)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .top, endPoint: .bottom)
                )
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topLeading) {
            if reference?.hero == true {
                Image(systemName: "star.fill")
                    .font(Theme.font(size: max(11, size * 0.2)))
                    .foregroundStyle(Theme.accent)
                    .shadow(color: .black.opacity(0.8), radius: 2)
                    .padding(3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Theme.accent : Color.white.opacity(0.8), lineWidth: selected ? 3 : 1))
        .task(id: "\(reference?.id.uuidString ?? "")-\(reference.map { Thumbnails.stamp($0) } ?? "")") {
            if let reference { await thumbnails.load(reference) }
        }
    }

    /// "Sc 12 · Shot A · Tk 3", with a mint ring round the take when one of its takes is circled.
    private func slateLine(_ reference: Reference) -> some View {
        var prefix = ""
        if !reference.scene.isEmpty { prefix += "Sc \(reference.scene) · " }
        if !reference.shot.isEmpty { prefix += "Shot \(reference.shot) · " }
        let circled = reference.hasCircledTake
        return HStack(spacing: 0) {
            Text(prefix)
            Text("Tk \(reference.setup)")
                .padding(.horizontal, circled ? 4 : 0)
                .overlay { if circled { Ellipse().stroke(Theme.accent, lineWidth: 2) } }
        }
        .font(Theme.font(size: max(14, size * 0.09), weight: .bold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.vertical, 2)
    }

    /// When it was recorded: the time today, otherwise the date (and time on bigger tiles).
    private func timestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        let day = date.formatted(.dateTime.day().month(.abbreviated))
        return size >= 100 ? "\(day) \(date.formatted(date: .omitted, time: .shortened))" : day
    }
}

/// Every reference, opened on the newest like the Camera app's photo viewer: swipe right for
/// older ones, tap Load (or double-tap the photo) to bring up its ghost. The grid button shows them
/// all by scene. Press and hold a photo for its take log, compare, report, slate or delete.
struct Gallery: View {
    enum Action { case takeLog, compare, review, measure, explore, slate, pdf, delete, photos, storyboardPhotos, sketch, hero, cutout, edit }

    @Environment(\.dismiss) private var dismiss
    /// Oldest first, so the newest is the last page, as in Photos.
    private let ordered: [Reference]
    @Binding var selectedID: UUID?
    @ObservedObject var thumbnails: Thumbnails
    let onImport: ([PhotosPickerItem]) -> Void
    /// Photos to be joined into one where they overlap.
    let onStitch: ([PhotosPickerItem]) -> Void
    let onSync: () -> Void
    /// Puts the references into a sub-group of their scene ("" takes them out of any group).
    let onGroup: ([UUID], String) -> Void
    let action: (Action, Reference) -> Void
    @State private var current: UUID?
    @State private var showingGrid = false
    @State private var selecting = false
    @State private var chosen: Set<UUID> = []
    @State private var naming = false
    @State private var showingCallSheet = false
    @ObservedObject private var callSheet = CallSheetStore.shared
    @State private var picked: [PhotosPickerItem] = []
    @State private var picking = false
    /// The photos being picked are to be stitched into one.
    @State private var stitching = false
    @State private var query = ""
    @ObservedObject private var search = ImageIndex.shared
    /// The width the tiles of all references share (redesign item 10: two across on a phone, the whole slate on each).
    @State private var gridWidth: CGFloat = 358

    init(
        references: [Reference], selectedID: Binding<UUID?>, thumbnails: Thumbnails,
        onImport: @escaping ([PhotosPickerItem]) -> Void, onStitch: @escaping ([PhotosPickerItem]) -> Void = { _ in },
        onSync: @escaping () -> Void = {},
        onGroup: @escaping ([UUID], String) -> Void = { _, _ in },
        action: @escaping (Action, Reference) -> Void
    ) {
        ordered = references.sorted { $0.created < $1.created }
        _selectedID = selectedID
        self.thumbnails = thumbnails
        self.onImport = onImport
        self.onStitch = onStitch
        self.onSync = onSync
        self.onGroup = onGroup
        self.action = { act, reference in Self.remember(reference.id); action(act, reference) }
        _current = State(initialValue: Self.lastViewed(in: ordered) ?? selectedID.wrappedValue ?? ordered.last?.id)
    }

    /// Phil, 2026-11-10: coming back to the references opens on the last one looked at, unless a
    /// newer reference has been taken since, which then comes first as before.
    private static let lastViewedKey = "gallery.lastViewed"
    private static let lastViewedAtKey = "gallery.lastViewedAt"

    private static func lastViewed(in ordered: [Reference]) -> UUID? {
        let defaults = UserDefaults.standard
        guard let text = defaults.string(forKey: lastViewedKey), let id = UUID(uuidString: text),
              ordered.contains(where: { $0.id == id }) else { return nil }
        let seen = Date(timeIntervalSince1970: defaults.double(forKey: lastViewedAtKey))
        if let newest = ordered.last, newest.created > seen { return nil }
        return id
    }

    private static func remember(_ id: UUID?) {
        guard let id else { return }
        UserDefaults.standard.set(id.uuidString, forKey: lastViewedKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastViewedAtKey)
    }

    private var shown: Reference? { ordered.first { $0.id == current } }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    /// The references that match what is typed in the search box (all of them when it is empty).
    private var visible: [Reference] { searching ? ordered.filter { search.matches(query, $0) } : ordered }

    var body: some View {
        NavigationStack {
            Group {
                if ordered.isEmpty {
                    ContentUnavailableView(
                        "No references yet", systemImage: "camera.viewfinder",
                        description: Text("Close this and tap the shutter to save one, or import photos from the ••• menu at the top."))
                } else if showingGrid || searching {
                    grid
                } else {
                    pager
                }
            }
            .background(Color.black.ignoresSafeArea())
            // Phil, 2026-11-10: the one-at-a-time page shows as much photo as it can; search lives with all references.
            .modifier(SearchWhen(on: showingGrid || searching, text: $query))
            .task { search.refresh(ordered) }
            // Redesign item 8: one at a time, the slate is printed big on the photo itself, so the bar stays empty.
            .navigationTitle(showingGrid || searching ? "References" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                // Redesign item 9 (Phil, 2027-01-01): words instead of unlabelled icons; Import, Stitch, Call sheet and Sync
                // wait in the ••• menu with their names.
                ToolbarItemGroup(placement: .primaryAction) {
                    let paging = !(showingGrid || searching) && shown != nil
                    if showingGrid {
                        Button(selecting ? "Done" : "Select") {
                            selecting.toggle()
                            chosen = []
                        }
                    }
                    Button(showingGrid ? "One by one" : "All") {
                        withAnimation { showingGrid.toggle() }
                    }
                    .accessibilityLabel(showingGrid ? "One at a time" : "All references and search")
                    menu(for: paging ? shown : nil)
                }
            }
            .sheet(isPresented: $showingCallSheet) { CallSheetSheet().themed() }
            .photosPicker(
                isPresented: $picking, selection: $picked, maxSelectionCount: stitching ? PhotoStitch.maxPictures : nil,
                selectionBehavior: .ordered, matching: .images)
            .onChange(of: picked) { _, items in
                guard !items.isEmpty else { return }
                if stitching { onStitch(items) } else { onImport(items) }
                picked = []
                dismiss()
            }
        }
    }

    /// Arrows at the sides so it is clear the pictures page sideways (swiping works too).
    private var pageArrows: some View {
        let position = ordered.firstIndex { $0.id == current } ?? 0
        return HStack {
            if position > 0 {
                Button { withAnimation { current = ordered[position - 1].id } } label: { arrow("chevron.left") }
            }
            Spacer()
            if position < ordered.count - 1 {
                Button { withAnimation { current = ordered[position + 1].id } } label: { arrow("chevron.right") }
            }
        }
        .padding(.horizontal, 6)
    }

    private func arrow(_ name: String) -> some View {
        Image(systemName: name)
            .font(Theme.font(size: 20, weight: .bold)).foregroundStyle(.white)
            .frame(width: 40, height: 64)
            .background(Capsule().fill(Color.black.opacity(0.45)))
    }

    private var pager: some View {
        VStack(spacing: 8) {
            TabView(selection: $current) {
                ForEach(ordered) { reference in
                    GalleryPage(reference: reference)
                        .tag(Optional(reference.id))
                        .onTapGesture(count: 2) { load(reference) }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // Phil, 2026-11-18: the hold menu jumped and cross-faded. One menu on the whole pager (not one per page, rebuilt
            // whenever a page redraws) keeps it still while the phone moves.
            .contextMenu {
                if let shown { menuItems(for: shown) }
            }
            .overlay(alignment: .topTrailing) {
                if let position = ordered.firstIndex(where: { $0.id == current }), ordered.count > 1 {
                    Text("\(position + 1) of \(ordered.count)")
                        .font(Theme.footnote.weight(.bold)).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Color.black.opacity(0.6)))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay { pageArrows }
            filmstrip
            if let shown {
                // Phil, 2026-11-10: one height for every button, evenly spaced, and a Load label that is never cut short.
                HStack(spacing: 10) {
                    pagerIcon("ruler", "Dimensions") { dismiss(); action(.measure, shown) }
                    pagerIcon("pencil.tip.crop.circle", "Draw") { dismiss(); action(.sketch, shown) }
                    pagerIcon("wand.and.stars", "Edit photo") { dismiss(); action(.edit, shown) }
                    Button { load(shown) } label: {
                        Label("Load", systemImage: "camera.viewfinder")
                            .font(Theme.headline)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Theme.accent, in: Capsule())
                            .foregroundStyle(Theme.onAccent)
                    }
                    .buttonStyle(PressScale())
                }
                .frame(maxWidth: 400)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
    }

    private func pagerIcon(_ symbol: String, _ name: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol)
                .font(Theme.font(size: 20, weight: .semibold))
                .frame(width: 46, height: 46)
                .background(Color.white.opacity(0.14), in: Circle())
                .foregroundStyle(Theme.accent)
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(name)
    }

    /// Small thumbnails under the photo to jump along quickly, as in Photos.
    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(ordered) { reference in
                        Button {
                            withAnimation { current = reference.id }
                        } label: {
                            ReferenceThumbnail(reference: reference, thumbnails: thumbnails, size: 62, selected: current == reference.id)
                        }
                        .id(reference.id)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 3)
            }
            .frame(height: 70)
            .onAppear { Self.remember(current); if let current { proxy.scrollTo(current, anchor: .center) } }
            .onChange(of: current) { _, id in
                Self.remember(id)
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if searching && visible.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                if search.remaining > 0 {
                    Label("Looking at your pictures so they can be searched… \(search.remaining) to go", systemImage: "sparkle.magnifyingglass")
                        .font(Theme.footnote).foregroundStyle(.secondary)
                }
                let heroes = visible.filter(\.hero)
                if !heroes.isEmpty {
                    Label("Heroes", systemImage: "star.fill").font(Theme.headline).foregroundStyle(Theme.accent)
                    section(title: nil, references: heroes)
                }
                ForEach(gridScenes, id: \.self) { scene in
                    Text(sceneHeading(scene)).font(Theme.headline)
                    let inScene = setups(in: scene)
                    if inScene.isEmpty {
                        Text("Nothing recorded yet").font(Theme.footnote).foregroundStyle(.secondary)
                    }
                    let groups = Array(Set(inScene.map(\.group).filter { !$0.isEmpty }))
                        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    section(title: groups.isEmpty ? nil : "Not grouped", references: inScene.filter { $0.group.isEmpty })
                    ForEach(groups, id: \.self) { name in
                        section(title: name, references: inScene.filter { $0.group == name })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { gridWidth = geometry.size.width }
                        .onChange(of: geometry.size.width) { _, width in gridWidth = width }
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack(spacing: 12) {
                    Button { naming = true } label: {
                        Label("Group \(chosen.count)", systemImage: "rectangle.stack.badge.plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .font(Theme.headline)
                    .tint(Theme.accent)
                    .foregroundStyle(.black)
                    .disabled(chosen.isEmpty)
                    Button {
                        onGroup(Array(chosen), "")
                        chosen = []
                        selecting = false
                    } label: { Text("Ungroup").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                        .font(Theme.headline)
                        .disabled(chosen.isEmpty)
                }
                .padding()
                .background(.ultraThinMaterial)
            }
        }
        .sheet(isPresented: $naming) {
            GroupNameSheet(existing: Array(Set(ordered.map(\.group).filter { !$0.isEmpty })).sorted()) { name in
                onGroup(Array(chosen), name)
                chosen = []
                selecting = false
            }
            .themed()
            .presentationDetents([.medium])
        }
    }

    /// One heading and its tiles; in selection mode a tap ticks a tile instead of opening it.
    @ViewBuilder
    private func section(title: String?, references: [Reference]) -> some View {
        if !references.isEmpty {
            if let title { Text(title).font(Theme.subheadline.bold()).foregroundStyle(Theme.accent) }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileSize), spacing: 8), count: tileColumns), alignment: .leading, spacing: 8) {
                ForEach(references) { reference in
                    Button {
                        Haptics.tap()
                        if selecting {
                            if chosen.contains(reference.id) { chosen.remove(reference.id) } else { chosen.insert(reference.id) }
                        } else {
                            current = reference.id
                            query = ""
                            withAnimation { showingGrid = false }
                        }
                    } label: {
                        ReferenceThumbnail(reference: reference, thumbnails: thumbnails, size: tileSize, selected: selecting ? chosen.contains(reference.id) : selectedID == reference.id, fullSlate: true)
                            .overlay(alignment: .topTrailing) {
                                if selecting {
                                    Image(systemName: chosen.contains(reference.id) ? "checkmark.circle.fill" : "circle")
                                        .font(Theme.title3)
                                        .foregroundStyle(chosen.contains(reference.id) ? Theme.accent : Color.white)
                                        .shadow(radius: 2)
                                        .padding(4)
                                }
                            }
                    }
                    .accessibilityLabel(reference.title)
                    .contextMenu {
                        Button {
                            selecting = true
                            chosen = [reference.id]
                        } label: { Label("Select", systemImage: "checkmark.circle") }
                        menuItems(for: reference)
                    }
                }
            }
        }
    }

    /// Two across on a phone; more on a wide iPad, none wider than about 240 points.
    private var tileColumns: Int { max(2, Int((gridWidth + 8) / 248)) }
    private var tileSize: CGFloat {
        let columns = CGFloat(tileColumns)
        return max(100, ((gridWidth - 8 * (columns - 1)) / columns).rounded(.down))
    }

    /// The scenes shown as folders, newest first: ones with references, and ones a call sheet listed that have none yet.
    private var gridScenes: [String] {
        var scenes = Set(visible.map(\.scene))
        if !searching { callSheet.scenes.forEach { scenes.insert($0.scene) } }
        return scenes.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.reversed()
    }

    private func sceneHeading(_ scene: String) -> String {
        if scene.isEmpty { return "No scene" }
        if let title = callSheet.title(for: scene) { return "Scene \(scene) · \(title)" }
        return "Scene \(scene)"
    }

    private func setups(in scene: String) -> [Reference] {
        visible
            .filter { $0.scene == scene }
            .sorted { $0.setup.localizedStandardCompare($1.setup) == .orderedAscending }
    }

    private func load(_ reference: Reference) {
        Haptics.tap()
        selectedID = reference.id
        dismiss()
    }

    private func menu(for reference: Reference?) -> some View {
        Menu {
            if let reference { menuItems(for: reference) }
            Section {
                // Phil, 2026-12-06: photos can also be stitched into one as they come in.
                Button {
                    stitching = false
                    picking = true
                } label: { Label("Import photos", systemImage: "photo.on.rectangle") }
                Button {
                    stitching = true
                    picking = true
                } label: { Label("Stitch photos into one", systemImage: "pano") }
                Button { showingCallSheet = true } label: { Label("Call sheet", systemImage: "doc.text.viewfinder") }
                Button { dismiss(); onSync() } label: { Label("Sync with nearby phones", systemImage: "arrow.triangle.2.circlepath") }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More")
    }

    /// Short, one-line rows so the whole menu fits on screen without scrolling (Phil, 2026-11-05).
    @ViewBuilder
    private func menuItems(for reference: Reference) -> some View {
        if reference.keyframes.count > 1, !reference.photoOnly {
            Button { dismiss(); action(.cutout, reference) } label: { Label("Cut-out from this scan", systemImage: "person.crop.rectangle.stack") }
        }
        Button { dismiss(); action(.hero, reference) } label: { Label(reference.hero ? "Remove hero star" : "Hero", systemImage: reference.hero ? "star.slash" : "star") }
        Button { dismiss(); action(.review, reference) } label: { Label("Review frames", systemImage: "rectangle.stack") }
        Button { dismiss(); action(.sketch, reference) } label: { Label("Sketch", systemImage: "pencil.tip.crop.circle") }
        Button { dismiss(); action(.edit, reference) } label: { Label("Edit photo (select, cut out)", systemImage: "wand.and.stars") }
        Button { dismiss(); action(.slate, reference) } label: { Label("Edit slate", systemImage: "pencil") }
        // The long menu scrolled badly and snapped back to the top (Phil, 2026-11-08), so the rarer ones are tucked away.
        Menu {
            Button { dismiss(); action(.takeLog, reference) } label: { Label("Take log", systemImage: "list.number") }
            Button { dismiss(); action(.compare, reference) } label: { Label("Compare", systemImage: "rectangle.split.2x1") }
            if ExploreView.offered {
                Button { dismiss(); action(.explore, reference) } label: { Label("Explore in 3D", systemImage: "view.3d") }
            }
        } label: { Label("More", systemImage: "ellipsis.circle") }
        Menu {
            Button { dismiss(); action(.pdf, reference) } label: { Label("PDF report", systemImage: "doc.richtext") }
            Button { dismiss(); action(.photos, reference) } label: { Label("Save to Photos", systemImage: "photo.on.rectangle.angled") }
            Button { dismiss(); action(.storyboardPhotos, reference) } label: { Label("Save in Storyboard look", systemImage: "paintbrush.pointed") }
        } label: { Label("Share", systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { dismiss(); action(.delete, reference) } label: { Label("Delete", systemImage: "trash") }
    }
}

/// One reference, large: its first photo with the slate printed big on it, and what it is underneath
/// (redesign item 8, Phil 2027-01-01).
struct GalleryPage: View {
    let reference: Reference
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .overlay(alignment: .bottomLeading) { slate.padding(12) }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Phil, 2026-11-10: short lines, so the photo gets the room. "Hold for options" is a one-off hint now.
            Text(details)
                .font(Theme.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal)
            if !notes.isEmpty {
                Text(notes)
                    .font(Theme.subheadline)
                    .foregroundStyle(Theme.fog)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal)
            }
        }
        .contentShape(Rectangle())
        .task(id: reference.id) {
            guard image == nil, let first = reference.keyframes.first else { return }
            let url = ReferenceStore.folder(for: reference.id).appendingPathComponent(first.imageFile)
            let orientation = first.uprightOrientation
            image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let cg = UIImage(contentsOfFile: url.path)?.cgImage else { return nil }
                return UIImage(cgImage: cg, scale: 1, orientation: orientation)
            }.value
        }
    }

    /// Scene, Shot and Take in big numbers, the take circled when one of its takes is circled.
    @ViewBuilder private var slate: some View {
        if reference.slateHasNumbers {
            SlateNumbers(scene: reference.scene, shot: reference.shot, take: reference.setup,
                         circled: reference.hasCircledTake, numberSize: 40, wordSize: 13)
                .softShadow()
        } else if !reference.slate.isEmpty {
            Text(reference.slate)
                .font(Theme.font(size: 30, weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .softShadow()
        }
    }

    /// When, how many takes, and how it was made.
    private var details: String {
        let takes = reference.takes.count == 1 ? "1 take" : "\(reference.takes.count) takes"
        let time = reference.created.formatted(date: .omitted, time: .shortened)
        let date = Calendar.current.isDateInToday(reference.created)
            ? "Today \(time)" : "\(reference.created.formatted(.dateTime.day().month(.abbreviated))) \(time)"
        var parts = [date, takes]
        if reference.hasDepth { parts.append("LiDAR") }
        if reference.photoOnly { parts.append("Imported") }
        return parts.joined(separator: " · ")
    }

    /// What it is called and its latest notes, in plain words.
    private var notes: String { reference.captionLines(count: 3).joined(separator: " · ") }
}

/// Small upright copies of each reference's first photo, made off the main thread.
@MainActor
final class Thumbnails: ObservableObject {
    @Published private(set) var images: [UUID: UIImage] = [:]
    /// Which placed models each picture was made with, so it is made again when they change.
    private var stamps: [UUID: String] = [:]

    /// Changes whenever a model or cut-out is added, removed, moved or posed.
    static func stamp(_ reference: Reference) -> String {
        reference.models.map { "\($0.id.uuidString.prefix(8))\($0.moved?.timeIntervalSince1970 ?? 0)\($0.transform.reduce(0, +))" }.joined(separator: ",")
    }

    /// Phil, 2026-11-12: the thumbnail shows the cut-outs and models placed in the reference, drawn into its
    /// first photo from where that photo was taken.
    @MainActor private func withModels(_ image: UIImage, reference: Reference, frame: Keyframe) -> UIImage? {
        guard let projection = frame.uprightProjection() else { return nil }
        let size = CGSize(width: 300, height: (300 * image.size.height / max(image.size.width, 1)).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let photo = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        let root = SCNNode()
        let placer = ModelPlacer(session: ARSession(), root: root, folder: ReferenceStore.folder(for: reference.id))
        let stage = ReviewStage(modelRoot: root)
        placer.load(reference.models)
        defer { placer.removeAll() }
        guard !placer.models.isEmpty else { return nil }
        stage.cameraNode.simdTransform = frame.cameraToWorld
        stage.cameraNode.camera?.projectionTransform = SCNMatrix4(projection)
        return stage.render(over: photo, size: size)
    }

    func load(_ reference: Reference) async {
        let stamp = Self.stamp(reference)
        guard images[reference.id] == nil || stamps[reference.id] != stamp, let first = reference.keyframes.first else { return }
        // A model or cut-out was just moved: wait until the editing pauses (each change cancels this task and starts it
        // again), because drawing the thumbnail loads every model and held the screen up (Phil, 2026-11-16).
        if images[reference.id] != nil {
            try? await Task.sleep(for: .seconds(2.5))
            if Task.isCancelled { return }
        }
        let url = ReferenceStore.folder(for: reference.id).appendingPathComponent(first.imageFile)
        let orientation = first.uprightOrientation
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let full = UIImage(contentsOfFile: url.path), full.size.width > 0 else { return nil }
            let size = CGSize(width: 200, height: 200 * full.size.height / full.size.width)
            guard let cg = full.preparingThumbnail(of: size)?.cgImage else { return nil }
            return UIImage(cgImage: cg, scale: 1, orientation: orientation)
        }.value
        guard let image, !Task.isCancelled else { return }
        stamps[reference.id] = stamp
        if !reference.models.isEmpty, let drawn = withModels(image, reference: reference, frame: first) {
            images[reference.id] = drawn
        } else {
            images[reference.id] = image
        }
    }
}

// MARK: - Recording

enum CaptureMode: String, CaseIterable {
    case snapshot, walk

    var label: String {
        switch self {
        // Redesign item 4 (Phil, 2027-01-01), the names approved on 2026-12-02.
        case .snapshot: return "Photo"
        case .walk: return "Walk round"
        }
    }
}

/// Holds the camera view, to take pictures of it with the 3D models in.
final class CameraViewHolder {
    weak var view: ARSCNView?
}

/// Recording new references. The camera maps the room in the background, but nothing is saved
/// until the shutter is tapped. Photo: a picture (with any 3D models) for Photos and sending.
/// Reference: each tap saves a reference. Walk around: tap to start, walk slowly round the props,
/// tap to stop and save.
struct CaptureStage: View {
    @StateObject private var freeScanner = FreeScanner()
    /// Landscape taps on the shutter sometimes never reached it (Phil, 2026-11-08), as on the reference screen:
    /// a tap inside its frame runs it from here too.
    @State private var tapCatcher = WindowTapCatcher()
    @State private var lastShutter = Date.distantPast
    @StateObject private var recorder = Recorder()
    /// While recording, the reference thumbnail stays shut (it is disabled; this stops the window watcher too).
    @MainActor static var capturing = false
    let scene: String
    var shot = ""
    let setup: String
    let name: String
    let thumbnail: AnyView
    let open: (CameraHome.Panel) -> Void
    let onSaved: (Reference) -> Void
    let onPhoto: (UIImage) -> Void
    let showToast: (String) -> Void
    /// Upright, RECENT stands in the mode line after AUTO SCAN, clear of the other words (Phil, 2026-11-12).
    var recent: RecentWord? = nil
    @AppStorage("captureMode") private var mode: CaptureMode = .snapshot
    /// Which lens a snapshot uses; anything but 1× is a plain photo (LensCamera.swift).
    @AppStorage("snapshotLens") private var lens = 1.0
    @State private var lensBusy = false
    /// The live view through the 0.5× or 3× lens, while one is picked.
    @StateObject private var lensLive = LensLive()
    /// The room tracking as it was set, while it waits for the lens to go back to 1×.
    @State private var pausedTracking: ARConfiguration?
    /// A model or cut-out is picked: its tools have the edges, so the lens buttons step aside (Phil, 2026-11-11).
    @State private var editingModel = false
    @AppStorage("useLiDAR") private var useLiDAR = true
    @AppStorage("tileGuide") private var tileGuide = false
    @AppStorage("leftHanded") private var leftHanded = false
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var holder = CameraViewHolder()
    @State private var importingModels = false
    /// A panel made with Make panel while the Storyboard look is on.
    @State private var lookPanel: LookPanel?
    @State private var scanningObject = false
    /// The model a scan made, to stand in the room once the camera is back.
    @State private var scannedModel: URL?
    /// Phil, 2026-11-22: a head just scanned, to stand in the room on a mannequin.
    @State private var scannedHead: (HeadFolder, MannequinBody, HeadFit)?
    @State private var choosingModel = false
    @State private var makingCutout = false
    @State private var choosingExample = false
    @State private var choosingAsset = false
    @State private var justSaved = false
    /// The "get its bearings" hint shows for a few seconds, then gives way to the usual line.
    @State private var bearingsHintDone = false
    @State private var bearingsTask: Task<Void, Never>?

    private var slate: String { Reference.label(scene: scene, setup: setup, shot: shot) }

    private var statusBanner: some View {
        Banner(text: status, tint: recorder.capturing ? .red : .black,
               fadesAfter: recorder.capturing || recorder.pendingSave || recorder.saving ? nil : 5,
               leading: verticalSize != .compact)
            .onAppear { timeBearingsHint(recorder.trackingNormal) }
            .onChange(of: recorder.trackingNormal) { _, normal in timeBearingsHint(normal) }
    }

    private func startCleanView() {
        Diagnostics.log("Clean view started")
        ScreenshotMode.shared.viewing = true
    }

    /// The next slate: Scene, Shot and Take as big numbers (redesign item 1), or the old pill for a letter-only slate.
    @ViewBuilder private func slateButton(nextWord: Bool) -> some View {
        Group {
            if setup.first?.isNumber == true {
                SlateCard(scene: scene, shot: shot, take: setup, fresh: justSaved) {
                    TapGate.run("Slate") { open(.nextSlate) }
                }
            } else {
                TopPill(text: (nextWord ? "Next: " : "") + (slate.isEmpty ? "no slate" : slate), systemImage: "pencil") {
                    TapGate.run("Slate") { open(.nextSlate) }
                }
            }
        }
        .disabled(recorder.capturing)
        .caughtTap("Slate", enabled: !recorder.capturing) { open(.nextSlate) }
        // A bump when the take number moves on, so the change is noticed.
        .scaleEffect(justSaved ? 1.15 : 1, anchor: .leading)
        .animation(.spring(duration: 0.35, bounce: 0.5), value: justSaved)
    }

    /// Torch, Measure, 3D scan, Hide and Help, each named (redesign item 2): a column down the right edge with the
    /// phone upright, in the top bar with it on its side.
    @ViewBuilder private func tools(vertical: Bool, words: Bool = true) -> some View {
        TorchButton(word: words ? "Torch" : nil, vertical: vertical)
        // Works while a scan or recording is going, too.
        MeasureToggle(measurer: recorder.measurer, word: words, vertical: vertical)
        if FreeScanner.supported {
            EdgeTool(title: words ? "3D scan" : "", systemImage: "cube.transparent", vertical: vertical, tapName: "Scan") {
                freeScanner.start(recorder)
            }
            .disabled(recorder.capturing)
            .accessibilityLabel("3D scan")
        }
        EdgeTool(title: words ? "Hide" : "", systemImage: "eye.slash", vertical: vertical, tapName: "Hide controls") { startCleanView() }
            .accessibilityLabel("Hide controls")
        EdgeTool(title: words ? "Help" : "", systemImage: "questionmark.circle", vertical: vertical, tapName: "Help") { open(.help) }
            .accessibilityLabel("Help")
    }

    private func topBar(lidarWord: Bool, spacing: CGFloat, nextWord: Bool = true, toolWords: Bool = true) -> some View {
        HStack(spacing: spacing) {
            slateButton(nextWord: nextWord)
            // Phil, 2026-11-17: on its side GUIDE was hidden behind the model tools beside the shutter; it stands up here.
            if verticalSize == .compact, mode == .walk, !recorder.capturing {
                GuideWord(on: tileGuide) { toggleGuide() }
            } else if mode == .walk, !recorder.capturing {
                GuidePlaced(placer: recorder.placer, top: true, on: tileGuide) { toggleGuide() }
            }
            Spacer()
            if Recorder.lidarAvailable {
                TopPill(text: lidarWord ? "LiDAR" : "", systemImage: "dot.circle.viewfinder", highlighted: useLiDAR) {
                    TapGate.run("LiDAR") { useLiDAR.toggle() }
                }
                .disabled(recorder.capturing)
                .caughtTap("LiDAR", enabled: !recorder.capturing) { useLiDAR.toggle() }
                .accessibilityLabel(useLiDAR ? "LiDAR on" : "LiDAR off")
            } else {
                // No LiDAR here: the pill stays, dimmed, and says why when tapped.
                TopPill(text: lidarWord ? "LiDAR" : "", systemImage: "dot.circle.viewfinder") {
                    TapGate.run("LiDAR") { showToast(DeviceSupport.apology("LiDAR")) }
                }
                .opacity(0.45)
                .accessibilityLabel("LiDAR not available")
            }
            // On its side the tools stand in the top bar with their words beside them; upright they run down the right edge.
            if verticalSize == .compact { tools(vertical: false, words: toolWords) }
        }
        .padding(.horizontal, 12)
        .foregroundStyle(.white)
    }

    /// The stage with the live view of another lens behind its controls (split from `stage` for the compiler's sake).
    var body: some View {
        stage
        .onReceive(recorder.placer.$selectedModel) { picked in
            editingModel = picked != nil
            if picked != nil, lens != 1 { lens = 1 }
        }
        .onChange(of: lens) { _, picked in
            StoryboardLook.shared.suspended = picked != 1
            syncLens()
            // Phil, 2026-11-12: say what the other lenses cost, every time one is picked.
            // Phil, 2026-11-19: the lenses stand in Auto scan too; picking one there moves to Manual scan, and says what goes.
            if picked != 1 {
                let name = picked == 0.5 ? "Wide (0.5×)" : picked == 3 ? "Telephoto (3×)" : "\(Int(picked))×"
                if mode == .walk { mode = .snapshot }
                showToast("\(name) is a plain photo lens. Unavailable: Walk round, room map, models, measuring and the guide")
            }
        }
        .onChange(of: mode) { _, new in
            if new == .walk, lens != 1 {
                lens = 1
                showToast("Walk round always uses the 1× lens")
            }
            syncLens()
        }
        .onChange(of: recorder.capturing) { _, _ in syncLens() }
        .onChange(of: recorder.pendingSave) { _, _ in syncLens() }
        .onChange(of: recorder.saving) { _, _ in syncLens() }
        // Measuring and placing models need the room camera: back to 1× for them.
        .onReceive(recorder.measurer.$active) { on in if on, lensLive.lens != nil { lens = 1 } }
        .onChange(of: choosingModel) { _, on in if on, lens != 1 { lens = 1 } }
        .onReceive(NotificationCenter.default.publisher(for: SurfaceTest.willStart)) { _ in dropLens() }
    }

    private var stage: some View {
        CameraLayout(evenRow: true) {
            // Phil, 2026-11-10: nothing clipped. The full row when it fits, then tighter, then LiDAR as its lit icon only.
            ViewThatFits(in: .horizontal) {
                // Phil, 2026-11-28: the row was cramped and the torch got pressed by mistake: wider gaps first.
                topBar(lidarWord: true, spacing: 16)
                topBar(lidarWord: true, spacing: 12)
                topBar(lidarWord: false, spacing: 12)
                topBar(lidarWord: false, spacing: 10, nextWord: false)
                topBar(lidarWord: false, spacing: 6)
                // Phil's 1275 screenshot (Tk 66, upright): still too wide, Help ran off the edge and pushed
                // everything below it sideways. The slate without the word "Next" is the last resort.
                topBar(lidarWord: false, spacing: 4, nextWord: false)
            }
        } preview: {
            ZStack {
                CameraView(session: recorder.session, content: recorder.modelsNode, onMake: { view in
                    recorder.placer.attachGestures(to: view)
                    recorder.measurer.attachGestures(to: view)
                    LiveOccluder.attach(to: view, placer: recorder.placer)
                    holder.view = view
                }, storyboardLook: true)
                // Phil, 2026-11-19: froze on the wide lens. The room view stays drawn over the lens preview behind it
                // (its last picture, standing still), so it steps aside while another lens is live.
                .opacity(lensLive.session == nil ? 1 : 0)
                .overlay(alignment: .top) {
                    // The picked model's tools take the edges while it is picked (the ring).
                    if !editingModel {
                        StoryboardLookBar {
                            lookPanel = LookPanel.make(from: holder.view, scene: scene, shot: shot)
                        }
                        .padding(.top, 112)
                    }
                }
                .fullScreenCover(item: $lookPanel) { PanelEditor(panel: $0.panel, close: { lookPanel = nil }) }
                // Phil, 2026-11-19: wide and telephoto were black behind the room view. The other lens now draws on top of it.
                if let session = lensLive.session {
                    LensPreview(session: session).ignoresSafeArea().allowsHitTesting(false)
                        .id(ObjectIdentifier(session))
                }
                // Dots on everything the scan has covered, building up as you walk round.
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { recorder.viewport = geometry.size }
                        .onChange(of: geometry.size) { _, size in recorder.viewport = size }
                }
                .allowsHitTesting(false)
                if let dots = recorder.scanDots {
                    Image(uiImage: dots)
                        .resizable()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
                // Phil, 2026-11-21: film frames (4:3 … 2.39); snapshots and screenshots are cropped to it.
                FilmFrameMatte()
                if !editingModel, !recorder.capturing {
                    // Upright in the picture's bottom corner; on its side the bottom corner holds 3D models, so the top one.
                    FilmFrameWord(showToast: showToast)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: verticalSize == .compact ? .topLeading : .bottomLeading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .clearOfControls()
                        .hiddenInScreenshots()
                }
                MeasureReticle(measurer: recorder.measurer).hiddenInScreenshots()
                if mode == .snapshot && (recorder.pendingSave || recorder.saving || justSaved) {
                    ScanProgressOverlay(
                        progress: justSaved ? 1 : recorder.scanProgress, saved: justSaved,
                        mapping: recorder.mappingStatus, points: recorder.pointCount)
                        .clearOfControls()
                        .hiddenInScreenshots()
                        .transition(.opacity)
                }
                VStack {
                    // Phil, 2026-11-12: on its side the instruction line goes to the bottom, out of the top row's way.
                    // Phil, 2026-11-21: the mapping line covered the top edge while working on a model; it waits until Done.
                    if verticalSize != .compact, !editingModel {
                        // Under the slate, clear of the tools down the right edge (redesign items 2 and 3).
                        statusBanner
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 10)
                            .padding(.trailing, 62)
                    }
                    Spacer()
                    TorchDial()
                    MeasureHint(measurer: recorder.measurer)
                    MeasureBar(measurer: recorder.measurer)
                    ModelOverlay(placer: recorder.placer)
                    if let error = recorder.error {
                        Text(error).font(Theme.callout).padding(10)
                            .background(Color.red.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                    }
                    // Phil's drawing on 1396: on its side this ran under Delete along the bottom. While a model's tools
                    // hold the edges the saving line waits.
                    if verticalSize == .compact, !editingModel { statusBanner }
                }
                .padding(8)
                .clearOfControls()
                .hiddenInScreenshots()
                // Phil, 2026-11-20: the picked model's tools stand round the edges, the middle stays clear.
                ModelEdgeTools(placer: recorder.placer, measurer: recorder.measurer, onAdd: { choosingModel = true })
                    .padding(8)
                    .clearOfControls()
                    .hiddenInScreenshots()
                if verticalSize != .compact, !editingModel {
                    // Phone upright: the tools down the right edge, each with its word (redesign item 2). They step
                    // aside while a model is picked, whose own tools take the edges then.
                    VStack(spacing: 14) { tools(vertical: true) }
                        .padding(.top, 14)
                        .padding(.trailing, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .clearOfControls()
                        .hiddenInScreenshots()
                }
            }
        } modes: { vertical in
            HStack(spacing: 24) {
                ModePicker(modes: CaptureMode.allCases, label: \.label, selection: $mode, vertical: vertical, large: true)
                    .disabled(recorder.capturing)
                    .opacity(recorder.capturing ? 0.4 : 1)
                if !vertical, let recent, !recorder.capturing { recent }
            }
        } leading: {
            thumbnail.disabled(recorder.capturing)
                .onAppear { Self.capturing = recorder.capturing }
                .onChange(of: recorder.capturing) { _, value in Self.capturing = value }
        } shutter: {
            ShutterButton(style: shutterStyle, busy: recorder.pendingSave || recorder.saving) {
                shutterOnce()
            }
            .modifier(WindowFrame { frame in tapCatcher.targets["Capture shutter"] = (frame, { shutterOnce() }) })
            .overlay(alignment: verticalSize == .compact ? (leftHanded ? .trailing : .leading) : .top) {
                if mode == .snapshot || mode == .walk, !recorder.capturing, !editingModel {
                    // On its side the lenses stand in a column beside the shutter, clear of the mode words.
                    if verticalSize == .compact {
                        LensChooser(zoom: $lens, vertical: true)
                            .offset(x: leftHanded ? 52 : -52).disabled(lensBusy)
                    } else {
                        // Upright they sit above the mode words, not on them.
                        LensChooser(zoom: $lens).offset(y: -66).disabled(lensBusy)
                    }
                }
                if mode == .walk, !recorder.capturing, verticalSize != .compact {
                    // Phil, 2026-11-14: the tiling guide's switch on the camera screen, above the lenses.
                    GuidePlaced(placer: recorder.placer, top: false, on: tileGuide) { toggleGuide() }.offset(y: -110)
                }
            }
            .disabled(recorder.saving || lensBusy)
            .accessibilityLabel(shutterLabel)
        } trailing: {
            WithScreenshot(camera: { holder.view }, toast: showToast, size: 74, evenCells: true,
                           lens: { await lensLive.photo().flatMap { UIImage(data: $0) } },
                           register: { frame, action in tapCatcher.targets["Screenshot"] = (frame, action) }) {
                if recorder.capturing {
                    ViewsCounter(count: recorder.keyframeCount)
                } else {
                    // On its side the cube moves to the opposite edge of the screen (see the overlay below).
                    ModelsBesideScreenshot { choosingModel = true }
                }
            }
        }
        .overlay(alignment: leftHanded ? .bottomTrailing : .bottomLeading) {
            if verticalSize == .compact, !recorder.capturing {
                ModelsEdgeButton(measurer: recorder.measurer, placer: recorder.placer) { choosingModel = true }
            }
        }
        .overlay { MeasurePointer(measurer: recorder.measurer) }
        .overlay { MeasureEntry(measurer: recorder.measurer).hiddenInScreenshots() }
        .overlay { CleanViewControls(snap: shutterOnce) }
        // Phil, 2026-11-21: a volume button presses the shutter, with or without the controls, as in the iPhone Camera.
        .modifier(CaptureButtonAction(action: volumeShutter))
        // Phil, 2026-11-18: 3D models, the gallery and the scans list are one menu now: the gallery, with the ways to
        // add things along its top and an edit menu on each scan.
        .sheet(isPresented: $choosingModel) {
            AssetGallery(
                placer: recorder.placer,
                actions: { action in
                    choosingModel = false
                    Task {
                        try? await Task.sleep(for: .seconds(0.5))
                        switch action {
                        case .importModel: importingModels = true
                        case .cutout: makingCutout = true
                        case .examples: choosingExample = true
                        case .scan: startObjectScan()
                        }
                    }
                },
                canScan: ObjectScanView.supported && !recorder.capturing && !recorder.pendingSave && !recorder.saving,
                scanApology: ObjectScanView.supported ? nil : DeviceSupport.apology("3D scanning")
            ).themed()
        }
        .fullScreenCover(isPresented: $scanningObject, onDismiss: endObjectScan) {
            ObjectScanView(onPlace: { scannedModel = $0 }, onMannequin: { scannedHead = ($0, $1, $2) })
        }
        .sheet(isPresented: $makingCutout) { CutoutMaker(placer: recorder.placer).themed() }
        .sheet(isPresented: $choosingExample) { ExamplesSheet(placer: recorder.placer).themed() }
        .fileImporter(isPresented: $importingModels, allowedContentTypes: ModelImport.pickerTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { recorder.placer.add(from: urls, keep: true) }
        }
        .overlay { FreeScanOverlay(scanner: freeScanner) { recorder.placer.add(from: [$0]) } }
        .onAppear {
            recorder.onSaved = { reference in
                onSaved(reference)
                withAnimation(.snappy) { justSaved = true }
                Task {
                    try? await Task.sleep(for: .seconds(0.8))
                    withAnimation(.snappy) { justSaved = false }
                }
            }
            // Opens on 1×, as the Camera app does.
            if lens != 1 { lens = 1 }
            recorder.prepare(useLiDAR: useLiDAR)
        }
        .onAppear { tapCatcher.install() }
        .onDisappear {
            pausedTracking = nil
            lensLive.stop()
            ScreenshotMode.shared.viewing = false
            tapCatcher.remove()
            recorder.stop()
        }
        .onChange(of: showPoints) { _, show in
            holder.view?.debugOptions = show ? [.showFeaturePoints] : []
        }
        .onChange(of: useLiDAR) { _, on in
            dropLens()
            recorder.stop()
            recorder.prepare(useLiDAR: on, keepModels: true)
        }
    }

    /// The points ARKit is locking onto, shown while scanning a reference or walking around.
    private var showPoints: Bool {
        (mode == .snapshot && (recorder.pendingSave || recorder.saving)) || (mode == .walk && recorder.capturing)
    }

    private var shutterLabel: String {
        switch mode {
        case .snapshot: return "Save reference"
        case .walk: return recorder.capturing ? "Stop and save" : "Start recording"
        }
    }

    /// The camera view as it looks, with any 3D models in it.
    private func takePhoto() {
        let camera = holder.view
        Task { @MainActor in
            guard let image = await Screenshot.captureClean(camera: camera) else { return }
            onPhoto(image)
        }
    }

    private var shutterStyle: ShutterButton.Style {
        switch mode {
        case .snapshot: return .photo
        case .walk: return recorder.capturing && !recorder.pendingSave ? .stop : .record
        }
    }

    /// A volume button (or Camera Control) presses the shutter, as in the iPhone Camera (Phil, 2026-11-21: it used to
    /// work only without the controls). Not while a menu, sheet or other screen is open over the camera.
    private func volumeShutter() {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
        guard window?.rootViewController?.presentedViewController == nil else {
            Diagnostics.log("Capture button ignored: a screen is open over the camera")
            return
        }
        shutterOnce()
    }

    private func toggleGuide() {
        Haptics.tap()
        tileGuide.toggle()
        showToast(tileGuide ? "Guide on: rings appear round you when you start recording" : "Guide off")
    }

    private func shutterOnce() {
        guard !recorder.saving, Date().timeIntervalSince(lastShutter) > 0.6 else { return }
        lastShutter = Date()
        Diagnostics.log("Capture shutter pressed (\(Screen.orientation.isLandscape ? "landscape" : "portrait"), \(mode))")
        shutterTapped()
    }

    /// The object scanner has its own camera: the room tracking waits for it (as for the Surface test).
    private func startObjectScan() {
        Diagnostics.log("Object scan opened")
        scannedModel = nil
        scannedHead = nil
        recorder.measurer.active = false
        Task {
            // Another lens's own camera is closed first, then the room tracking waits.
            if lens != 1 {
                lens = 1
                try? await Task.sleep(for: .seconds(0.4))
            }
            recorder.session.pause()
            // The room camera is let go of before the scanner asks for it.
            try? await Task.sleep(for: .seconds(0.7))
            scanningObject = true
        }
    }

    /// Back from the scanner: the camera starts again (models and marks kept) and the new model stands where it points.
    private func endObjectScan() {
        recorder.prepare(useLiDAR: useLiDAR, keepModels: true)
        if let (head, body, fit) = scannedHead {
            scannedHead = nil
            Task {
                for _ in 0..<20 where recorder.session.currentFrame == nil || !recorder.trackingNormal {
                    try? await Task.sleep(for: .seconds(0.25))
                }
                if recorder.placer.addMannequin(body, head: head, fit: fit, base: nil) {
                    showToast("Mannequin ready with the scanned head")
                } else if let error = recorder.placer.modelError {
                    showToast(error)
                    recorder.placer.modelError = nil
                }
            }
            return
        }
        guard let url = scannedModel else { return }
        scannedModel = nil
        Task {
            // The new session needs a moment before it has a frame to place things with.
            for _ in 0..<20 where recorder.session.currentFrame == nil || !recorder.trackingNormal {
                try? await Task.sleep(for: .seconds(0.25))
            }
            // Phil, 2026-12-08: it waits for Place here (its button grows into the middle and back), no words needed.
            recorder.placer.add(from: [url])
        }
    }

    /// Shows the view through the picked lens. The room tracking only runs on 1×: it waits while another lens
    /// is live, and carries on (models and marks kept) back at 1×. Scanning, saving and Auto scan stay on 1×.
    private func syncLens() {
        let free = mode == .snapshot && !recorder.capturing && !recorder.pendingSave && !recorder.saving
        let wanted = free ? LensCamera.lenses.first(where: { $0.zoom == lens && $0.zoom != 1 }) : nil
        guard wanted != lensLive.lens else { return }
        if let wanted {
            if lensLive.lens == nil {
                pausedTracking = recorder.session.configuration
                recorder.measurer.active = false
                recorder.session.pause()
                Diagnostics.log("Lens view: room camera paused")
            }
            lensLive.onInterrupted = { lens = 1 }
            lensLive.onFailed = {
                Diagnostics.log("Lens view: could not open \(wanted.label)")
                showToast("Couldn't open the \(wanted.label) lens")
                lens = 1
            }
            if lensLive.start(wanted) {
                Diagnostics.log("Lens view: \(wanted.label)")
            }
        } else {
            Diagnostics.log("Lens view: back to 1×")
            lensLive.stop { resumeTracking() }
        }
    }

    private func resumeTracking() {
        Diagnostics.log("Lens view: room camera starting again")
        if let configuration = pausedTracking { recorder.session.run(configuration) }
        pausedTracking = nil
    }

    /// Back to 1× at once, for something that starts the room camera itself.
    private func dropLens() {
        pausedTracking = nil
        lensLive.stop()
        if lens != 1 { lens = 1 }
    }

    /// A snapshot through the lens that is live.
    private func liveLensSnapshot() {
        guard let chosen = lensLive.lens, !lensBusy else { return }
        lensBusy = true
        Diagnostics.log("Lens snapshot on \(chosen.label) (live)")
        Task {
            let data = await lensLive.photo()
            lensBusy = false
            saveLensPhoto(data, chosen)
        }
    }

    private func saveLensPhoto(_ data: Data?, _ chosen: LensCamera.Lens) {
        guard let data else {
            showToast("Couldn't take the \(chosen.label) photo")
            return
        }
        do {
            var reference = try PhotoLibrary.makeReference(from: data, scene: scene, setup: setup)
            reference.shot = shot
            reference.name = name.isEmpty ? "\(chosen.label) photo" : name
            try ReferenceStore.save(reference)
            if let image = UIImage(data: data) { onPhoto(FilmFrame.crop(image)) }
            onSaved(reference)
        } catch {
            Diagnostics.log("Lens snapshot could not be saved: \(error)")
            showToast("Couldn't save the \(chosen.label) photo")
        }
    }

    /// A snapshot on the 0.5× or 3× lens: tracking pauses, the photo is taken, tracking carries on.
    private func lensSnapshot() {
        guard let chosen = LensCamera.lenses.first(where: { $0.zoom == lens }), !lensBusy else { return }
        lensBusy = true
        let configuration = recorder.session.configuration
        recorder.session.pause()
        Diagnostics.log("Lens snapshot on \(chosen.label)")
        Task {
            let data = await LensCamera.photo(chosen)
            if let configuration { recorder.session.run(configuration) }
            lensBusy = false
            saveLensPhoto(data, chosen)
        }
    }

    private func shutterTapped() {
        switch mode {
        case .snapshot where lensLive.lens != nil && !recorder.capturing:
            liveLensSnapshot()
        case .snapshot where lens != 1 && LensCamera.lenses.contains(where: { $0.zoom == lens }) && !recorder.capturing:
            lensSnapshot()
        case .snapshot:
            takePhoto()
            // Another tap while waiting for the map adds a second view to the same reference.
            if !recorder.capturing {
                recorder.autoCapture = false
                recorder.begin(scene: scene, setup: setup, name: name, shot: shot)
            }
            recorder.captureNow()
            recorder.saveWhenReady()
        case .walk:
            if recorder.capturing {
                recorder.saveWhenReady()
            } else {
                recorder.autoCapture = true
                recorder.begin(scene: scene, setup: setup, name: name, shot: shot)
            }
        }
    }

    /// Shows the bearings hint for four seconds each time tracking is lost.
    private func timeBearingsHint(_ normal: Bool) {
        bearingsTask?.cancel()
        bearingsHintDone = false
        guard !normal else { return }
        bearingsTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation { bearingsHintDone = true }
        }
    }

    private var status: String {
        let ready = recorder.canSaveMap
        if recorder.saving { return "Saving \(slate)…" }
        if recorder.pendingSave {
            return "Mapping the room. Move the phone gently side to side and it saves by itself. Tap again to save now."
        }
        if recorder.capturing {
            if recorder.full { return "This scan is full. Tap stop to save." }
            if recorder.tooFastNow { return "Slower: the pictures are blurring" }
            if !recorder.trackingNormal { return "Lost its place. Point back at somewhere already scanned." }
            return recorder.tilesTotal > 0
                ? "Recording \(slate). Walk round, or turn on the spot to fill the rings (\(recorder.tilesFilled) of \(recorder.tilesTotal)). Tap stop to save."
                : "Recording \(slate). Walk slowly round the props, then tap stop."
        }
        if !recorder.trackingNormal && !bearingsHintDone {
            let start = mode == .walk ? "Press record" : "Tap the shutter"
            return "\(start). Move the phone slowly so the camera can get its bearings"
        }
        switch mode {
        case .snapshot:
            return ready ? "Point at the props and tap to save \(slate)" : "Move the phone gently to map the room, then tap to save \(slate)"
        case .walk:
            return "Tap record, then walk slowly round the props for \(slate)"
        }
    }
}

// MARK: - Reset

/// A time kept by reference, so closures captured from older copies of a view share it.
final class LastTime {
    var date = Date.distantPast
}

/// Putting a set back: the reference's ghost over the live camera, with edge guides to line it
/// up. The shutter saves a snapshot, Log logs the take, and Pause freezes the picture to fade or
/// wipe between the reference and now.
struct ResetStage: View {
    /// Whether the ruler is on: drags then draw lines, so the swipe for ghost strength steps aside.
    @State private var measuring = false
    /// A model is picked: its tools take the edges, so the layer chips and the Look buttons step aside.
    @State private var modelPicked = false
    @StateObject private var restorer: Restorer
    @Binding var reference: Reference
    @ObservedObject var thumbnails: Thumbnails
    let open: (CameraHome.Panel) -> Void
    let close: () -> Void
    let showToast: (String) -> Void
    let onPhoto: (UIImage) -> Void
    @AppStorage("ghostOpacity") private var ghostOpacity = 0.5
    /// Pause on the left and Log on the right, for the left hand.
    @AppStorage("leftHanded") private var leftHanded = false
    /// Compare by wiping across instead of fading.
    @AppStorage("compareStyleWipe") private var wipe = true
    @State private var ghostShown = true
    /// Phil, 2026-11-15: background functions (ghost, backdrop, walk) apart from editing (models, cut-outs, measuring).
    @State private var section: ResetSection = .background
    /// Help > Touch: no sections, the touch decides (Restorer.simpleTouch).
    @AppStorage("simpleTouch") private var simpleTouch = false
    @State private var showingAdd = false
    /// Where an imported photo sits over the camera (moved, scaled, turned, mirrored by hand).
    @State private var photoPose = PhotoPose()
    /// Phil, 2026-11-09: an imported photo can be masked by hand so only part of it (the props on the table)
    /// shows over the camera. White where it shows; saved beside the photo.
    @State private var ghostMask: UIImage?
    @State private var maskingGhost = false
    /// Other references laid over this one (Layers.swift).
    let others: [Reference]
    let added: (Reference) -> Void
    @State private var editingPhoto: EditTarget?
    @State private var layers: [OverlayLayer] = []
    @State private var layerPictures: [UUID: (photo: UIImage, mask: UIImage?)] = [:]
    @State private var addingLayer = false
    /// Phil, 2026-11-11: the ••• menu did nothing on its side. It is a sheet of plain buttons now, which
    /// opens from the window watcher too.
    @State private var showingMore = false
    /// Storyboard mode (StoryboardScreen.swift), from the ••• menu (Phil, 2026-11-18).
    @State private var storyboarding = false
    @State private var lookPanel: LookPanel?
    @ObservedObject private var look = StoryboardLook.shared
    /// While swiping the ghost strength, the cursor shows.
    @State private var swipingStrength = false
    /// While swiping, how far towards now the view is, for the THEN and NOW tags; nil hides them.
    @State private var tagsValue: Double?
    /// The little swipe demonstration shown when a reference loads.
    @State private var showSwipeHint = true
    /// A one-time tip near the top (edge guides, pause, first measurement), gone after nine seconds.
    @State private var tip: String?
    @State private var tagsTask: Task<Void, Never>?
    /// While paused: 0 shows the reference, 1 the frozen live picture.
    @State private var toNow = 1.0
    @State private var importingModel = false
    @State private var makingCutout = false
    @State private var choosingExample = false
    @State private var choosingAsset = false
    @State private var notingTake: Take?
    @State private var holder = CameraViewHolder()
    @State private var tapCatcher = WindowTapCatcher()
    @State private var lastPauseToggle = LastTime()
    @State private var lastShutter = LastTime()
    @State private var lastLog = LastTime()

    init(
        reference: Binding<Reference>, others: [Reference] = [], added: @escaping (Reference) -> Void = { _ in }, thumbnails: Thumbnails,
        open: @escaping (CameraHome.Panel) -> Void, close: @escaping () -> Void,
        showToast: @escaping (String) -> Void, onPhoto: @escaping (UIImage) -> Void
    ) {
        _reference = reference
        self.others = others
        self.added = added
        _restorer = StateObject(wrappedValue: Restorer(reference: reference.wrappedValue))
        self.thumbnails = thumbnails
        self.open = open
        self.close = close
        self.showToast = showToast
        self.onPhoto = onPhoto
    }

    // The layer picker, the Edit window and the photo mask are added apart from the rest, so the compiler can check
    // the body in time.
    var body: some View { editingSheets(watching(stage)) }

    private var stage: some View {
        CameraLayout(bars: false, shutterSecond: true) {
            topBar
        } preview: {
            preview
        } modes: { vertical in
            if !restorer.paused, !simpleTouch {
                ModePicker(modes: ResetSection.allCases, label: \.label, selection: $section, vertical: vertical)
            }
        } leading: {
            if leftHanded { pauseButton } else { logButton }
        } shutter: {
            ShutterButton(style: .photo, ring: restorer.matched ? .green : .white) { snapshotOnce() }
                .modifier(WindowFrame { frame in tapCatcher.targets["Shutter"] = (frame, { snapshotOnce() }) })
                .disabled(restorer.status != .ready || restorer.paused)
                .opacity(restorer.paused ? 0 : restorer.status == .ready ? 1 : 0.5)
                .shadow(color: .black.opacity(0.5), radius: 3)
                .accessibilityLabel("Snapshot")
        } trailing: {
            WithScreenshot(camera: { holder.view }, toast: showToast, size: 74, evenCells: true, screenshotFirst: true,
                           register: { frame, action in tapCatcher.targets["Screenshot"] = (frame, action) }) {
                if leftHanded { logButton } else { pauseButton }
            }
        }
        .overlay { MeasurePointer(measurer: restorer.measurer) }
        .overlay { MeasureEntry(measurer: restorer.measurer).hiddenInScreenshots() }
        .sheet(item: $notingTake) { take in
            TakeEditor(take: take, slate: reference.slate) { logged in
                reference.takes.append(logged)
                save()
            }
            .themed()
        }
        .sheet(isPresented: $showingAdd) { MoreSheet(items: addItems).themed() }
        .sheet(isPresented: $makingCutout) { CutoutMaker(placer: restorer.placer).themed() }
        .sheet(isPresented: $choosingExample) { ExamplesSheet(placer: restorer.placer).themed() }
        .sheet(isPresented: $choosingAsset) { AssetGallery(placer: restorer.placer).themed() }
        .fileImporter(isPresented: $importingModel, allowedContentTypes: ModelImport.pickerTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { restorer.placer.add(from: urls, keep: true) }
        }
        .onAppear {
            tapCatcher.install()
            layers = OverlayLayer.load(for: reference.id).filter { layer in others.contains { $0.id == layer.reference } }
            loadLayerPictures()
            if reference.photoOnly {
                photoPose = PhotoPose.load(reference.id)
                ghostMask = GhostMask.load(reference.id)
                showTip("Line the photo up: two fingers move it, pinch to size, twist to turn. Double tap puts it back. Flip is in the ••• menu.", key: "tip.photoPose")
            }
            // Checked under the same light it was shot with.
            if let level = reference.torch, Torch.shared.available {
                Torch.shared.set(on: true, level: level)
                showToast("Torch on at \(Int((level * 100).rounded()))%, as when this was shot")
            }
        }
        .onDisappear {
            ScreenshotMode.shared.viewing = false
            tapCatcher.remove()
            restorer.stop()
        }
    }

    /// Shows a tip once ever (per key), for nine seconds.
    /// Reads each layer's photo once, off the main thread.
    private func loadLayerPictures() {
        let wanted = layers.compactMap { layer in others.first { $0.id == layer.reference } }
            .filter { layerPictures[$0.id] == nil }
        guard !wanted.isEmpty else { return }
        Task {
            for reference in wanted {
                let picture = await Task.detached(priority: .userInitiated) { OverlayLayer.picture(of: reference) }.value
                if let picture { layerPictures[reference.id] = picture }
            }
        }
    }

    private func showTip(_ text: String, key: String) {
        guard !UserDefaults.standard.bool(forKey: key), tip == nil else { return }
        UserDefaults.standard.set(true, forKey: key)
        withAnimation(.snappy) { tip = text }
        Task {
            try? await Task.sleep(for: .seconds(9))
            withAnimation(.snappy) { if tip == text { tip = nil } }
        }
    }

    private var logButton: some View {
        SideButton(title: "Log T\(reference.nextTakeNumber)", systemImage: "checkmark.circle", tint: Theme.accent) {
            logTakeOnce()
        }
        .modifier(WindowFrame { frame in tapCatcher.targets["Log"] = (frame, { logTakeOnce() }) })
        .shadow(color: .black.opacity(0.6), radius: 3)
        .holdHint("logNote", "Hold: add a note", above: true, delay: 9)
        .contextMenu {
            Button { notingTake = newTake() } label: { Label("Log with a note", systemImage: "square.and.pencil") }
            Button { open(.takeLog(reference.id)) } label: { Label("Take log", systemImage: "list.number") }
        }
        .accessibilityLabel("Log take \(reference.nextTakeNumber)")
        .opacity(restorer.paused ? 0 : 1)
        .disabled(restorer.paused)
    }

    private var pauseButton: some View {
        PauseButton(paused: restorer.paused) { togglePause() }
            .modifier(WindowFrame { frame in tapCatcher.targets["Pause"] = (frame, { togglePause() }) })
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { TapGate.run("Back to recording") { close() } } label: { Image(systemName: "xmark").font(Theme.title3) }
                .accessibilityLabel("Back to recording")
                .caughtTap("Back to recording") { close() }
            // This reference: tap to hide or show the ghost, press and hold for all references.
            ReferenceThumbnail(reference: reference, thumbnails: thumbnails, size: 34, selected: ghostShown)
                .opacity(ghostShown ? 1 : 0.5)
                .onTapGesture { TapGate.run("Ghost") { toggleGhost() } }
                .onLongPressGesture { TapGate.run("hold Ghost") { open(.gallery) } }
                .caughtTap("Ghost", hold: { open(.gallery) }) { toggleGhost() }
                .holdHint("resetThumb", "Hold: all references", delay: 2.5)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(ghostShown ? "Hide the ghost" : "Show the ghost")
            TopPill(text: reference.slate.isEmpty ? "Take \(reference.nextTakeNumber)" : "\(reference.slate) · T\(reference.nextTakeNumber)",
                    short: "Take \(reference.nextTakeNumber)") {
                TapGate.run("Take pill") { open(.takeLog(reference.id)) }
            }
            .caughtTap("Take pill") { open(.takeLog(reference.id)) }
            Spacer(minLength: 0)
            if restorer.paused {
                // Small, in the top bar, so it covers none of the picture.
                Text("PAUSED")
                    .font(Theme.caption.weight(.heavy))
                    .foregroundStyle(Color.orange)
                    .accessibilityLabel("Paused")
                TopPill(text: wipe ? "Wipe" : "Fade", systemImage: wipe ? "rectangle.split.2x1" : "square.on.square") {
                    TapGate.run("Fade or wipe") { toggleWipe() }
                }
                .accessibilityLabel(wipe ? "Wiping. Switch to fade" : "Fading. Switch to wipe")
                .caughtTap("Fade or wipe") { toggleWipe() }
            } else {
                // Changes, Hold view and Torch live in the ••• menu; each shows here only while it is on.
                if restorer.usesDepth, restorer.showDifferences {
                    Button { TapGate.run("Changes") { restorer.showDifferences = false } } label: {
                        Image(systemName: "square.2.layers.3d").font(Theme.title3).foregroundStyle(Theme.accent)
                    }
                    .accessibilityLabel("Hide LiDAR changes")
                    .caughtTap("Changes") { restorer.showDifferences = false }
                }
                if !reference.photoOnly, restorer.lockedKeyframe != nil {
                    Button { TapGate.run("Hold view") { restorer.toggleLock() } } label: {
                        Image(systemName: "lock.fill").font(Theme.title3).foregroundStyle(Theme.accent)
                    }
                    .accessibilityLabel("Follow the camera")
                    .caughtTap("Hold view") { restorer.toggleLock() }
                }
                TorchButton(onlyWhenOn: true)
            }
            Button { TapGate.run("More") { showingMore = true } } label: {
                Image(systemName: "ellipsis.circle").font(Theme.title3)
            }
            .accessibilityLabel("More")
            .caughtTap("More") { showingMore = true }
        }
        .padding(.horizontal, 12)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 3)
        .sheet(isPresented: $showingMore) {
            MoreSheet(items: moreItems).themed()
        }
        .fullScreenCover(isPresented: $storyboarding, onDismiss: { StoryboardLook.shared.refresh() }) {
            StoryboardScreen(liveFrame: { [weak r = restorer] in r?.session.currentFrame?.capturedImage },
                             referencePhoto: restorer.startPhoto, scene: reference.scene, shot: reference.shot)
                .themed()
        }
    }

    /// What + offers in simple touch mode.
    private var addItems: [MoreSheet.Item] {
        [
            .init("Gallery", "square.grid.2x2") { placeIfNeeded(); choosingAsset = true },
            .init("3D model", "cube") { placeIfNeeded(); importingModel = true },
            .init("Cut-out", "figure.stand") { placeIfNeeded(); makingCutout = true },
            .init("Example", "figure.stand.dress") { placeIfNeeded(); choosingExample = true },
            .init("Measure", "ruler") { restorer.measurer.active = true },
        ]
    }

    /// Editing works wherever you are: with no room found, the set is placed round where you stand first.
    private func placeIfNeeded() {
        guard restorer.status != .ready, !reference.photoOnly else { return }
        restorer.placeHere()
        showToast("Placed here: the set, models and notes now stand round you")
    }

    private func toggleGhost() {
        Haptics.tap()
        ghostShown.toggle()
    }

    private func toggleWipe() {
        Haptics.tap()
        wipe.toggle()
    }

    /// What the ••• button offers, under four headings (redesign item 7, Phil 2027-01-01), each in the old menu's order.
    private var moreItems: [MoreSheet.Item] {
        var first: [MoreSheet.Item] = []
        var here: [MoreSheet.Item] = []
        var view: [MoreSheet.Item] = []
        var takes: [MoreSheet.Item] = []
        var settings: [MoreSheet.Item] = []
        let hereName = "This reference", viewName = "View", takesName = "Takes", settingsName = "Settings and help"
        // Phil, 2026-11-19: first in the menu while testing.
        first.append(.init(look.on ? "Storyboard look: on" : "Storyboard look: off", "paintbrush.pointed") { look.set(!look.on) })
        let ready = restorer.status == .ready
        if reference.photoOnly {
            here.append(.init("Flip photo", "arrow.left.and.right.righttriangle.left.righttriangle.right", group: hereName) {
                photoPose.flipped.toggle()
                photoPose.save(reference.id)
            })
            if !photoPose.isStraight {
                here.append(.init("Put photo back", "arrow.uturn.backward", group: hereName) {
                    photoPose = PhotoPose()
                    photoPose.save(reference.id)
                })
            }
            here.append(.init("Edit photo", "wand.and.stars", group: hereName) {
                if let photo = restorer.startPhoto { editingPhoto = EditTarget(photo: photo, reference: reference) }
            })
            if ghostMask != nil {
                here.append(.init("Whole photo", "photo", group: hereName) {
                    GhostMask.remove(reference.id)
                    ghostMask = nil
                })
            }
        }
        if !others.isEmpty { here.append(.init("Add a layer", "square.3.layers.3d", group: hereName) { addingLayer = true }) }
        if !reference.photoOnly, !ready, !restorer.placedHere {
            // Not in the recorded room: work wherever this is (Restorer.placeHere). BACKDROP and WALK do it by themselves.
            here.append(.init("Place here", "mappin.and.ellipse", group: hereName) {
                restorer.placeHere()
                showToast("Placed here: the set, models and notes now stand round you")
            })
        }
        if !restorer.paused, Torch.shared.available {
            view.append(.init(Torch.shared.on ? "Torch off" : "Torch", "flashlight.on.fill", group: viewName) { Torch.shared.toggle() })
        }
        if !reference.photoOnly {
            view.append(.init(restorer.lockedKeyframe == nil ? "Hold view" : "Follow the camera", "lock", group: viewName) { restorer.toggleLock() })
        }
        if restorer.usesDepth, !restorer.paused {
            view.append(.init(restorer.showDifferences ? "Hide changes" : "Show changes", "square.2.layers.3d", group: viewName) { restorer.showDifferences.toggle() })
        }
        if ExploreView.offered { view.append(.init("Explore in 3D", "view.3d", group: viewName) { open(.explore(reference.id)) }) }
        if !reference.photoOnly { view.append(.init("Walk through", "figure.walk", group: viewName) { open(.walk(reference.id)) }) }
        view.append(.init("Frames", "rectangle.stack", group: viewName) { open(.review(reference.id)) })
        view.append(.init("Storyboard", "rectangle.split.3x1", group: viewName) { storyboarding = true })
        view.append(.init("Hide controls", "eye.slash", group: viewName) {
            Diagnostics.log("Clean view started")
            ScreenshotMode.shared.viewing = true
        })
        takes.append(.init("References", "photo.on.rectangle", group: takesName) { open(.gallery) })
        takes.append(.init("Take log", "list.number", group: takesName) { open(.takeLog(reference.id)) })
        takes.append(.init("Compare", "rectangle.split.2x1", group: takesName) { open(.compare(reference.id)) })
        takes.append(.init("PDF report", "square.and.arrow.up", group: takesName) { open(.pdf(reference.id)) })
        takes.append(.init("Edit slate", "pencil", group: takesName) { open(.slate(reference.id)) })
        takes.append(.init("Sync phones", "arrow.triangle.2.circlepath", group: takesName) { open(.sync) })
        settings.append(.init(leftHanded ? "Left hand: on" : "Left hand: off", "hand.raised", group: settingsName) { leftHanded.toggle() })
        settings.append(.init("Tips again", "lightbulb", group: settingsName) {
            HintStore.resetAll()
            showToast("Tips will show again")
        })
        settings.append(.init("Help", "questionmark.circle", group: settingsName) { open(.help) })
        return first + here + view + takes + settings
    }

    private var preview: some View {
        GeometryReader { geometry in
            ZStack {
                CameraView(session: restorer.session, content: restorer.sceneContent, onMake: { view in
                    restorer.placer.attachGestures(to: view)
                    restorer.measurer.attachGestures(to: view)
                    restorer.attachLookGestures(to: view)
                    LiveOccluder.attach(to: view, placer: restorer.placer) { [weak restorer] in
                        guard let restorer else { return true }
                        return restorer.backdropOn || restorer.look != .ghost
                    }
                    holder.view = view
                }, storyboardLook: true)
                .overlay(alignment: .top) {
                    // The picked model's tools take the edges while it is picked (the ring).
                    if !modelPicked {
                        StoryboardLookBar {
                            lookPanel = LookPanel.make(from: holder.view, scene: reference.scene, shot: reference.shot)
                        }
                        .padding(.top, 112)
                    }
                }
                .fullScreenCover(item: $lookPanel) { PanelEditor(panel: $0.panel, close: { lookPanel = nil }) }
                if ghostShown, !restorer.backdropOn {
                    if reference.photoOnly, let photo = restorer.startPhoto {
                        Image(uiImage: photo)
                            .resizable()
                            .mask { if let ghostMask { Image(uiImage: ghostMask).resizable() } else { Color.white } }
                            .aspectRatio(photo.size, contentMode: .fill)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .posed(photoPose)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                            .opacity(ghostOpacity)
                            .allowsHitTesting(false)
                    } else if restorer.show3D {
                        // Drawn at the ghost strength already, dots in the photos' colours, gone parts blue.
                        if let ghost = restorer.ghost3D {
                            Image(uiImage: ghost)
                                .resizable()
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .allowsHitTesting(false)
                        }
                    } else if let ghost = restorer.ghost, !restorer.planeShowing {
                        Image(uiImage: ghost)
                            .resizable()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .opacity(ghostOpacity)
                            .allowsHitTesting(false)
                    }
                }
                if ghostShown, !layers.isEmpty {
                    LayerPictures(layers: layers, pictures: layerPictures, size: geometry.size)
                }
                if !restorer.paused, section == .background, !measuring, reference.photoOnly {
                    // An imported photo: one finger sideways for strength, two fingers to move, pinch, twist; double tap resets.
                    PhotoAdjustLayer(
                        pose: $photoPose,
                        strength: Binding(get: { 1 - ghostOpacity }, set: { ghostOpacity = 1 - $0 }),
                        swiping: { active in
                            if active {
                                if !swipingStrength { withAnimation(.easeOut(duration: 0.15)) { swipingStrength = true } }
                            } else {
                                withAnimation(.easeOut(duration: 0.4).delay(0.8)) { swipingStrength = false }
                            }
                        },
                        changed: { photoPose.save(reference.id) })
                } else if !restorer.paused, section == .background, restorer.look == .ghost, !measuring, !(simpleTouch && !reference.models.isEmpty) {
                    // Swipe left or right anywhere for the ghost strength (not while measuring: drags draw lines).
                    Color.clear
                        .modifier(HorizontalSwipe(value: Binding(get: { 1 - ghostOpacity }, set: { ghostOpacity = 1 - $0 })) { active in
                            if active {
                                if !swipingStrength { withAnimation(.easeOut(duration: 0.15)) { swipingStrength = true } }
                            } else {
                                withAnimation(.easeOut(duration: 0.4).delay(0.8)) { swipingStrength = false }
                            }
                        })
                }
                if let differences = restorer.differences {
                    Image(uiImage: differences)
                        .resizable()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .allowsHitTesting(false)
                }
                if restorer.status == .ready, !restorer.show3D, !reference.photoOnly, !restorer.paused, !restorer.backdropOn {
                    AimOverlay(state: restorer.aim).hiddenInScreenshots()
                    EdgeGuideOverlay(state: restorer.edges).hiddenInScreenshots()
                }
                if restorer.paused {
                    HeldCompare(
                        held: restorer.held, plainReference: reference.photoOnly ? restorer.startPhoto : restorer.heldPhoto,
                        toNow: $toNow, wipe: wipe)
                }
                // Phil, 2026-11-21: film frames (4:3 … 2.39) over the live view; snapshots and screenshots are cropped to it.
                FilmFrameMatte()
                // On its side the EDIT tools stand down the left edge, so the word waits in the BACKGROUND section then.
                if !modelPicked, !restorer.paused, section == .background || simpleTouch || geometry.size.width < geometry.size.height {
                    FilmFrameWord(showToast: showToast)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .clearOfControls()
                        .hiddenInScreenshots()
                }
                // The picked model's tools take the right edge while it is picked (the ring).
                if !layers.isEmpty, !restorer.paused, !modelPicked {
                    HStack {
                        Spacer()
                        LayerChips(layers: $layers, references: others, thumbnails: thumbnails)
                            .padding(.trailing, 10)
                    }
                    .frame(maxHeight: .infinity)
                    // On its side the control column covers the right edge: keep the chips clear of it.
                    .clearOfControls()
                }
                VStack(spacing: 8) {
                    if restorer.status == .relocalizing, !reference.photoOnly, let photo = restorer.startPhoto, !restorer.paused {
                        findingHint(photo)
                    }
                    if let headline, !restorer.paused {
                        Banner(text: headline)
                    }
                    if let tip {
                        Banner(text: tip, fadesAfter: 8)
                            .transition(.opacity)
                    }
                    if section == .background || simpleTouch, !reference.photoOnly, !restorer.paused {
                        BackgroundRow(restorer: restorer)
                    }
                    Spacer()
                    if showSwipeHint, !restorer.paused, section == .background, restorer.look == .ghost, !measuring, ghostShown, !(simpleTouch && !reference.models.isEmpty) {
                        SwipeHint()
                            .transition(.opacity)
                    }
                    if !showSwipeHint, !swipingStrength, !restorer.paused, section == .background, restorer.look == .ghost, !measuring, ghostShown {
                        StrengthIndicator(value: 1 - ghostOpacity)
                    }
                    if restorer.paused {
                        ScrubCursor(value: toNow, start: "THEN", end: "NOW")
                    } else {
                        TorchDial()
                        MeasureHint(measurer: restorer.measurer)
                        MeasureBar(measurer: restorer.measurer)
                        if section == .edit || simpleTouch { ModelOverlay(placer: restorer.placer) }
                        if swipingStrength {
                            ScrubCursor(value: 1 - ghostOpacity, start: "THEN", end: "NOW")
                                .transition(.opacity)
                        }
                    }
                }
                .padding(8)
                .clearOfControls()
                .hiddenInScreenshots()
                if section == .edit || simpleTouch, !restorer.paused {
                    // Phil, 2026-11-20: the picked model's tools round the edges; the top keeps room for the banners.
                    ModelEdgeTools(placer: restorer.placer, measurer: restorer.measurer, uprightTop: 120, sidewaysTop: 40)
                        .padding(8)
                        .clearOfControls()
                        .hiddenInScreenshots()
                }
                if simpleTouch, !restorer.paused {
                    AddTool(placer: restorer.placer, measurer: restorer.measurer) { showingAdd = true }
                        .padding(.horizontal, 10)
                        .clearOfControls()
                        .hiddenInScreenshots()
                }
                if section == .edit, !simpleTouch, !restorer.paused {
                    EditTools(
                        placer: restorer.placer, measurer: restorer.measurer,
                        gallery: { placeIfNeeded(); choosingAsset = true },
                        model: { placeIfNeeded(); importingModel = true },
                        cutout: { placeIfNeeded(); makingCutout = true },
                        example: { placeIfNeeded(); choosingExample = true })
                        .padding(.horizontal, 10)
                        .clearOfControls()
                        .hiddenInScreenshots()
                }
                if !restorer.paused {
                    MeasureReticle(measurer: restorer.measurer).hiddenInScreenshots()
                }
            }
            .overlay {
                if let tagsValue {
                    SwipeTags(value: tagsValue)
                        .clearOfControls()
                        .hiddenInScreenshots()
                        .transition(.opacity)
                }
            }
            .overlay {
                // Green once all four edge guides are in.
                if restorer.matched && !restorer.paused {
                    Rectangle().strokeBorder(Color.green, lineWidth: 4).ignoresSafeArea().allowsHitTesting(false).hiddenInScreenshots()
                }
            }
            .onAppear {
                restorer.viewport = geometry.size
                restorer.orientation = Screen.orientation
                // Every reference loads half ghost, half live.
                ghostOpacity = 0.5
                restorer.setGhostOpacity(ghostOpacity)
                restorer.setGhostShown(ghostShown)
                restorer.simpleTouch = simpleTouch
                restorer.start()
                showSwipeHint = true
                Task {
                    try? await Task.sleep(for: .seconds(6))
                    withAnimation(.easeOut(duration: 0.5)) { showSwipeHint = false }
                }
            }
            .onChange(of: swipingStrength) { _, swiping in
                if swiping { withAnimation { showSwipeHint = false } }
            }
            .onChange(of: geometry.size) { _, size in
                restorer.viewport = size
                restorer.orientation = Screen.orientation
            }
            .onChange(of: ghostShown) { _, shown in restorer.setGhostShown(shown) }
            .onChange(of: simpleTouch) { _, on in
                restorer.simpleTouch = on
                if on { section = .background }
            }
            .onChange(of: section) { _, now in
                restorer.editing = now == .edit
                if now == .background {
                    restorer.measurer.active = false
                    restorer.placer.selectedModel = nil
                }
            }
            .onChange(of: ghostOpacity) { _, value in
                restorer.setGhostOpacity(value)
                if swipingStrength { showTags(1 - value) }
            }
            .onChange(of: toNow) { _, value in
                if restorer.paused { showTags(value) }
            }
        }
    }

    /// Shows the THEN and NOW tags, shaded by how far towards each the view is, until a second
    /// after the last change.
    private func showTags(_ value: Double) {
        if tagsValue == nil {
            withAnimation(.easeOut(duration: 0.15)) { tagsValue = value }
        } else {
            tagsValue = value
        }
        tagsTask?.cancel()
        tagsTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { tagsValue = nil }
        }
    }

    private func togglePause() {
        // The button and the window's tap watcher can both fire for one tap: act once.
        let now = Date()
        guard now.timeIntervalSince(lastPauseToggle.date) > 0.4 else { return }
        lastPauseToggle.date = now
        Diagnostics.log("Pause toggled: \(restorer.paused ? "resume" : "pause"), \(Screen.orientation.isLandscape ? "landscape" : "portrait"), status \(restorer.status)")
        if restorer.paused {
            restorer.resume()
        } else {
            toNow = 1
            restorer.pause()
        }
    }

    /// While the room is being found: the first reference photo, so the person starts there.
    /// Phil, 2026-11-20 (the ring): a small photo and a line or two in the top-left corner, not a panel over the picture.
    private func findingHint(_ photo: UIImage) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(uiImage: photo)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 64, maxHeight: 64)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            Text(restorer.slowToFind
                ? "Still looking. Stand where this was taken, same lights, move slowly side to side."
                : "Start where this was taken, pointing at the same spot.")
                .font(Theme.caption.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
                .shadow(color: .black.opacity(0.5), radius: 6)
                .lineLimit(3)
                .frame(maxWidth: 200, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .allowsHitTesting(false)
    }

    /// Only while there is no ghost to line up: loading, finding the room, a problem, or the 3D
    /// ghost's state. Lining up itself is shown by the edge guides alone.
    private var headline: String? {
        switch restorer.status {
        case .loading: return "Loading…"
        case .relocalizing: return "Point at the set and move slowly to find \(reference.slate.isEmpty ? "the reference" : reference.slate)"
        case .failed(let message): return message
        case .ready:
            guard restorer.show3D else { return nil }
            if restorer.cloudFailed { return "No 3D points in this reference. Send the feedback log from ? please" }
            if !restorer.cloudReady { return "Building the 3D ghost…" }
            if !restorer.usesDepth { return "3D ghost: line the props up with the dots" }
            return restorer.missingPoints > 0
                ? "Blue dots: something has gone from there"
                : "3D ghost: dots on the props as they were"
        }
    }

    private func newTake() -> Take {
        Take(number: reference.nextTakeNumber, logged: Date(), resetChecked: restorer.matched)
    }

    /// One tap logs the take; press and hold the button to add a note.
    private func logTake() {
        let take = newTake()
        reference.takes.append(take)
        save()
        Haptics.success()
        showToast("Logged \(reference.slate) take \(take.number)")
    }

    /// The button and the window's tap watcher can both fire for one tap (the button alone never gets it in
    /// landscape on some phones), so these act once per tap, and not while paused or still finding the room.
    /// What the Reset screen keeps an eye on: models, marks, pause, status.
    private func watching<V: View>(_ content: V) -> some View {
        content
            .onReceive(restorer.placer.$selectedModel) { modelPicked = $0 != nil }
            .onReceive(restorer.placer.$models.dropFirst()) { models in
                // A model still waiting for Place here is not in the room yet (saved once placed).
                reference.models = models.filter { !restorer.placer.waiting.contains($0.id) }
                save()
            }
            .onReceive(restorer.measurer.$active) { measuring = $0 }
            .onReceive(restorer.measurer.$revision.dropFirst()) { _ in
                if !restorer.measurer.measurements.isEmpty {
                    showTip("Tap Exact in the ruler bar to make sizes exact. Hold a line's end, then drag, to move it.", key: "tip.measure")
                }
                reference.measurements = restorer.measurer.measurements
                reference.notes = restorer.measurer.notes
                reference.removedMarks = restorer.measurer.removed
                save()
            }
            .onChange(of: reference.measurements) { _, _ in followSyncedMarks() }
            .onChange(of: reference.notes) { _, _ in followSyncedMarks() }
            .onChange(of: restorer.paused) { _, paused in
                if paused {
                    restorer.measurer.active = false
                    showTip("Paused. Swipe left or right to compare THEN and NOW. Tap the same button to carry on.", key: "tip.pause")
                }
            }
            .onChange(of: restorer.status) { _, status in
                if status == .ready, !reference.photoOnly {
                    showTip("Move or turn the phone until all four edge marks go green.", key: "tip.guides")
                }
            }
            .onChange(of: restorer.matched) { _, matched in
                if matched { Diagnostics.log("Edge guides all seated") }
            }
    }

    private func editingSheets<V: View>(_ content: V) -> some View {
        content
            .modifier(CaptureButtonAction { volumePressed() })
            .overlay { CleanViewControls { snapshotOnce() } }
            .sheet(isPresented: $addingLayer) {
                LayerPicker(references: others.filter { other in !layers.contains { $0.reference == other.id } }, thumbnails: thumbnails) { id in
                    layers.append(OverlayLayer(reference: id))
                    Diagnostics.log("Layer added (\(layers.count) now)")
                }
                .themed()
            }
            .onChange(of: layers) { _, now in
                OverlayLayer.save(now, for: reference.id)
                loadLayerPictures()
            }
            .fullScreenCover(item: $editingPhoto) { target in
                PhotoEditorSheet(target: target, onNewReference: added, onMaskChanged: { ghostMask = GhostMask.load(reference.id) })
            }
            .fullScreenCover(isPresented: $maskingGhost) {
                if let photo = restorer.startPhoto.flatMap(GhostMask.editable), let whole = CutoutMask.full(width: photo.cgImage?.width ?? 1, height: photo.cgImage?.height ?? 1) {
                    MaskBrushSheet(title: "Show only part", photo: photo, mask: GhostMask.fitted(ghostMask, to: photo) ?? whole, original: whole) { mask in
                        ghostMask = GhostMask.save(mask, reference: reference.id)
                    }
                }
            }
    }

    /// Without the controls a volume button takes a snapshot; with them it pauses and plays.
    private func volumePressed() {
        if ScreenshotMode.shared.viewing { snapshotOnce() } else { togglePause() }
    }

    private func snapshotOnce() {
        let now = Date()
        guard !restorer.paused, restorer.status == .ready, now.timeIntervalSince(lastShutter.date) > 0.6 else { return }
        lastShutter.date = now
        Diagnostics.log("Snapshot pressed (\(Screen.orientation.isLandscape ? "landscape" : "portrait"))")
        snapshot()
    }

    private func logTakeOnce() {
        let now = Date()
        guard !restorer.paused, now.timeIntervalSince(lastLog.date) > 0.6 else { return }
        lastLog.date = now
        logTake()
    }

    /// Saves the set as it looks now, labelled for the take it comes before, to compare later.
    private func snapshot() {
        let label = "Before take \(reference.nextTakeNumber)"
        let count = reference.snapshots.filter { $0.label.hasPrefix(label) }.count
        guard let shot = restorer.takeSnapshot(label: count == 0 ? label : "\(label) (\(count + 1))") else { return }
        reference.snapshots.append(shot)
        save()
        let camera = holder.view
        Task { @MainActor in
            if let image = await Screenshot.captureClean(camera: camera) { onPhoto(image) }
        }
        showToast("Snapshot saved. Compare it from the ••• menu.")
    }

    private func save() {
        try? ReferenceStore.save(reference)
    }

    /// A teammate's measurements or notes arrived by sync: show them.
    private func followSyncedMarks() {
        let measurer = restorer.measurer
        guard reference.measurements != measurer.measurements || reference.notes != measurer.notes else { return }
        measurer.load(measurements: reference.measurements, notes: reference.notes, removed: reference.removedMarks)
    }
}

/// After the shutter in Reference mode: a machine-vision style scanning display (red tint, scan
/// lines, a sweeping bar and readouts) while the room is mapped, then MAP SAVED.
struct ScanProgressOverlay: View {
    let progress: Double
    let saved: Bool
    let mapping: ARFrame.WorldMappingStatus
    let points: Int

    private var tint: Color { saved ? .green : .red }

    var body: some View {
        ZStack {
            tint.opacity(0.22)
            // Fine horizontal scan lines.
            Canvas { context, size in
                var y: CGFloat = 0
                while y < size.height {
                    context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.black.opacity(0.25)))
                    y += 4
                }
            }
            // A bright bar sweeping down the screen.
            TimelineView(.animation) { timeline in
                GeometryReader { geometry in
                    let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                    LinearGradient(colors: [tint.opacity(0), tint.opacity(0.6), tint.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 60)
                        .offset(y: geometry.size.height * phase - 30)
                }
            }
            .opacity(saved ? 0 : 1)
            brackets
            VStack(alignment: .leading, spacing: 3) {
                Text(saved ? "MAP SAVED" : "SCANNING ROOM").font(Theme.title3)
                Text("STATUS   \(statusText)")
                Text("POINTS   \(points)")
                Text("PROGRESS \(Int(progress * 100))%")
                ProgressView(value: progress)
                    .tint(saved ? .green : .white)
                    .frame(width: 180)
                    .animation(.easeOut(duration: 0.3), value: progress)
                if !saved {
                    Text("MOVE GENTLY SIDE TO SIDE").padding(.top, 4)
                }
            }
            .font(Theme.caption.weight(.bold))
            .foregroundStyle(.white)
            .shadow(color: tint, radius: 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.top, 70)
            .padding(.leading, 28)
        }
        .allowsHitTesting(false)
    }

    private var statusText: String {
        if saved { return "LOCKED" }
        switch mapping {
        case .mapped: return "MAPPED"
        case .extending: return "EXTENDING"
        case .limited: return "ACQUIRING"
        default: return "INITIALISING"
        }
    }

    /// Corner brackets around a target box in the middle of the screen.
    private var brackets: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height) * 0.55
            let rect = CGRect(x: (geometry.size.width - side) / 2, y: (geometry.size.height - side) / 2, width: side, height: side)
            Path { path in
                let arm: CGFloat = 26
                let corners: [(CGPoint, CGFloat, CGFloat)] = [
                    (CGPoint(x: rect.minX, y: rect.minY), 1, 1), (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
                    (CGPoint(x: rect.minX, y: rect.maxY), 1, -1), (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
                ]
                for (corner, dx, dy) in corners {
                    path.move(to: CGPoint(x: corner.x + arm * dx, y: corner.y))
                    path.addLine(to: corner)
                    path.addLine(to: CGPoint(x: corner.x, y: corner.y + arm * dy))
                }
            }
            .stroke(Color.white.opacity(0.9), lineWidth: 2)
        }
    }
}

// MARK: - Guidance graphic

/// When the reference is off screen, a yellow arrow at the edge points the way to turn.
struct AimOverlay: View {
    @ObservedObject var state: AimState

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            if let point = state.point, let offset = state.offset, !offset.isMatched {
                let inset: CGFloat = 50
                let shown = CGPoint(
                    x: min(max(point.x, inset), size.width - inset),
                    y: min(max(point.y, inset), size.height - inset))
                if shown != point {
                    Image(systemName: "arrowtriangle.up.fill")
                        .font(Theme.font(size: 54))
                        .foregroundStyle(Theme.accent)
                        .shadow(color: .black.opacity(0.7), radius: 2)
                        .rotationEffect(.radians(atan2(point.x - centre.x, centre.y - point.y)))
                        .position(shown)
                        .animation(.linear(duration: 0.1), value: shown)
                }
            }
        }
        .allowsHitTesting(false)
    }
}


/// Asks what to call a sub-group, or picks one that exists.
struct GroupNameSheet: View {
    let existing: [String]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("New group") {
                    TextField("Hair, Kitchen angle, Props…", text: $name)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .onSubmit(finish)
                }
                if !existing.isEmpty {
                    Section("Add to a group") {
                        ForEach(existing, id: \.self) { group in
                            Button(group) {
                                onPick(group)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Group", action: finish).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func finish() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        onPick(trimmed)
        dismiss()
    }
}


/// A gentle "tap me": the view grows a little and jiggles every second or so, with a yellow ring.
/// With Reduce Motion on it only grows and glows, without the jiggle.
struct LoadNudge: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active {
            content
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.accent, lineWidth: 3))
                .shadow(color: Theme.accent.opacity(0.8), radius: 8)
                .phaseAnimator(reduceMotion ? [0] : [0, -9, 9, -7, 7, 0, 0], content: { view, angle in
                    view.rotationEffect(.degrees(Double(angle))).scaleEffect(1.25)
                }, animation: { angle in
                    angle == 0 ? .easeOut(duration: 0.7) : .easeInOut(duration: 0.08)
                })
        } else {
            content
        }
    }
}


/// Search only where it is wanted: added or left off without changing the screen around it.
struct SearchWhen: ViewModifier {
    let on: Bool
    @Binding var text: String

    func body(content: Content) -> some View {
        if on {
            content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search: watch, sofa, a word…")
        } else {
            content
        }
    }
}

/// The ••• choices of the reset screen as a sheet of buttons, in columns that fit without scrolling
/// on its side (Phil, 2026-11-11: the menu did nothing in landscape).
struct MoreSheet: View {
    struct Item: Identifiable {
        let id = UUID()
        let title: String
        let icon: String
        var enabled = true
        /// The heading it stands under (redesign item 7); items with none stand in one block as before.
        var group = ""
        let action: () -> Void
        init(_ title: String, _ icon: String, enabled: Bool = true, group: String = "", action: @escaping () -> Void) {
            self.title = title
            self.icon = icon
            self.enabled = enabled
            self.group = group
            self.action = action
        }
    }

    let items: [Item]
    @Environment(\.dismiss) private var dismiss

    struct MenuGroup: Identifiable {
        let name: String
        let items: [Item]
        var id: String { name }
    }

    /// The headings in the order they first come, each with its items.
    private var groups: [MenuGroup] {
        var order: [String] = []
        var byName: [String: [Item]] = [:]
        for item in items {
            if byName[item.group] == nil { order.append(item.group) }
            byName[item.group, default: []].append(item)
        }
        return order.map { MenuGroup(name: $0, items: byName[$0] ?? []) }
    }

    private var grouped: Bool { items.contains { !$0.group.isEmpty } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(groups) { group in
                    if !group.name.isEmpty {
                        Text(group.name)
                            .font(Theme.subheadline.weight(.bold))
                            .foregroundStyle(Theme.fog)
                            .padding(.horizontal, 2)
                            .padding(.top, 8)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 6)], spacing: 6) {
                        ForEach(group.items) { item in tile(item) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        // Grouped, it opens tall so every item shows without scrolling (Phil, 2026-11-08: menus short enough not to scroll).
        .presentationDetents(grouped ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        .background(Theme.night.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func tile(_ item: Item) -> some View {
        Button {
            dismiss()
            // Let this sheet close before the next one opens.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { item.action() }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon)
                    .frame(width: 24)
                    .foregroundStyle(item.enabled ? Theme.accent : Theme.accent.opacity(0.35))
                Text(item.title).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .font(Theme.callout.weight(.semibold))
            .padding(.horizontal, 11)
            .frame(minHeight: 42)
            .background(Theme.nightRaised, in: RoundedRectangle(cornerRadius: 11))
            .foregroundStyle(item.enabled ? Color.white : Color.white.opacity(0.35))
        }
        .disabled(!item.enabled)
    }
}
