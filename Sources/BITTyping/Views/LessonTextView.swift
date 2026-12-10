import AppKit
import SwiftUI

// MARK: - Showing Lesson Text

/// Pinned lesson strip, ported from `lesson_text_pinned` in the Rust
/// version. Completed text sits left, upcoming text right, and the active
/// character is held in the exact middle of the viewport. On every
/// character switch the strip glides there (~0.12s cubic ease-out) and the
/// active cell pops (1.18x → 1.0 over ~0.14s).
///
/// Performance: the glyphs are rasterized once per keystroke into a single
/// `Canvas`, and the glide is only an animated offset on that finished
/// layer, so each animation frame is a GPU transform — no text layout or
/// redraw happens while the strip moves. The pop likewise only animates a
/// scale effect on the small active cell. The whole row moves rigidly, so
/// glyphs can never overlap mid-animation.
struct LessonTextView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    var text: String
    var states: [Int: CharState]
    var activeIndex: Int

    var body: some View {
        let chars = Array(text)
        let count = chars.count
        let active = min(max(activeIndex, 0), count)
        let hasActive = active < count
        let cell = Self.cellWidth
        let activeWidth = hasActive ? cell + Self.activePadding * 2 : 0
        // Strip coordinates are lesson-absolute: char i starts at i * cell,
        // everything after the active cell is pushed right by its padding.
        let anchor = CGFloat(active) * cell + activeWidth / 2
        let noMotion = reduceMotion

        return GeometryReader { proxy in
            let size = proxy.size
            // Draw only what can be on screen during a glide: the viewport
            // around the cursor plus a margin for a strip still catching up.
            let margin = Int(ceil(size.width / 2 / cell)) + 24
            let low = max(0, active - margin)
            let high = min(count, active + margin + 1)
            let stripX = CGFloat(low) * cell
            let stripWidth = CGFloat(high - low) * cell + (hasActive && high > active ? activeWidth - cell : 0)

            ZStack(alignment: .topLeading) {
                Canvas { context, canvasSize in
                    let midY = canvasSize.height / 2
                    for i in low..<high where i != active {
                        let left = CGFloat(i) * cell + (i > active ? activeWidth - cell : 0) - stripX
                        context.draw(
                            glyph(chars[i], color: color(for: i)),
                            at: CGPoint(x: left + cell / 2, y: midY),
                            anchor: .center
                        )
                    }
                }
                .frame(width: max(stripWidth, 1), height: size.height)
                .offset(x: stripX)

                if hasActive {
                    ActiveCell(glyph: glyph(chars[active], color: Theme.pending(scheme)), width: activeWidth)
                        .keyframeAnimator(initialValue: CGFloat(1), trigger: activeIndex) { content, scale in
                            content.scaleEffect(noMotion ? 1 : scale)
                        } keyframes: { _ in
                            KeyframeTrack(\.self) {
                                MoveKeyframe(1.18)
                                // Quadratic ease-out, the Rust pop curve.
                                CubicKeyframe(1, duration: Self.popDuration, startVelocity: -0.18 * 2 / Self.popDuration, endVelocity: 0)
                            }
                        }
                        .position(x: anchor, y: size.height / 2)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            // Only the shift is animated; content changes inside the strip
            // (active cell, window slide) apply instantly, as in Rust.
            .animation(reduceMotion ? nil : Self.glide) { content in
                content.offset(x: size.width / 2 - anchor)
            }
        }
        .clipped()
        // VoiceOver reads the lesson as one adjustable value instead of
        // reconstructing meaning from individual glyphs.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Lesson text"))
        .accessibilityValue(Text(accessibilityProgress(count: count)))
    }

    // MARK: - Metrics

    static let fontSize: CGFloat = 44
    static let activePadding: CGFloat = 7
    static let popDuration: Double = 0.14

    /// Cubic ease-out over 0.12s, the curve the Rust port uses.
    private static let glide = Animation.timingCurve(0.33, 1, 0.68, 1, duration: 0.12)

    private static let nsFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)

    /// Advance of one glyph in the lesson font (monospaced, so every
    /// character shares it).
    static let cellWidth: CGFloat = ceil(("M" as NSString).size(withAttributes: [.font: nsFont]).width)

    // MARK: - Private

    private func glyph(_ char: Character, color: Color) -> Text {
        let displayed: String
        switch char {
        case "\n": displayed = " "
        case "\t": displayed = "⇥"
        default: displayed = String(char)
        }
        return Text(displayed)
            .font(.system(size: Self.fontSize, weight: .medium, design: .monospaced))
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
    // Manual implementation: the @Environment members must not participate.
    // Lets SwiftUI skip this subtree on timer ticks that only change the
    // toolbar metrics, via `.equatable()` at the call site.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text
            && lhs.activeIndex == rhs.activeIndex
            && lhs.states == rhs.states
    }
}

// MARK: - Private

/// Highlighted current character: panel fill, brand outline.
private struct ActiveCell: View {
    @Environment(\.colorScheme) private var scheme
    var glyph: Text
    var width: CGFloat

    var body: some View {
        glyph
            .fixedSize()
            .frame(width: width)
            .padding(.vertical, 4)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Theme.panel2(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Theme.brand(scheme), lineWidth: 1.5)
                    )
            }
    }
}
