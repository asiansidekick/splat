import ARKit
import AVFoundation
import SwiftUI

/// The phone's torch, usable while the AR camera runs (Phil, 2026-10-30). The LiDAR uses its own
/// infrared light, so the torch doesn't upset the depth; it does change how the set looks, so the
/// level is saved with each reference and turned back on when checking it.
@MainActor
final class Torch: ObservableObject {
    static let shared = Torch()

    @Published private(set) var on = false
    /// 0.05 to 1, as the dial sets it; remembered between launches.
    @Published private(set) var level: Float = UserDefaults.standard.object(forKey: "torchLevel") as? Float ?? 0.6
    /// Shown while the brightness is being set, then tucked away.
    @Published private(set) var dialShown = false
    /// Phil, 2026-11-28: placed scans drift in low light unless the torch is on. When that happens the torch button
    /// glows, pulsing slowly for a moment, with a short hint pointing at it and a buzz.
    @Published private(set) var hinting = false
    private var hintTask: Task<Void, Never>?
    private var lastHint: Date?
    private var hideTask: Task<Void, Never>?

    private init() {
        // iOS puts the torch out when the app goes to the background.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Torch.shared.on = false }
        }
    }

    /// After the AR camera (re)starts, which puts the torch out.
    func applySoon() {
        Task {
            try? await Task.sleep(for: .seconds(0.6))
            apply()
        }
    }

    /// The camera ARKit is using (iOS 16 and later), which owns the torch.
    private var device: AVCaptureDevice? {
        ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    var available: Bool { device?.hasTorch == true }

    /// The level to save with a reference: nil when the torch is off.
    var savedLevel: Float? { on ? level : nil }

    func toggle() {
        endHint()
        set(on: !on)
        if on { showDial() }
    }

    func set(on: Bool, level: Float? = nil) {
        if let level { setLevel(level, apply: false) }
        self.on = on
        apply()
    }

    func setLevel(_ value: Float, apply now: Bool = true) {
        level = min(max(value, 0.05), 1)
        UserDefaults.standard.set(level, forKey: "torchLevel")
        if now && on { apply() }
        if now { showDial() }
    }

    func showDial() {
        dialShown = true
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { dialShown = false }
        }
    }

    /// Sets the torch on the camera. Running the AR session again turns the torch off, so the
    /// screens call this again once the camera is going.
    func apply() {
        guard let device, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if on {
                try device.setTorchModeOn(level: min(level, AVCaptureDevice.maxAvailableTorchLevel))
            } else if device.torchMode != .off {
                device.torchMode = .off
            }
        } catch {
            Diagnostics.log("Torch failed: \(error.localizedDescription)")
        }
    }

    /// Points at the torch for a few seconds (not again for a minute and a half, and never while it is on).
    func hint() {
        guard available, !on, !hinting, TorchHintRule.mayHint(last: lastHint, now: Date()) else { return }
        lastHint = Date()
        Diagnostics.log("Torch hint: low light while models are placed")
        Haptics.warning()
        hinting = true
        hintTask?.cancel()
        hintTask = Task {
            try? await Task.sleep(for: .seconds(TorchHintRule.shownFor))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) { hinting = false }
        }
    }

    private func endHint() {
        hintTask?.cancel()
        hinting = false
    }

    /// Off when leaving the camera, without forgetting the level.
    func switchOff() {
        guard on else { return }
        on = false
        apply()
    }
}

/// The top-bar torch: tap for on and off; press and hold for the brightness dial.
struct TorchButton: View {
    @ObservedObject var torch = Torch.shared
    /// Shown only while the torch is lit (Reset keeps the switch itself in the ••• menu).
    var onlyWhenOn = false
    /// The word beside or under the torch (nil: the icon alone, as in Reset's other screens).
    var word: String? = nil
    /// The word under the icon (right-edge column) rather than beside it (top bar).
    var vertical = true

    @State private var pulse = false

    var body: some View {
        if torch.available, torch.on || !onlyWhenOn {
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 5))
            layout {
                glyph
                // Redesign item 2 (Phil, 2027-01-01): named in plain words on the capture screen.
                if let word {
                    Text(word)
                        .font(Theme.font(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(torch.on ? Theme.accent : Color.white)
                        .softShadow()
                }
            }
                .overlay(alignment: word == nil ? .top : .trailing) {
                    if torch.hinting {
                        if word == nil {
                            VStack(spacing: 1) {
                                Image(systemName: "arrow.up")
                                Text("Low light: torch")
                            }
                            .font(Theme.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.7), radius: 3)
                            .fixedSize()
                            .offset(y: 34)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                        } else {
                            // In the right-edge column the hint stands to the left, pointing at the torch.
                            HStack(spacing: 3) {
                                Text("Low light: torch")
                                Image(systemName: "arrow.right")
                            }
                            .font(Theme.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .softShadow()
                            .fixedSize()
                            .offset(x: vertical ? -66 : 0, y: vertical ? 0 : 34)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                        }
                    }
                }
                .frame(minWidth: word != nil && vertical ? 58 : 28, minHeight: 28)
                .contentShape(Rectangle())
                .onTapGesture { TapGate.run("Torch") { tap() } }
                .onLongPressGesture { TapGate.run("hold Torch") { hold() } }
                .caughtTap("Torch", hold: { hold() }) { tap() }
                .holdHint("torchDial", "Hold: brightness", delay: 3)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(torch.on ? "Torch off" : "Torch on")
        }
    }

    private var glyph: some View {
        Image(systemName: torch.on ? "flashlight.on.fill" : "flashlight.off.fill")
            .font(Theme.title3)
            .foregroundStyle(torch.on || torch.hinting ? Theme.accent : Color.white)
            // The hint: a slow glow, breathing about once a second and a half.
            .shadow(color: Theme.accent.opacity(torch.hinting ? (pulse ? 0.95 : 0.25) : 0), radius: torch.hinting ? (pulse ? 12 : 4) : 0)
            .shadow(color: .black.opacity(word == nil || torch.hinting ? 0 : 0.7), radius: 3)
            .scaleEffect(torch.hinting && pulse ? 1.22 : 1)
            .animation(torch.hinting ? .easeInOut(duration: 0.75).repeatForever(autoreverses: true) : .easeOut(duration: 0.3), value: pulse)
            .onChange(of: torch.hinting) { _, now in pulse = now }
    }

    private func tap() {
        Haptics.tap()
        torch.toggle()
    }

    private func hold() {
        Haptics.tap()
        if !torch.on { torch.set(on: true) }
        torch.showDial()
    }
}

/// A scroll wheel for the torch's brightness, like the Camera app's zoom dial: drag the ticks
/// left or right. Shows while the torch is being set and tucks away after a moment.
struct TorchDial: View {
    @ObservedObject var torch = Torch.shared
    @State private var startLevel: Float?
    private let width: CGFloat = 240
    /// A full drag across the dial goes from dim to full.
    private let span: CGFloat = 240

    var body: some View {
        if torch.dialShown && torch.on {
            VStack(spacing: 4) {
                Text("Torch \(Int((torch.level * 100).rounded()))%")
                    .font(Theme.caption.bold().monospacedDigit())
                    .foregroundStyle(Theme.accent)
                ZStack {
                    // Ticks slide with the level; the yellow mark in the middle stays put.
                    HStack(spacing: 8) {
                        ForEach(0..<61) { i in
                            Rectangle()
                                .fill(Color.white.opacity(i % 5 == 0 ? 0.9 : 0.45))
                                .frame(width: 1.5, height: i % 5 == 0 ? 16 : 9)
                        }
                    }
                    .offset(x: CGFloat(0.5 - torch.level) * span)
                    .frame(width: width, height: 30)
                    .clipped()
                    Rectangle().fill(Theme.accent).frame(width: 3, height: 24)
                }
                .frame(width: width, height: 30)
                .background(Color.black.opacity(0.45), in: Capsule())
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let start = startLevel ?? torch.level
                            startLevel = start
                            // Dragging the ticks left brings the brighter end to the middle.
                            torch.setLevel(start - Float(drag.translation.width / span))
                        }
                        .onEnded { _ in startLevel = nil })
            }
            .transition(.opacity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Torch brightness")
            .accessibilityValue("\(Int((torch.level * 100).rounded())) percent")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: torch.setLevel(torch.level + 0.1)
                case .decrement: torch.setLevel(torch.level - 0.1)
                @unknown default: break
                }
            }
        }
    }
}

/// When the torch hint may show: low light (ARKit's light reading under 250, about a quarter of a lit room) with
/// models placed and the picture tracking badly, or very dark, for a couple of seconds.
enum TorchHintRule {
    static let shownFor: Double = 4
    static let again: TimeInterval = 90
    static let holdFor: TimeInterval = 2

    static func mayHint(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= again
    }

    /// One look at the camera: is this a moment when placed models drift for want of light?
    static func lowLight(ambient: Double, trackingLimited: Bool) -> Bool {
        ambient < 120 || (ambient < 250 && trackingLimited)
    }
}
