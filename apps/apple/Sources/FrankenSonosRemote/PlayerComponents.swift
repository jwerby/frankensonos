#if os(macOS) || os(iOS)
import SwiftUI
import FrankenSonosKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum RemoteStyle {
    static var accent: Color {
        adaptive(light: (0.192, 0.337, 0.129), dark: (0.824, 0.937, 0.604))
    }
    static var accentInk: Color {
        adaptive(light: (1, 0.996, 0.973), dark: (0.09, 0.137, 0.047))
    }
    static var background: Color {
        adaptive(light: (0.957, 0.953, 0.925), dark: (0.067, 0.082, 0.063))
    }
    static var surface: Color {
        adaptive(light: (1, 0.996, 0.973), dark: (0.106, 0.129, 0.102))
    }
    private static func adaptive(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        #if os(iOS)
        Color(uiColor: UIColor { traits in
            let color = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(color.0), green: CGFloat(color.1), blue: CGFloat(color.2), alpha: 1)
        })
        #else
        Color(nsColor: NSColor(name: nil) { appearance in
            let color = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(color.0), green: CGFloat(color.1), blue: CGFloat(color.2), alpha: 1)
        })
        #endif
    }
}

extension View {
    @MainActor func remoteCard() -> some View {
        padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RemoteStyle.surface, in: RoundedRectangle(cornerRadius: 22))
    }
}

@MainActor struct PlayerArtwork: View {
    let url: URL?
    var cornerRadius: CGFloat = 24
    var isPlaying: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CachedArtworkImage(url: url) {
            ZStack {
                LinearGradient(colors: [Color(red: 0.13, green: 0.18, blue: 0.11),
                                        Color(red: 0.32, green: 0.40, blue: 0.23)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                GeometryReader { proxy in
                    Image(systemName: "music.note")
                        .font(.system(size: proxy.size.width * 0.28, weight: .light))
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .scaleEffect(isPlaying || reduceMotion ? 1.0 : 0.94)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isPlaying)
        .accessibilityHidden(true)
    }
}

@MainActor struct PlayerTimeline: View {
    let timeline: PlaybackTimeline
    let enabled: Bool
    let submit: (UInt32) -> Void
    @State private var draft: Double?
    @State private var isDragging = false

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let position = timeline.position(at: context.date) ?? 0
            let maximum = max(Double(timeline.duration ?? 0) - 1, 1)
            let canSeek = enabled && timeline.canSeek && (timeline.duration ?? 0) > 1
            VStack(alignment: .leading, spacing: 5) {
                Slider(
                    value: Binding(
                        get: { min(draft ?? position, maximum) },
                        set: { draft = $0 }
                    ),
                    in: 0...maximum,
                    step: 1,
                    onEditingChanged: { editing in
                        isDragging = editing
                        if !editing, let chosen = draft {
                            draft = nil
                            if canSeek, let target = timeline.seekPosition(seconds: chosen) {
                                submit(target)
                            }
                        }
                    }
                )
                .disabled(!canSeek)
                .accessibilityLabel("Playback position")
                .accessibilityValue(PlaybackTimeline.format(draft ?? position))
                .accessibilityHint("Scrub to jump to another position.")
                HStack {
                    Text(draft.map(PlaybackTimeline.format) ?? timeline.elapsedLabel(at: context.date))
                    Spacer()
                    if let duration = timeline.duration, duration > 0 {
                        Text(PlaybackTimeline.format(Double(duration)))
                    } else {
                        Text("Duration unavailable")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor struct RoomLevelControl: View {
    let title: String
    let level: Int
    let enabled: Bool
    let submit: (Int) -> Void
    let stepAction: ((Int) -> Void)?
    let fade: ((Int, UInt32) -> Void)?
    @State private var fadeSeconds: UInt32 = 5
    @State private var fadeTarget: Double
    @State private var value: Double
    @State private var isDragging = false

    init(
        title: String,
        level: Int,
        enabled: Bool,
        stepAction: ((Int) -> Void)? = nil,
        fade: ((Int, UInt32) -> Void)? = nil,
        submit: @escaping (Int) -> Void
    ) {
        self.stepAction = stepAction
        self.fade = fade
        self.title = title; self.level = level; self.enabled = enabled; self.submit = submit
        _value = State(initialValue: Double(level))
        _fadeTarget = State(initialValue: Double(level))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                Text("\(Int(value))%").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let stepAction {
                    Button {
                        triggerStep(-5, action: stepAction)
                    } label: {
                        Image(systemName: "speaker.minus.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(!enabled || level == 0)
                    .accessibilityLabel("Lower \(title) volume by five points")
                } else {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                }
                Slider(value: $value, in: 0...100, step: 1, onEditingChanged: { editing in
                    isDragging = editing
                    if !editing {
                        let target = Int(value)
                        if target != level {
                            submit(target)
                        }
                    }
                })
                    .disabled(!enabled)
                    .accessibilityLabel("\(title) volume")
                    .accessibilityValue("\(Int(value)) percent")
                if let stepAction {
                    Button {
                        triggerStep(5, action: stepAction)
                    } label: {
                        Image(systemName: "speaker.plus.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(!enabled || level == 100)
                    .accessibilityLabel("Raise \(title) volume by five points")
                } else {
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            if let fade {
                DisclosureGroup("Fade level") {
                    VStack(alignment: .leading, spacing: 8) {
                        Stepper("Target: \(Int(fadeTarget))%", value: $fadeTarget, in: 0...100, step: 2)
                            .disabled(!enabled)
                        Stepper("Over \(fadeSeconds) seconds", value: $fadeSeconds, in: 1...60)
                            .disabled(!enabled)
                        Button("Review fade to \(Int(fadeTarget))%") {
                            fade(Int(fadeTarget), fadeSeconds)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!enabled || Int(fadeTarget) == level)
                    }
                    .padding(.top, 6)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .onChange(of: level) { _, current in
            if !isDragging {
                value = Double(current)
                fadeTarget = Double(current)
            }
        }
    }

    private func triggerStep(_ delta: Int, action: (Int) -> Void) {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        let next = min(max(Int(value) + delta, 0), 100)
        value = Double(next)
        action(delta)
    }
}

@MainActor struct EmptyMusicState: View {
    let title: String
    let systemImage: String
    let detail: String
    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(detail))
            .frame(maxWidth: .infinity).padding(.vertical, 12)
    }
}

@MainActor struct ReviewActions: View {
    let confirm: () -> Void
    let cancel: () -> Void
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons }
            VStack(spacing: 12) { buttons }
        }
        .padding(20).frame(maxWidth: .infinity).background(.bar)
    }

    @ViewBuilder private var buttons: some View {
        Button(action: cancel) { Text("Cancel").frame(maxWidth: .infinity, minHeight: 32) }
            .buttonStyle(.bordered).keyboardShortcut(.cancelAction)
        Button(action: confirm) { Text("Confirm once").frame(maxWidth: .infinity, minHeight: 32) }
            .buttonStyle(.borderedProminent).foregroundStyle(RemoteStyle.accentInk)
    }
}
#endif
