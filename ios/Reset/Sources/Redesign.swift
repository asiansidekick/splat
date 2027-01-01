import SwiftUI

// The redesign Phil approved on 2027-01-01 (mockups in reset-ui/redesign-*.png): the slate is the one bold thing,
// everything else quiet and named in plain words.

extension Reference {
    /// At least one logged take of this reference is circled (a good take).
    var hasCircledTake: Bool { takes.contains { $0.circled } }
    /// Whether the slate can be shown as Scene / Shot / Take numbers (old letter-only setups read "12B" instead).
    var slateHasNumbers: Bool { setup.first?.isNumber == true }
}

/// Scene, Shot and Take as big numbers with their words above them (redesign item 1).
struct SlateNumbers: View {
    let scene: String
    var shot = ""
    let take: String
    /// Draws a mint circle round the take number, as on a camera report.
    var circled = false
    /// The take number in mint, just after it moved on.
    var fresh = false
    var numberSize: CGFloat = 27
    var wordSize: CGFloat = 11

    var body: some View {
        HStack(alignment: .top, spacing: numberSize * 0.5) {
            if !scene.isEmpty { column("Scene", scene, circled: false, fresh: false) }
            if !shot.isEmpty { column("Shot", shot, circled: false, fresh: false) }
            column("Take", take, circled: circled, fresh: fresh)
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func column(_ word: String, _ value: String, circled: Bool, fresh: Bool) -> some View {
        VStack(alignment: .leading, spacing: -numberSize * 0.14) {
            Text(word)
                .font(Theme.font(size: wordSize, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))
            Text(value)
                .font(Theme.font(size: numberSize, weight: .heavy).monospacedDigit())
                .foregroundStyle(fresh ? Theme.accent : Color.white)
                .overlay {
                    if circled {
                        Ellipse()
                            .stroke(Theme.accent, lineWidth: max(2, numberSize * 0.06))
                            .rotationEffect(.degrees(-8))
                            .padding(.horizontal, -numberSize * 0.26)
                            .padding(.vertical, -numberSize * 0.08)
                    }
                }
        }
    }
}

/// The next slate at the top left of the capture screen: tap to edit it (redesign item 1).
struct SlateCard: View {
    let scene: String
    let shot: String
    let take: String
    var fresh = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SlateNumbers(scene: scene, shot: shot, take: take, fresh: fresh)
                .softShadow()
                .padding(.leading, 10)
                .padding(.trailing, 12)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.night.opacity(0.38)))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Next slate, scene \(scene)\(shot.isEmpty ? "" : ", shot \(shot)"), take \(take). Edit")
    }
}

/// An icon with its word: under it in the right-edge column (phone upright), beside it in the top bar (on its side).
struct ToolLabel: View {
    let title: String
    let systemImage: String
    var vertical = true
    /// Switched on: Camera yellow, like the other "on" things.
    var on = false

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 5))
        layout {
            Image(systemName: systemImage).font(Theme.title3)
            if !title.isEmpty {
                Text(title)
                    .font(Theme.font(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundStyle(on ? Theme.active : Color.white)
        .softShadow()
        .frame(minWidth: vertical ? 58 : 28, minHeight: vertical ? 40 : 28)
        .contentShape(Rectangle())
    }
}

/// A tool button named in plain words (redesign item 2).
struct EdgeTool: View {
    let title: String
    let systemImage: String
    var vertical = true
    var on = false
    /// The name the window's tap watcher knows it by (kept from the old top-bar icons).
    var tapName: String? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button { TapGate.run(tapName ?? title, action) } label: {
            ToolLabel(title: title, systemImage: systemImage, vertical: vertical, on: on)
        }
        .caughtTap(tapName ?? title, enabled: enabled, perform: action)
        .accessibilityLabel(title)
    }
}

/// What follows a shutter on the capture screen, together in one row by the Reference thumbnail (redesign item 6):
/// Use as overlay, Edit, Sketch and Share. Each shows only while it applies, then the row fades.
struct AfterShutterRow: View {
    var useAsOverlay: (() -> Void)?
    var edit: (() -> Void)?
    var sketch: (() -> Void)?
    var share: (() -> Void)?

    var body: some View {
        // Never cut short (Phil, 2026-11-10): on a narrow screen the row breaks after Use as overlay instead.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                first
                rest
            }
            VStack(alignment: .leading, spacing: 6) {
                first
                HStack(spacing: 6) { rest }
            }
        }
    }

    @ViewBuilder private var first: some View {
        if let useAsOverlay {
            word("Use as overlay", icon: "square.on.square", mint: true, tapName: "Use as overlay", useAsOverlay)
        }
    }

    @ViewBuilder private var rest: some View {
        if let edit { word("Edit", icon: nil, mint: false, tapName: "Edit last photo", edit) }
        if let sketch { word("Sketch", icon: nil, mint: false, tapName: "Sketch last photo", sketch) }
        if let share { word("Share", icon: nil, mint: false, tapName: "Share last photo", share) }
    }

    private func word(_ title: String, icon: String?, mint: Bool, tapName: String, _ run: @escaping () -> Void) -> some View {
        Button { TapGate.run(tapName, run) } label: {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon) }
                Text(title)
            }
            .font(Theme.font(size: 17, weight: .bold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 13)
            .frame(minHeight: 40)
            .foregroundStyle(mint ? Theme.onAccent : Color.white)
            .background {
                if mint { Capsule().fill(Theme.accent) } else { GlassCapsule() }
            }
        }
        .buttonStyle(PressScale())
        .caughtTap(tapName, perform: run)
    }
}
