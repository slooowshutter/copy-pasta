import AppKit
import SwiftUI

// Dictation's overlay, picked from the design variants (Nov 2026): the Island, a black
// capsule that hangs from the top-center of the screen (from the notch, on a MacBook) and
// grows to fit what it has to say. It keeps every control SuperSamuel's window had: stop,
// add a screenshot as context, retry or trash a failed recording, and the full transcript
// (click the words to open it). The eye tucks it into the notch, to see what's under it.

/// Everything the Island shows, as plain values (the dictation engine's state maps to it).
struct DictationIslandState: Equatable {
    enum Phase: Equatable { case ready, recording, transcribing, failed }

    var phase: Phase = .ready
    var elapsed: TimeInterval = 0
    /// Recent mic levels, 0…1, newest last.
    var levels: [CGFloat] = []
    /// Live transcript while recording; the result or a message otherwise.
    var transcript: String = ""
    /// One line under the transcript: a capture or screenshot status, a limit notice.
    var note: String?
    /// "Cleaning up transcript…" and friends.
    var processingMessage: String?
    var errorMessage: String?
    var showsRecoveryActions = false
    var supportsScreenContext = true
    var screenshot: NSImage?
    var screenshotSource: String?
    var isCapturingScreenshot = false
    /// The app the words go into.
    var targetIcon: NSImage?

    static func == (a: Self, b: Self) -> Bool {
        a.phase == b.phase && a.elapsed == b.elapsed && a.levels == b.levels && a.transcript == b.transcript
            && a.note == b.note && a.processingMessage == b.processingMessage && a.errorMessage == b.errorMessage
            && a.supportsScreenContext == b.supportsScreenContext
            && a.showsRecoveryActions == b.showsRecoveryActions && (a.screenshot === b.screenshot)
            && a.screenshotSource == b.screenshotSource && a.isCapturingScreenshot == b.isCapturingScreenshot
            && a.targetIcon === b.targetIcon
    }
}

struct DictationIslandActions {
    var stop: () -> Void = {}
    var attachScreenshot: () -> Void = {}
    var clearScreenshot: () -> Void = {}
    var retry: () -> Void = {}
    var delete: () -> Void = {}
    /// The eye: tucks the Island into the notch, or brings it back.
    var toggleCollapsed: () -> Void = {}
}

struct DictationIslandView: View {
    let state: DictationIslandState
    var actions = DictationIslandActions()
    /// Full transcript open (a click on the words toggles it).
    @Binding var expanded: Bool
    /// On a screen with a camera notch: its height. The Island grows out of the notch,
    /// flush with the top edge, its content below it. Nil on screens without one: the
    /// Island floats as a pill just below the menu bar instead (hanging over the menu
    /// bar there looked like a stray black block).
    var notchHeight: CGFloat? = nil
    /// The notch's width, which the tucked Island wraps around.
    var notchWidth: CGFloat = 185
    /// Tucked away (the eye), so you can see what's under it. A failure still shows in full.
    var collapsed = false
    /// The clock and the eye glide between the full Island and the notch.
    @Namespace private var morph

    private static let recRed = Color(red: 1, green: 0.27, blue: 0.23)
    private static let levelOrange = Color(red: 1, green: 0.62, blue: 0.04)

    private var isCollapsed: Bool { collapsed && state.phase != .failed }

    var body: some View {
        // The two layouts overlap, centered, while one fades into the other, and the black
        // shape morphs between their sizes, clipping them: it shrinks into the notch and
        // grows back out of it, without sliding sideways.
        ZStack(alignment: .top) {
            if isCollapsed {
                compact.transition(.opacity.animation(.easeOut(duration: 0.16)))
            } else {
                full.transition(.opacity.animation(.easeOut(duration: 0.16)))
            }
        }
        .frame(width: isCollapsed ? compactWidth : fullWidth, height: isCollapsed ? compactHeight : nil, alignment: .top)
        .background { shape }
        .mask { shape }
        .shadow(color: .black.opacity(isCollapsed ? 0.25 : 0.4), radius: isCollapsed ? 8 : 16, y: isCollapsed ? 3 : 6)
        .foregroundStyle(.white)
        .animation(.spring(duration: 0.42, bounce: 0.18), value: state.phase)
        .animation(.spring(duration: 0.42, bounce: 0.18), value: showsTranscript)
        .animation(.spring(duration: 0.42, bounce: 0.18), value: expanded)
        .animation(.spring(duration: 0.42, bounce: 0.18), value: isCollapsed)
    }

    // MARK: Tucked away

    /// How far the tucked Island reaches past each side of the notch.
    private static let wing: CGFloat = 64

    /// Just the notch, a little wider: what's happening on its left, the eye that brings the
    /// Island back on its right (a click anywhere on it does too). No notch: a small pill.
    private var compact: some View {
        HStack(spacing: 8) {
            compactStatus
            Spacer(minLength: 0)
            RoundButton(symbol: "eye", help: "Show the Island", diameter: 22, action: actions.toggleCollapsed)
                .matchedGeometryEffect(id: "eye", in: morph, properties: .position)
        }
        .padding(.leading, notchHeight == nil ? 12 : 10 + IslandShape.ear)
        .padding(.trailing, notchHeight == nil ? 5 : 5 + IslandShape.ear)
        .frame(width: compactWidth, height: compactHeight)
        .contentShape(Rectangle())
        .onTapGesture(perform: actions.toggleCollapsed)
        .help("Show the Island")
    }

    @ViewBuilder private var compactStatus: some View {
        switch state.phase {
        case .recording:
            HStack(spacing: 6) {
                RecordingDot(size: 7)
                Text(Self.time(state.elapsed)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
            .matchedGeometryEffect(id: "clock", in: morph, properties: .position)
        case .transcribing: Spinner(size: 12)
        case .ready, .failed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(red: 0.19, green: 0.82, blue: 0.35))
        }
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: 0) {
            topRow.frame(height: 40)
            if showsTranscript { transcriptArea }
            if let note = state.note, state.phase != .failed {
                Text(note)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .padding(.bottom, 10)
            }
            if state.phase == .failed { failure }
        }
        .padding(.horizontal, 16 + (notchHeight == nil ? 0 : IslandShape.ear))
        .padding(.top, notchHeight ?? 0)
        .frame(width: fullWidth, alignment: .leading)
    }

    /// With a notch: flush with the top of the screen, joined to it by two small curved
    /// "ears", so it reads as the notch itself growing down (and is black like it).
    @ViewBuilder private var shape: some View {
        if notchHeight == nil {
            RoundedRectangle(cornerRadius: isCollapsed ? 15 : 22, style: .continuous).fill(.black)
        } else {
            IslandShape(radius: isCollapsed ? 10 : 22).fill(.black)
        }
    }

    private var fullWidth: CGFloat { width + (notchHeight == nil ? 0 : 2 * IslandShape.ear) }
    private var compactWidth: CGFloat { notchHeight == nil ? 112 : notchWidth + 2 * (Self.wing + IslandShape.ear) }
    private var compactHeight: CGFloat { notchHeight ?? 30 }

    private var width: CGFloat {
        switch state.phase {
        case .recording: return 470
        case .transcribing, .ready: return showsTranscript ? 470 : 340
        case .failed: return 470
        }
    }

    private var showsTranscript: Bool {
        // Keep the completed words visible while the Island fades out after delivery.
        state.phase != .failed && !state.transcript.isEmpty
    }

    // MARK: Top row

    @ViewBuilder private var topRow: some View {
        HStack(spacing: 10) {
            switch state.phase {
            case .recording:
                HStack(spacing: 10) {
                    RecordingDot()
                    Text(Self.time(state.elapsed)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                }
                .matchedGeometryEffect(id: "clock", in: morph, properties: .position)
                Spacer(minLength: 8)
                Levels(levels: Array(state.levels.suffix(26)), color: Self.levelOrange)
                hideButton
                if state.supportsScreenContext { screenshotControl }
                if let icon = state.targetIcon {
                    Image(nsImage: icon).resizable().interpolation(.high).frame(width: 22, height: 22)
                }
                RoundButton(symbol: "stop.fill", help: "Stop and keep in Recordings without pasting. \(AppSettings.shared.shortcut(.dictation).glyphs) finishes and pastes.", tint: Self.recRed, action: actions.stop)
            case .transcribing:
                Spinner(size: 14)
                Text(state.processingMessage ?? "Transcribing…").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                hideButton
                RoundButton(symbol: "xmark", help: "Cancel", action: actions.stop)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(.orange)
                Text("Dictation needs attention").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                RoundButton(symbol: "xmark", help: "Dismiss", action: actions.stop)
            case .ready:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(red: 0.19, green: 0.82, blue: 0.35))
                Text(state.note ?? "Transcript saved").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                RoundButton(symbol: "xmark", help: "Dismiss", action: actions.stop)
            }
        }
    }

    private var hideButton: some View {
        RoundButton(symbol: "eye.slash", help: "Hide, to see what's under it (keeps recording). The eye by the notch brings it back.",
                    action: actions.toggleCollapsed)
            .matchedGeometryEffect(id: "eye", in: morph, properties: .position)
    }

    /// "Add the screen as context" while recording; once attached, its thumbnail (click
    /// it to remove it).
    @ViewBuilder private var screenshotControl: some View {
        if let shot = state.screenshot {
            Button(action: actions.clearScreenshot) {
                Image(nsImage: shot).resizable().scaledToFill().frame(width: 30, height: 20)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.white.opacity(0.25)))
            }
            .buttonStyle(.plain)
            .help("Context attached\(state.screenshotSource.map { " · \($0)" } ?? "") (click to remove)")
        } else if state.isCapturingScreenshot {
            Spinner(size: 13)
        } else {
            RoundButton(symbol: "camera.viewfinder", help: "Add the screen as context", action: actions.attachScreenshot)
        }
    }

    // MARK: Transcript

    /// The last lines (a click opens the whole transcript). Scrolls while you talk.
    private var transcriptArea: some View {
        LiveTranscript(text: state.transcript, maxHeight: expanded ? 220 : 58)
            .font(.system(size: 13.5))
            .lineSpacing(2)
            .foregroundStyle(.white.opacity(0.92))
            .padding(.bottom, 12)
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
            .help(expanded ? "Click to show the last lines" : "Click to show the whole transcript")
    }

    // MARK: Failure

    private var failure: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state.errorMessage ?? state.transcript)
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(4)
            if state.showsRecoveryActions {
                HStack(spacing: 8) {
                    PillButton(title: "Retry", prominent: true, action: actions.retry)
                    PillButton(title: "Trash", prominent: false, action: actions.delete)
                }
            }
        }
        .padding(.bottom, 14)
    }

    static func time(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Pieces

/// The live words, scrollable while they come in: pinned to the newest until you scroll
/// back to reread, following again once you're back at the bottom. The edges fade where
/// there's more to scroll to.
private struct LiveTranscript: View {
    let text: String
    let maxHeight: CGFloat
    @State private var geometry = Geometry()
    @State private var following = true

    /// The words' frame in the visible area (minY < 0: scrolled past the top), and that
    /// area's height. Read together, so a resize never looks like a scroll.
    private struct Geometry: Equatable {
        var words = CGRect.zero
        var visible: CGFloat = 0
        var hiddenAbove: Bool { words.minY < -1 }
        var hiddenBelow: Bool { words.maxY > visible + 2 }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                Text(text).id("end")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: Geometry.self) {
                        Geometry(words: $0.frame(in: .named("transcript")), visible: $0.bounds(of: .named("transcript"))?.height ?? 0)
                    } action: { new in
                        if new.words.height == geometry.words.height && new.visible == geometry.visible {
                            following = !new.hiddenBelow   // only moved: you scrolled
                        } else if following {
                            proxy.scrollTo("end", anchor: .bottom)   // new words, or opened/closed
                        }
                        geometry = new
                    }
            }
            .coordinateSpace(.named("transcript"))
            .frame(maxHeight: maxHeight)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: geometry.hiddenAbove ? 22 : 0)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: geometry.hiddenBelow ? 16 : 0)
                }
                .animation(.easeOut(duration: 0.2), value: geometry.hiddenAbove)
                .animation(.easeOut(duration: 0.2), value: geometry.hiddenBelow)
            }
        }
    }
}

/// Flat top flush with the screen's edge, concave "ears" where it meets it, rounded bottom.
struct IslandShape: Shape {
    static let ear: CGFloat = 9
    var radius: CGFloat = 22
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let e = Self.ear, r = min(radius, (rect.height) / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - e, y: rect.minY + e), control: CGPoint(x: rect.maxX - e, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - e, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - e - r, y: rect.maxY), control: CGPoint(x: rect.maxX - e, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + e + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + e, y: rect.maxY - r), control: CGPoint(x: rect.minX + e, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + e, y: rect.minY + e))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY), control: CGPoint(x: rect.minX + e, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

private struct RecordingDot: View {
    var size: CGFloat = 8
    @State private var dim = false
    var body: some View {
        Circle().fill(Color(red: 1, green: 0.27, blue: 0.23))
            .frame(width: size, height: size)
            .background(Circle().fill(Color(red: 1, green: 0.27, blue: 0.23).opacity(0.25)).frame(width: size + 6, height: size + 6))
            .opacity(dim ? 0.4 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever()) { dim = true } }
    }
}

private struct Levels: View {
    let levels: [CGFloat]
    let color: Color
    var body: some View {
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule().fill(color.opacity(0.45 + 0.55 * min(1, Double(i) / Double(max(1, levels.count)) + 0.3)))
                    .frame(width: 2.5, height: max(2.5, sqrt(levels[i]) * 18))
            }
        }
        .frame(height: 18)
    }
}

private struct RoundButton: View {
    let symbol: String
    let help: String
    var tint: Color = .white
    var diameter: CGFloat = 24
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct PillButton: View {
    let title: String
    let prominent: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 14).frame(height: 26)
                .background(Capsule().fill(prominent ? Color.accentColor : .white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}
