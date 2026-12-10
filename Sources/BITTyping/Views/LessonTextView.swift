import AppKit
import SwiftUI

// MARK: - Showing Lesson Text

/// Pinned lesson strip, ported from `lesson_text_pinned` in the Rust
/// version. Completed text sits left, upcoming text right, and the active
/// character is held in the exact middle of the viewport. On every
/// character switch the strip glides there (~0.12s cubic ease-out) and the
/// active cell pops (1.18x → 1.0 over ~0.14s).
///
/// Like the Rust version, the whole row moves as one rigid strip: a single
/// shift value is eased per frame and every glyph is drawn from it in a
/// `Canvas`. Earlier this was an `HStack` of per-character views under an
/// implicit animation, where each cell's frame was animated separately and
/// interrupted animations stacked up, so glyphs overlapped and lagged until
/// they settled.
struct LessonTextView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    var text: String
    var states: [Int: CharState]
    var activeIndex: Int

    @State private var glide = GlideModel()
    @State private var animating = false

    var body: some View {
        TimelineView(.animation(paused: !animating || reduceMotion)) { timeline in
            Canvas { context, size in
                draw(in: &context, size: size, now: timeline.date)
            }
        }
        .clipped()
        .task(id: activeIndex) {
            // Run frames only while a glide/pop is in flight; idle strips
            // cost nothing. A newer keystroke cancels and restarts this.
            animating = true
            try? await Task.sleep(for: .seconds(Self.popDuration + 0.03))
            if !Task.isCancelled { animating = false }
        }
        // VoiceOver reads the lesson as one adjustable value instead of
        // reconstructing meaning from individual glyphs.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Lesson text"))
        .accessibilityValue(Text(accessibilityProgress(count: text.count)))
    }

    // MARK: - Metrics

    static let fontSize: CGFloat = 44
    static let activePadding: CGFloat = 7
    static let glideDuration: Double = 0.12
    static let popDuration: Double = 0.14

    private static let nsFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)

    /// Advance of one glyph in the lesson font (monospaced, so every
    /// character shares it).
    static let cellWidth: CGFloat = ceil(("M" as NSString).size(withAttributes: [.font: nsFont]).width)

    private static let lineHeight: CGFloat = ceil(nsFont.ascender - nsFont.descender + nsFont.leading)

    // MARK: - Drawing

    private func draw(in context: inout GraphicsContext, size: CGSize, now: Date) {
        let chars = glide.characters(for: text)
        let count = chars.count
        guard count > 0 else { return }
        let cell = Self.cellWidth
        let active = min(max(activeIndex, 0), count)
        let hasActive = active < count
        let activeWidth = hasActive ? cell + Self.activePadding * 2 : 0
        // Lesson-absolute layout: char i starts at i * cell; everything after
        // the active cell is pushed right by its padding.
        let anchor = CGFloat(active) * cell + activeWidth / 2
        let target = anchor - size.width / 2
        let shift = glide.shift(index: active, target: target, now: now, animated: !reduceMotion)
        let pop = reduceMotion ? 1 : glide.popScale(now: now)
        let midY = size.height / 2

        // Draw only the glyphs that intersect the viewport.
        let first = max(0, Int(floor((shift - activeWidth) / cell)) - 1)
        let last = min(count - 1, Int(ceil((shift + size.width) / cell)) + 1)
        guard first <= last else { return }

        for i in first...last where i != active {
            let left = CGFloat(i) * cell + (i > active ? activeWidth - cell : 0)
            let center = CGPoint(x: left + cell / 2 - shift, y: midY)
            context.draw(glyph(chars[i], color: color(for: i)), at: center, anchor: .center)
        }

        if hasActive {
            let center = CGPoint(x: CGFloat(active) * cell + activeWidth / 2 - shift, y: midY)
            let boxSize = CGSize(width: activeWidth * pop, height: (Self.lineHeight + 8) * pop)
            let box = CGRect(
                x: center.x - boxSize.width / 2, y: center.y - boxSize.height / 2,
                width: boxSize.width, height: boxSize.height
            )
            let shape = RoundedRectangle(cornerRadius: 10).path(in: box)
            context.fill(shape, with: .color(Theme.panel2(scheme)))
            context.stroke(
                RoundedRectangle(cornerRadius: 10).path(in: box.insetBy(dx: 0.75, dy: 0.75)),
                with: .color(Theme.brand(scheme)), lineWidth: 1.5
            )
            context.draw(
                glyph(chars[active], color: Theme.pending(scheme), scale: pop),
                at: center, anchor: .center
            )
        }
    }

    private func glyph(_ char: Character, color: Color, scale: CGFloat = 1) -> Text {
        let displayed: String
        switch char {
        case "\n": displayed = " "
        case "\t": displayed = "⇥"
        default: displayed = String(char)
        }
        return Text(displayed)
            .font(.system(size: Self.fontSize * scale, weight: .medium, design: .monospaced))
            .foregroundColor(color)
    }

    private func color(for index: Int) -> Color {
        if index > activeIndex { return Theme.pending(scheme) }
        switch states[index] {
        case .correct: return Theme.ink(scheme)
        case .timeout: return Theme.muted(scheme)
        case .error: return Theme.error(scheme)
        case .errorTimeout: return Theme.errorTimeout(scheme)
        case nil: return index < activeIndex ? Theme.ink(scheme) : Theme.pending(scheme)
        }
    }

    private func accessibilityProgress(count: Int) -> String {
        guard count > 0 else { return "empty" }
        return "\(min(activeIndex + 1, count)) of \(count)"
    }
}

// MARK: - View Identity

extension LessonTextView: Equatable {
    // Manual implementation: the @Environment/@State members must not
    // participate. Lets SwiftUI skip this subtree on timer ticks that only
    // change the toolbar metrics, via `.equatable()` at the call site.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text
            && lhs.activeIndex == rhs.activeIndex
            && lhs.states == rhs.states
    }
}

// MARK: - Glide State

/// Frame-driven glide, the same model as the Rust `begin_text_anim` /
/// `pop_scale` pair: on every index switch the current on-screen shift is
/// frozen as the origin and eased toward the new target by wall time, so
/// rapid keystrokes retarget smoothly instead of stacking animations.
/// Mutated from the draw pass only; not observed by SwiftUI.
final class GlideModel {
    private var text: String?
    private var chars: [Character] = []
    private var index: Int?
    private var from: CGFloat = 0
    private var target: CGFloat = 0
    private var start = Date.distantPast
    private var lastShift: CGFloat = 0

    func characters(for text: String) -> [Character] {
        if text != self.text {
            self.text = text
            chars = Array(text)
            index = nil // new lesson: jump, don't glide
        }
        return chars
    }

    func shift(index newIndex: Int, target newTarget: CGFloat, now: Date, animated: Bool) -> CGFloat {
        if index == nil || !animated {
            index = newIndex
            from = newTarget
            start = .distantPast
        } else if newIndex != index {
            index = newIndex
            from = lastShift
            start = now
        }
        target = newTarget // tracks viewport resizes too
        let p = min(max(now.timeIntervalSince(start) / LessonTextView.glideDuration, 0), 1)
        let eased = 1 - pow(1 - p, 3)
        lastShift = from + (target - from) * CGFloat(eased)
        return lastShift
    }

    func popScale(now: Date) -> CGFloat {
        let q = min(max(now.timeIntervalSince(start) / LessonTextView.popDuration, 0), 1)
        return 1 + 0.18 * CGFloat(pow(1 - q, 2))
    }
}
