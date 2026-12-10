import AppKit
import QuartzCore
import SwiftUI

// MARK: - Showing Lesson Text

/// Pinned lesson strip, ported from `lesson_text_pinned` in the Rust
/// version. Completed text sits left, upcoming text right, and the active
/// character is held in the exact middle of the viewport. On every
/// character switch the strip glides there (~0.12s cubic ease-out) and the
/// active cell pops (1.18x → 1.0 over ~0.14s).
///
/// The strip is a Core Animation layer tree: glyphs are rasterized once per
/// keystroke, and the glide and pop are `CABasicAnimation`s, so they run in
/// the render server at the display's refresh rate with no per-frame work
/// on the main thread. Each keystroke restarts the glide from the strip's
/// on-screen position (like Rust's `begin_text_anim`), and the row moves
/// rigidly, so glyphs never overlap mid-animation.
struct LessonTextView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    var text: String
    var states: [Int: CharState]
    var activeIndex: Int

    var body: some View {
        LessonStrip(
            text: text,
            states: states,
            activeIndex: activeIndex,
            palette: LessonPalette(scheme),
            reduceMotion: reduceMotion
        )
        // VoiceOver reads the lesson as one adjustable value instead of
        // reconstructing meaning from individual glyphs.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Lesson text"))
        .accessibilityValue(Text(accessibilityProgress))
    }

    // MARK: - Private

    private var accessibilityProgress: String {
        let count = text.count
        guard count > 0 else { return "empty" }
        return "\(min(activeIndex + 1, count)) of \(count)"
    }
}

// MARK: - Metrics

/// Lesson strip metrics, shared with the layers' (nonisolated) drawing.
enum LessonMetrics {
    static let fontSize: CGFloat = 44
    static let activePadding: CGFloat = 7
    static let glideDuration: CFTimeInterval = 0.12
    static let popDuration: CFTimeInterval = 0.14

    nonisolated(unsafe) static let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)

    /// Advance of one glyph in the lesson font (monospaced, so every
    /// character shares it).
    static let cellWidth: CGFloat = ceil(("M" as NSString).size(withAttributes: [.font: font]).width)

    static let lineHeight: CGFloat = ceil(font.ascender - font.descender + font.leading)

    static func displayed(_ char: Character) -> String {
        switch char {
        case "\n": return " "
        case "\t": return "⇥"
        default: return String(char)
        }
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

// MARK: - Palette

/// Theme colors resolved for the current scheme, as AppKit colors.
struct LessonPalette: Equatable {
    var ink: NSColor
    var muted: NSColor
    var error: NSColor
    var errorTimeout: NSColor
    var pending: NSColor
    var panel2: NSColor
    var brand: NSColor

    init(_ scheme: ColorScheme) {
        ink = NSColor(Theme.ink(scheme))
        muted = NSColor(Theme.muted(scheme))
        error = NSColor(Theme.error(scheme))
        errorTimeout = NSColor(Theme.errorTimeout(scheme))
        pending = NSColor(Theme.pending(scheme))
        panel2 = NSColor(Theme.panel2(scheme))
        brand = NSColor(Theme.brand(scheme))
    }

    func color(for state: CharState?, index: Int, active: Int) -> NSColor {
        if index > active { return pending }
        switch state {
        case .correct: return ink
        case .timeout: return muted
        case .error: return error
        case .errorTimeout: return errorTimeout
        case nil: return index < active ? ink : pending
        }
    }
}

// MARK: - Private

private struct LessonStrip: NSViewRepresentable {
    var text: String
    var states: [Int: CharState]
    var activeIndex: Int
    var palette: LessonPalette
    var reduceMotion: Bool

    func makeNSView(context: Context) -> LessonStripView {
        LessonStripView()
    }

    func updateNSView(_ view: LessonStripView, context: Context) {
        view.update(text: text, states: states, activeIndex: activeIndex, palette: palette, reduceMotion: reduceMotion)
    }
}

/// Layer-hosting view: `strip` is the moving row; it holds the glyph run
/// and the highlighted active cell in lesson-absolute coordinates.
private final class LessonStripView: NSView {
    private let strip = StaticLayer()
    private let glyphs = GlyphRunLayer()
    private let activeCell = ActiveCellLayer()

    private var text: String?
    private var chars: [Character] = []
    private var states: [Int: CharState] = [:]
    private var activeIndex = 0
    private var palette = LessonPalette(.light)
    private var reduceMotion = false

    init() {
        super.init(frame: .zero)
        let root = CALayer()
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        strip.anchorPoint = .zero
        glyphs.anchorPoint = .zero
        root.addSublayer(strip)
        strip.addSublayer(glyphs)
        strip.addSublayer(activeCell)
        activeCell.cornerRadius = 10
        activeCell.borderWidth = 1.5
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(text: String, states: [Int: CharState], activeIndex: Int, palette: LessonPalette, reduceMotion: Bool) {
        var animate = false
        if text != self.text {
            self.text = text
            chars = Array(text) // new lesson: jump, don't glide
        } else if activeIndex != self.activeIndex {
            animate = !reduceMotion
        }
        self.states = states
        self.activeIndex = activeIndex
        self.palette = palette
        self.reduceMotion = reduceMotion
        relayout(animate: animate)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout(animate: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        glyphs.contentsScale = scale
        activeCell.contentsScale = scale
        glyphs.setNeedsDisplay()
        activeCell.setNeedsDisplay()
    }

    // MARK: - Layout

    private func relayout(animate: Bool) {
        let count = chars.count
        let size = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard count > 0, size.width > 0 else {
            strip.isHidden = true
            return
        }
        strip.isHidden = false

        let cell = LessonMetrics.cellWidth
        let active = min(max(activeIndex, 0), count)
        let hasActive = active < count
        let activeWidth = hasActive ? cell + LessonMetrics.activePadding * 2 : 0
        // Lesson-absolute layout: char i starts at i * cell, everything
        // after the active cell is pushed right by its padding.
        let anchor = CGFloat(active) * cell + activeWidth / 2
        let rowHeight = LessonMetrics.lineHeight + 8
        let rowY = (size.height - rowHeight) / 2

        // Rasterize only what can be on screen during a glide: the viewport
        // around the cursor plus a margin for a strip still catching up.
        let margin = Int(ceil(size.width / 2 / cell)) + 12
        let low = max(0, active - margin)
        let high = min(count, active + margin + 1)
        let extra = hasActive && high > active ? activeWidth - cell : 0
        glyphs.frame = CGRect(
            x: CGFloat(low) * cell, y: rowY,
            width: max(CGFloat(high - low) * cell + extra, 1), height: rowHeight
        )
        glyphs.run = GlyphRun(
            chars: Array(chars[low..<high]),
            colors: (low..<high).map { palette.color(for: states[$0], index: $0, active: active) },
            low: low,
            active: active,
            activeWidth: activeWidth
        )
        glyphs.setNeedsDisplay()

        activeCell.isHidden = !hasActive
        if hasActive {
            activeCell.bounds = CGRect(x: 0, y: 0, width: activeWidth, height: rowHeight)
            activeCell.position = CGPoint(x: anchor, y: rowY + rowHeight / 2)
            activeCell.backgroundColor = palette.panel2.cgColor
            activeCell.borderColor = palette.brand.cgColor
            activeCell.glyph = LessonMetrics.displayed(chars[active])
            activeCell.glyphColor = palette.pending
            activeCell.setNeedsDisplay()
        }

        // Glide: retarget from wherever the strip is on screen right now.
        let targetX = size.width / 2 - anchor
        let fromX = strip.presentation()?.position.x ?? strip.position.x
        strip.removeAnimation(forKey: "glide")
        strip.position = CGPoint(x: targetX, y: 0)
        guard animate else { return }
        let glide = CABasicAnimation(keyPath: "position.x")
        glide.fromValue = fromX
        glide.toValue = targetX
        glide.duration = LessonMetrics.glideDuration
        // Cubic ease-out, the Rust glide curve.
        glide.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 1, 0.68, 1)
        strip.add(glide, forKey: "glide")

        if hasActive {
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 1.18
            pop.toValue = 1.0
            pop.duration = LessonMetrics.popDuration
            // Quadratic ease-out, the Rust pop curve.
            pop.timingFunction = CAMediaTimingFunction(controlPoints: 0.5, 1, 0.89, 1)
            activeCell.add(pop, forKey: "pop")
        }
    }
}

/// Layer without implicit animations. Without this, every redraw would
/// cross-fade old and new contents for 0.25s (the default `contents`
/// action), ghosting the glyphs; only the explicit glide/pop animate.
private class StaticLayer: CALayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

/// The non-active glyphs of the rasterized window, starting at `low`.
private struct GlyphRun {
    var chars: [Character] = []
    var colors: [NSColor] = []
    var low = 0
    var active = 0
    var activeWidth: CGFloat = 0
}

private final class GlyphRunLayer: StaticLayer {
    var run = GlyphRun()

    override init() {
        super.init()
        needsDisplayOnBoundsChange = true
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? GlyphRunLayer { run = other.run }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(in ctx: CGContext) {
        let cell = LessonMetrics.cellWidth
        let midY = bounds.midY
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (offset, char) in run.chars.enumerated() {
            let i = run.low + offset
            guard i != run.active else { continue }
            let left = CGFloat(offset) * cell + (i > run.active ? run.activeWidth - cell : 0)
            drawCentered(LessonMetrics.displayed(char), color: run.colors[offset], at: CGPoint(x: left + cell / 2, y: midY))
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

private final class ActiveCellLayer: StaticLayer {
    var glyph = ""
    var glyphColor = NSColor.gray

    override init() {
        super.init()
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? ActiveCellLayer {
            glyph = other.glyph
            glyphColor = other.glyphColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(in ctx: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        drawCentered(glyph, color: glyphColor, at: CGPoint(x: bounds.midX, y: bounds.midY))
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Draws one glyph centered on `point` in the current graphics context.
private func drawCentered(_ string: String, color: NSColor, at point: CGPoint) {
    let attributed = NSAttributedString(string: string, attributes: [
        .font: LessonMetrics.font,
        .foregroundColor: color,
    ])
    let size = attributed.size()
    attributed.draw(at: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2))
}
