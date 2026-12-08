import SwiftUI

/// Test day (Phil, 2026-12-02, improvement plan stage 1: prove what exists). One list of every feature built but not yet
/// tried on a phone: what to do, what should happen, a Works or Problem tick and a short note. Using a feature ticks
/// "Tried" by itself (from its log line), and the ticks and notes go at the top of the feedback log.
struct TestItem: Identifiable {
    let id: String
    let title: String
    /// The build it came in, where known.
    let build: Int?
    let steps: String
    let expect: String
    /// Log lines that start with one of these mean the feature was used.
    let logStarts: [String]

    /// Newest first.
    static let all: [TestItem] = [
        TestItem(id: "stitch", title: "Stitch photos into one", build: 1434,
                 steps: "Take 3 to 5 photos turning on the spot, each overlapping the last by about a third. Open the references, tap the arrow at the top, choose Stitch photos into one and pick them.",
                 expect: "One wide photo comes in with no visible joins or steps. Any photo that doesn't overlap comes in on its own.",
                 logStarts: ["Stitch photos:"]),
        TestItem(id: "placeHere", title: "Place here for new models", build: 1435,
                 steps: "Tap 3D models, then People, and add the chair or a person. Aim the phone where it should stand and tap Place here.",
                 expect: "Nothing lands by itself: the Place here button grows into the middle of the screen and back. After the tap the model stands on the floor where you aimed, a little below the middle of the screen.",
                 logStarts: ["Place here:"]),
        TestItem(id: "taps", title: "One tap, one control", build: 1431,
                 steps: "Turn the phone on its side. Tap LiDAR, then Torch, in the top row, a few times each.",
                 expect: "Each tap changes only the control you touched.",
                 logStarts: []),
        TestItem(id: "torchHint", title: "Low light hint", build: 1431,
                 steps: "Place a model, keep the torch off, and stand in a dim room for a few seconds.",
                 expect: "The torch button glows and pulses with \"Low light: torch\" and one buzz. It stays quiet for 90 seconds after.",
                 logStarts: ["Torch hint:"]),
        TestItem(id: "pin", title: "Pin keeps the size", build: 1431,
                 steps: "Pick a model and tap Pin. Step sideways keeping it in view, then drag it back onto its spot.",
                 expect: "It looks the same size while you drag, then says pinned and stays put as you walk round.",
                 logStarts: ["Pin:"]),
        TestItem(id: "cutouts", title: "Object scan without the room", build: 1431,
                 steps: "Tap 3D models, then Scan. Choose Object, walk slowly all the way round a prop, stop and build.",
                 expect: "No crash. The model comes out real size and the right way up, without the floor and room round it.",
                 logStarts: ["Scan: Cut-outs:"]),
        TestItem(id: "softEdge", title: "Soft edge on scans", build: 1427,
                 steps: "Place a scan, pick it and tap Hard edge in its tools to step to Soft edge and Softer edge.",
                 expect: "The cut edges of the scan fade into the room instead of a hard rim.",
                 logStarts: ["Soft edge:"]),
        TestItem(id: "filmFrame", title: "Film frame", build: 1412,
                 steps: "Tap FRAME at the top to step through the shapes. Hold it for the list. Take a snapshot.",
                 expect: "Dark bars show the frame, and the snapshot is cropped to it (or whole, with Guide lines only).",
                 logStarts: ["Film frame"]),
        TestItem(id: "modelLight", title: "Each model's own light", build: 1412,
                 steps: "Pick a model and tap Light. Change its light, then tap Normal.",
                 expect: "Only that model changes. The other models keep their light. Normal puts it back.",
                 logStarts: ["Model light:"]),
        TestItem(id: "headScan", title: "Head scan", build: 1406,
                 steps: "Tap 3D models, then Scan, and choose Head. Try your own face, then someone else walking round them.",
                 expect: "A head shows in 3D models with the face, eyes and colours right.",
                 logStarts: ["Head scan:"]),
        TestItem(id: "headSwap", title: "Put a head on a body", build: 1406,
                 steps: "In 3D models, tap ••• on a head and choose Put on a body. Pick a mannequin or a character.",
                 expect: "The body stands in the room wearing that head, the right size and facing forward.",
                 logStarts: ["Head swap:"]),
        TestItem(id: "posablePerson", title: "Make a posable person", build: 1384,
                 steps: "Scan a person standing with arms a little out. In 3D models, tap ••• on the scan and choose Make a posable person.",
                 expect: "The costume stays as scanned. The pose dots bend the arms and legs naturally.",
                 logStarts: ["Scan person saved:"]),
        TestItem(id: "poseFromPhoto", title: "Copy pose from a photo", build: 1407,
                 steps: "Pick a person or character, tap Copy pose, then From a photo, and pick a photo of a whole person.",
                 expect: "The person or character takes the same pose.",
                 logStarts: ["Pose from photo:"]),
        TestItem(id: "groupUndo", title: "Move several, then Undo", build: 1405,
                 steps: "Pick a model, tap Select more and tap two others. Drag them, then tap Undo.",
                 expect: "All three move together, and Undo puts them back.",
                 logStarts: ["Select more:", "Model undo"]),
        TestItem(id: "trim", title: "Trim a scan", build: 1312,
                 steps: "In 3D models, tap ••• on a scan and choose Trim. Loop round a bit to erase, Undo once, then Save.",
                 expect: "Only the erased bits go. An untrimmed copy is kept.",
                 logStarts: ["Trim saved:"]),
        TestItem(id: "simpleTouch", title: "Simple touch mode", build: nil,
                 steps: "Turn on Simple touch mode below. On the Reset screen, touch a model to move it and empty space to move the view.",
                 expect: "Your call: keep it as the normal way of touching, or remove it. Say which in the note.",
                 logStarts: ["Simple touch:"]),
    ]

    /// The item a log line shows was used, if any.
    static func used(by line: String) -> TestItem? {
        all.first { item in item.logStarts.contains { line.hasPrefix($0) } }
    }
}

enum TestVerdict: String, Codable {
    case works, problem
}

struct TestEntry: Codable, Equatable {
    var verdict: TestVerdict?
    var note = ""
    var tried: Date?
}

/// The ticks, notes and tried dates, kept on the phone.
@MainActor
final class TestDayStore: ObservableObject {
    static let shared = TestDayStore()
    private static let key = "testDay.v1"

    @Published private(set) var entries: [String: TestEntry]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
            let saved = try? JSONDecoder().decode([String: TestEntry].self, from: data) {
            entries = saved
        } else {
            entries = [:]
        }
    }

    func entry(_ id: String) -> TestEntry { entries[id] ?? TestEntry() }

    /// Tapping the verdict already chosen clears it.
    func set(_ verdict: TestVerdict, for item: TestItem) {
        var entry = entry(item.id)
        entry.verdict = entry.verdict == verdict ? nil : verdict
        entries[item.id] = entry
        save()
        Diagnostics.log("Test day: \(item.title): \(entry.verdict?.rawValue ?? "cleared")")
    }

    func setNote(_ note: String, for item: TestItem) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var entry = entry(item.id)
        guard entry.note != trimmed else { return }
        entry.note = trimmed
        entries[item.id] = entry
        save()
        if !trimmed.isEmpty { Diagnostics.log("Test day: \(item.title) note: \(trimmed)") }
    }

    func markTried(_ id: String) {
        var entry = entry(id)
        // Some features log many lines in a row: one save a minute is plenty.
        if let tried = entry.tried, Date().timeIntervalSince(tried) < 60 { return }
        entry.tried = Date()
        entries[id] = entry
        save()
    }

    var checkedCount: Int { TestItem.all.filter { entry($0.id).verdict != nil }.count }

    /// Put at the top of the feedback log.
    func summary() -> String {
        var lines = ["Test day: \(checkedCount) of \(TestItem.all.count) checked"]
        for item in TestItem.all {
            let entry = entry(item.id)
            let verdict = entry.verdict.map { $0 == .works ? "WORKS" : "PROBLEM" } ?? "not checked"
            var line = "- \(item.title)\(item.build.map { " (\($0))" } ?? ""): \(verdict)"
            if let tried = entry.tried { line += ", tried \(Self.day.string(from: tried))" }
            if !entry.note.isEmpty { line += ". Note: \(entry.note)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM HH:mm"
        return formatter
    }()

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

struct TestDayView: View {
    @ObservedObject private var store = TestDayStore.shared
    @AppStorage("simpleTouch") private var simpleTouch = false

    var body: some View {
        List {
            Section {
                Text("Try each one, then tap Works or Problem. Add a note for anything odd. When done, send the feedback log: your ticks and notes go at its top.")
                    .font(Theme.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(TestItem.all) { item in
                Section {
                    TestItemRow(item: item, store: store)
                    if item.id == "simpleTouch" {
                        Toggle("Simple touch mode", isOn: $simpleTouch)
                            .onChange(of: simpleTouch) { _, on in Diagnostics.log("Simple touch: \(on ? "on" : "off")") }
                    }
                }
            }
        }
        .navigationTitle("Test day")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct TestItemRow: View {
    let item: TestItem
    @ObservedObject var store: TestDayStore
    @State private var note = ""
    @FocusState private var typing: Bool

    var body: some View {
        let entry = store.entry(item.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title).font(Theme.headline)
                Spacer(minLength: 8)
                if entry.tried != nil {
                    Text("Tried").font(Theme.caption).foregroundStyle(Theme.accent)
                }
            }
            Text("Do: " + item.steps).font(Theme.footnote)
            Text("Should: " + item.expect).font(Theme.footnote).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                verdictButton("Works", .works, entry)
                verdictButton("Problem", .problem, entry)
            }
            TextField("Note (optional)", text: $note, axis: .vertical)
                .font(Theme.footnote)
                .lineLimit(1...4)
                .focused($typing)
                .submitLabel(.done)
                .onSubmit { store.setNote(note, for: item) }
                .onChange(of: typing) { _, now in if !now { store.setNote(note, for: item) } }
            if let build = item.build {
                Text("Build \(build)").font(Theme.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .onAppear { note = entry.note }
        .onDisappear { store.setNote(note, for: item) }
    }

    private func verdictButton(_ word: String, _ verdict: TestVerdict, _ entry: TestEntry) -> some View {
        let chosen = entry.verdict == verdict
        return Button {
            Haptics.tap()
            store.set(verdict, for: item)
        } label: {
            Text(chosen ? word + " ✓" : word)
                .font(Theme.footnote.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 96, minHeight: 36)
                .foregroundStyle(chosen ? Color.black : Color.white)
                .background(chosen ? (verdict == .works ? Theme.accent : Theme.active) : Color.white.opacity(0.12),
                            in: Capsule())
        }
        .buttonStyle(.borderless)
    }
}
