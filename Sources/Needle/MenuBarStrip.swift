import AppKit
import QuartzCore

/// Needle's status item at rest: the cog (turning while music plays) and, if switched on, the ticker:
/// the song and artist beside the cog, which scroll through once when a new song starts if they
/// don't fit. Hovering it while a song plays opens the pill (PillView), which floats over the item in
/// its own window. The item widens behind the pill so the icons to its left slide out of the way,
/// but it draws nothing while the pill is out: on macOS 26 the menu bar slides a status item to its
/// new place whenever its width changes, which would make anything drawn here jump. The pill draws
/// the cog and the fading ticker instead, in a window that stays put.
@MainActor
final class MenuBarStrip: NSView {
    let player: Player
    let clock: CogClock
    /// Sets the status item's length (only when the ticker is switched on or the song changes).
    var onLength: ((CGFloat) -> Void)?
    /// The pointer is over the item while a song plays: time to open the pill.
    var onHover: (() -> Void)?
    var onMenu: (() -> Void)?

    /// While the pill is open it draws the cog and the ticker itself, exactly where these were.
    var pillShowing = false {
        didSet {
            updateLink()
            canvas.needsDisplay = true
        }
    }

    private let canvas = Canvas()
    private var iconPressed = false
    private var link: CADisplayLink?

    // The ticker.
    /// From the ticker to the icon's outline, about as close as the text beside other menu bar
    /// icons, so the song reads as part of the icon; and before the ticker, so it sits a normal
    /// menu bar gap from the icon to its left.
    private let textToIcon: CGFloat = 4.5
    private let leadingPad: CGFloat = 3
    /// The icon's slot, and the gap between it and the ticker (the slot's own sliver of padding
    /// counts towards `textToIcon`).
    private var iconWidth: CGFloat { player.iconShape.slotWidth }
    private var tickerGap: CGFloat { textToIcon - (iconWidth - player.iconShape.inkWidth) / 2 }
    /// The ticker's widest. Longer songs show their start, fading out by the cog, and scroll
    /// through once when they begin.
    private let tickerMaxWidth: CGFloat = 120
    /// How far the text fades at the slot's edges. The edge by the cog is short: a long fade there
    /// read as a wide gap before the cog, since most songs run past the slot.
    private let fadeWidth: CGFloat = 8
    private let cogSideFade: CGFloat = 6
    /// Where that fade has fully gone: this far short of the cog's outline.
    private let cogClearance: CGFloat = 2
    /// Scrolling speed, in points a second.
    private let tickerSpeed = 30.0
    /// The song the ticker last started a pass for, and when.
    private var tickerKey: String?
    private var tickerStart: CFTimeInterval = 0
    private var tickerTextWidth: CGFloat = 0
    /// For `--render`: a fixed scroll position instead of the clock.
    private var frozenTickerOffset: CGFloat?

    init(player: Player, clock: CogClock) {
        self.player = player
        self.clock = clock
        super.init(frame: NSRect(x: 0, y: 0, width: Ink.capWidth, height: 22))
        autoresizingMask = [.width, .height]
        canvas.frame = bounds
        canvas.autoresizingMask = [.width, .height]
        canvas.draw = { [weak self] in self?.drawContent() }
        addSubview(canvas)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Needle")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Clicks belong to the strip, not the canvas inside it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: State

    private var playingNow: Bool { player.isPlaying && player.status == .ready }
    /// The pill only comes out while music is playing.
    var canOpenPill: Bool { playingNow && (player.track?.duration ?? 0) > 0 }
    private var tickerShown: Bool { player.titleInMenuBar && player.status == .ready && player.track != nil }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var slotWidth: CGFloat { min(tickerTextWidth, tickerMaxWidth) }

    var restingLength: CGFloat {
        guard tickerShown, tickerTextWidth > 0 else { return iconWidth }
        // Whole points, so the item's window and the pill's line up exactly (any fraction goes to the
        // leading pad, as everything sits from the right).
        return ceil(iconWidth + tickerGap + slotWidth + leadingPad)
    }

    func playerChanged() {
        refreshTicker()
        onLength?(restingLength)
        setAccessibilityValue(player.track.map { "\($0.title) by \($0.artist)" })
        toolTip = switch player.status {
        case .notRunning: "Needle: \(player.source.appName) is closed. Click to open it."
        case .needsPermission: "Needle: click to connect to \(player.source.name)"
        case .denied: "Needle: allow \(player.source.appName) in System Settings › Automation"
        case .idle: "Needle: nothing playing"
        case .ready: player.isPlaying ? nil : "\(player.track?.title ?? "Paused"): click to play"
        }
        canvas.needsDisplay = true
        updateLink()
    }

    /// Redraws only while something moves: the cog at 30 frames a second, which is plenty for it,
    /// and the ticker at 60 while it scrolls, so the text glides.
    /// The eyes just started moving on their own (a new song): keep frames coming.
    func eyesChanged() { updateLink() }

    private func updateLink() {
        let now = CACurrentMediaTime()
        let scrolling = tickerState(at: now).moving
        let blinking = playingNow && clock.eyesMoving(at: now)
        wakeForEyes()
        guard !pillShowing, clock.running || scrolling || blinking else {
            link?.invalidate()
            link = nil
            return
        }
        let rate = scrolling || blinking
            ? CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            : CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        if let link {
            if link.preferredFrameRateRange != rate { link.preferredFrameRateRange = rate }
            return
        }
        let link = displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = rate
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick() {
        canvas.needsDisplay = true
        updateLink()
    }

    /// With the cog still (spinning switched off), nothing draws between blinks, so a timer wakes
    /// the item for the next one.
    private var eyeWake: Timer?
    private func wakeForEyes() {
        guard playingNow, !pillShowing, clock.lively else {
            eyeWake?.invalidate()
            eyeWake = nil
            return
        }
        let due = clock.nextEyeMovement
        guard due.isFinite, eyeWake == nil else { return }
        let timer = Timer(timeInterval: max(due - CACurrentMediaTime(), 0.05), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.eyeWake = nil
                self?.updateLink()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        eyeWake = timer
    }

    // MARK: Ticker

    private func tickerString(for track: Track) -> String {
        track.artist.isEmpty ? track.title : "\(track.title) · \(track.artist)"
    }

    /// A new song (or the ticker just switched on) starts a fresh pass.
    private func refreshTicker() {
        let key = tickerShown ? player.track.map { "\($0.id)\n\($0.title)\n\($0.artist)" } : nil
        guard key != tickerKey else { return }
        tickerKey = key
        tickerTextWidth = player.track.map { Ink.textWidth(tickerString(for: $0), font: Ink.titleFont) } ?? 0
        tickerStart = CACurrentMediaTime()
    }

    /// Where the text sits and how visible it is, `t` seconds into a pass: a pause to read the
    /// start, a scroll to the end, a pause there, then a fade back to the start, where it stays.
    private func tickerState(at now: CFTimeInterval) -> (offset: CGFloat, alpha: CGFloat, moving: Bool) {
        if let frozenTickerOffset { return (frozenTickerOffset, 1, false) }
        let overflow = tickerTextWidth - slotWidth
        guard tickerShown, overflow > 0.5, !reduceMotion else { return (0, 1, false) }
        let t = now - tickerStart
        let scroll = Double(overflow) / tickerSpeed + 0.4
        let scrolled = 1.2 + scroll, held = scrolled + 1.5, gone = held + 0.3, back = gone + 0.3
        func ease(_ x: Double) -> CGFloat {
            let x = min(max(x, 0), 1)
            return CGFloat(x * x * (3 - 2 * x))
        }
        switch t {
        case ..<1.2: return (0, 1, true)
        case ..<scrolled: return (overflow * ease((t - 1.2) / scroll), 1, true)
        case ..<held: return (overflow, 1, true)
        case ..<gone: return (overflow, 1 - ease((t - held) / 0.3), true)
        case ..<back: return (0, ease((t - gone) / 0.3), true)
        default: return (0, 1, false)
        }
    }

    /// The song in a slot left of the cog at `icon`. Text running past an edge fades out there rather
    /// than being cut off. The pill calls this too, to fade the ticker out from its own window.
    func drawTicker(beside icon: NSRect, ink: NSColor, fade pillFade: CGFloat = 1) {
        guard tickerShown, let track = player.track else { return }
        let state = tickerState(at: CACurrentMediaTime())
        let alpha = state.alpha * pillFade
        guard alpha > 0.01, let context = NSGraphicsContext.current?.cgContext else { return }
        var slot = NSRect(x: icon.minX - tickerGap - slotWidth, y: icon.minY, width: slotWidth, height: icon.height)
        let overflow = tickerTextWidth - slot.width
        // A song that runs past the slot fades out right up to the cog's own edge, so its last solid
        // letters keep the same small gap a song that fits has. (Scrolled to its end, it stops at the
        // slot's real edge, where the fade has gone.)
        if overflow > 0.5 { slot.size.width += textToIcon - cogClearance }
        let text = NSMutableAttributedString(string: track.title, attributes: [
            .font: Ink.titleFont, .foregroundColor: ink.withAlphaComponent(alpha),
        ])
        if !track.artist.isEmpty {
            text.append(NSAttributedString(string: " · \(track.artist)", attributes: [
                .font: Ink.titleFont, .foregroundColor: ink.withAlphaComponent(alpha * 0.6),
            ]))
        }
        context.saveGState()
        if overflow > 0.5 {
            let left = min(state.offset / fadeWidth, 1), right = min((overflow - state.offset) / cogSideFade, 1)
            if let mask = fadeMask(width: slot.width, left: left, right: right) {
                context.clip(to: slot, mask: mask)
            }
        }
        // Raised 1 pt from centred, which puts the baseline on the clock's and the other menu bar text.
        let font = Ink.titleFont
        let height = ceil(font.ascender - font.descender)
        text.draw(with: NSRect(x: slot.minX - state.offset, y: slot.midY - height / 2 + 1,
                               width: tickerTextWidth + 20, height: height),
                  options: [.usesLineFragmentOrigin])
        context.restoreGState()
    }

    /// A one-pixel-tall grey ramp to clip with: white shows, black hides. `left` and `right` say
    /// how strongly each edge fades (0 to 1), so a fade eases in as the text starts to move.
    private func fadeMask(width: CGFloat, left: CGFloat, right: CGFloat) -> CGImage? {
        let pixels = max(Int(ceil(width * 2)), 2)
        let leftFade = fadeWidth * 2, rightFade = cogSideFade * 2
        var bytes = [UInt8](repeating: 255, count: pixels)
        for i in 0..<pixels {
            let x = CGFloat(i) + 0.5
            let fromLeft = 1 - left * (1 - min(x / leftFade, 1))
            let fromRight = 1 - right * (1 - min((CGFloat(pixels) - x) / rightFade, 1))
            bytes[i] = UInt8((max(0, min(1, fromLeft, fromRight)) * 255).rounded())
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: pixels, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: pixels,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        // Look again before a click can land, so the menu never offers a stale "closed".
        if !player.canControl { player.refresh() }
        if canOpenPill { onHover?() }
    }

    override func mouseMoved(with event: NSEvent) {
        // Also opens it when music starts under a resting pointer (say, right after clicking play).
        if canOpenPill && !pillShowing { onHover?() }
    }

    override func mouseExited(with event: NSEvent) {
        if iconPressed {
            iconPressed = false
            canvas.needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return onMenu?() ?? () }
        iconPressed = true
        canvas.needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != iconPressed {
            iconPressed = inside
            canvas.needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard iconPressed else { return }
        iconPressed = false
        canvas.needsDisplay = true
        player.primaryAction()
    }

    override func rightMouseDown(with event: NSEvent) {
        onMenu?()
    }

    // MARK: Drawing

    private var iconRect: NSRect {
        NSRect(x: bounds.maxX - iconWidth, y: 0, width: iconWidth, height: bounds.height)
    }

    private func drawContent() {
        guard !pillShowing else { return }
        let ink = Ink.solid(effectiveAppearance)
        drawTicker(beside: iconRect, ink: ink)
        // Dimmed until Needle can talk to the music app.
        let connected = player.status == .ready || player.status == .idle
        Ink.drawCog(in: iconRect, angle: clock.angle(), playing: playingNow,
                    ink: connected ? ink : ink.withAlphaComponent(0.5), pressed: iconPressed, shape: player.iconShape,
                    look: clock.look())
    }

    /// What a click at the middle of the icon would land on, for the self-test.
    func iconHitDescription() -> String {
        guard let window, let content = window.contentView else { return "no window" }
        let inWindow = convert(NSPoint(x: iconRect.midX, y: iconRect.midY), to: nil)
        let hit = content.hitTest(content.convert(inWindow, from: nil))
        return hit.map { String(describing: type(of: $0)) } ?? "nothing"
    }

    /// For `--render`: the ticker held `tickerOffset` points in, and the width to match.
    func settleForRender(tickerOffset: CGFloat) {
        refreshTicker()
        frozenTickerOffset = min(tickerOffset, max(tickerTextWidth - slotWidth, 0))
        frame.size.width = restingLength
    }

    /// Draws into the current graphics context, for `--render`.
    func drawForRender() {
        drawContent()
    }
}
