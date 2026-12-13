import AppKit
import QuartzCore

/// The scrubber's window: a borderless panel lying over the menu bar, right edge on the status
/// item's right edge. It never resizes during the animation (the pill grows inside it), and it
/// ignores clicks while closing, so the item underneath can take a fresh hover straight away.
@MainActor
final class PillController {
    let view: PillView
    private let panel: NSPanel
    /// The status item's button frame on screen and the menu bar's appearance, read on every open.
    var anchor: (() -> (rect: NSRect, appearance: NSAppearance)?)?
    /// The pill window appeared (true) or went away (false).
    var onOpenChanged: ((Bool) -> Void)?
    private var hoverPoll: Timer?
    private var outsideSince: Date?

    init(player: Player, clock: CogClock) {
        view = PillView(player: player, clock: clock)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: PillView.fullWidth, height: 24),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)  // over the status items
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = view
        view.onClosing = { [weak self] in self?.panel.ignoresMouseEvents = true }
        view.onClosed = { [weak self] in self?.closed() }
    }

    var isShowing: Bool { panel.isVisible }

    /// Opens the pill, or keeps it open. `pinnedFor` holds it open whatever the pointer does (for
    /// `--demo` and the self-test).
    func open(pinnedFor seconds: TimeInterval? = nil) {
        guard let anchor = anchor?() else { return }
        panel.appearance = anchor.appearance
        view.appearance = anchor.appearance
        place(at: anchor.rect)
        panel.ignoresMouseEvents = false
        let appearing = !panel.isVisible
        view.expand(pinnedFor: seconds)
        if appearing {
            panel.displayIfNeeded()
            panel.orderFrontRegardless()
            onOpenChanged?(true)
        }
        outsideSince = nil
        startHoverPoll()
    }

    /// Closes it now, pinned or not (the right-click menu is opening, say).
    func dismiss() {
        view.collapse(force: true)
    }

    private func place(at rect: NSRect) {
        let frame = NSRect(x: rect.maxX - PillView.fullWidth, y: rect.minY, width: PillView.fullWidth, height: rect.height)
        if panel.frame != frame { panel.setFrame(frame, display: panel.isVisible) }
    }

    private func closed() {
        hoverPoll?.invalidate()
        hoverPoll = nil
        onOpenChanged?(false)
        panel.orderOut(nil)
    }

    /// Leaving is decided by where the pointer is rather than by tracking areas, which also miss
    /// exits when the pointer leaves fast across two windows. Outside for 0.4 s closes it.
    private func startHoverPoll() {
        guard hoverPoll == nil else { return }
        hoverPoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHover() }
        }
    }

    private func checkHover() {
        guard view.expanded else { return }
        if let anchor = anchor?() { place(at: anchor.rect) }  // follow the item if the menu bar shuffles
        if panel.frame.insetBy(dx: -3, dy: -4).contains(NSEvent.mouseLocation) {
            outsideSince = nil
        } else if let since = outsideSince {
            if Date().timeIntervalSince(since) > 0.4 { view.collapse() }
        } else {
            outsideSince = Date()
        }
    }

    /// For the self-test.
    var frameOnScreen: NSRect? { panel.isVisible ? panel.frame : nil }
}

/// The pill: a glass capsule that grows leftwards out of the cog, with the time and the wavy
/// progress line sliding out from under the cog as it goes. The cog rolls like a gear while the
/// line comes out (clockwise, as if it were paying the line out from underneath) and rolls back
/// as it goes in. Drag or swipe along the line to scrub; click the cog to play or pause.
@MainActor
final class PillView: NSView {
    let player: Player
    let clock: CogClock
    var onClosing: (() -> Void)?
    var onClosed: (() -> Void)?
    /// How far out the pill is, every frame.
    var onReveal: ((CGFloat) -> Void)?
    var onMenu: (() -> Void)?

    // Layout, in points, from the right edge.
    private static let edgePadding: CGFloat = 11
    private static let timeWidth: CGFloat = 30
    private static let timeGap: CGFloat = 7
    private static let waveWidth: CGFloat = 132
    private static let iconGap: CGFloat = 3
    static var fullWidth: CGFloat { edgePadding + timeWidth + timeGap + waveWidth + iconGap + Ink.iconWidth }

    // The wave, sized for the menu bar.
    private let amplitude: CGFloat = 2.3
    private let wavelength: CGFloat = 11
    private let lineWidth: CGFloat = 2
    /// How far the cog turns while the pill comes all the way out.
    private let rollTurns = 0.6

    private let glass = NSGlassEffectView()
    private let container = NSGlassEffectContainerView()
    private let canvas = Canvas()

    private(set) var expanded = false
    private(set) var reveal: CGFloat = 0
    private var velocity: CGFloat = 0
    private var wavePhase: Double = 0
    private var pinnedUntil: Date?
    private var scrubFraction: Double?
    private var scrolling = false
    private var scrollCommit: Timer?
    private var iconPressed = false
    private var overWave = false
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    // The wave's height eases between flat (0) and full (1) when playback stops or starts.
    private var ampFrom: Double = 0
    private var ampTo: Double = 0
    private var ampStart = Date.distantPast

    init(player: Player, clock: CogClock) {
        self.player = player
        self.clock = clock
        super.init(frame: NSRect(x: 0, y: 0, width: Self.fullWidth, height: 24))
        container.contentView = glass
        addSubview(container)
        canvas.frame = bounds
        canvas.autoresizingMask = [.width, .height]
        canvas.draw = { [weak self] in self?.drawContent() }
        addSubview(canvas)
        let start: Double = waving ? 1 : 0
        ampFrom = start
        ampTo = start
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    // MARK: State

    private var playingNow: Bool { player.isPlaying && player.status == .ready }
    private var isReady: Bool { player.status == .ready && (player.track?.duration ?? 0) > 0 }
    private var waving: Bool { playingNow && scrubFraction == nil }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func playerChanged() {
        let target = waving ? 1.0 : 0.0
        if target != ampTo {
            ampFrom = amp(at: Date())
            ampTo = target
            ampStart = Date()
        }
        canvas.needsDisplay = true
    }

    // MARK: Opening and closing

    func expand(pinnedFor seconds: TimeInterval? = nil) {
        if let seconds { pinnedUntil = Date().addingTimeInterval(seconds) }
        if !expanded {
            expanded = true
            if reveal == 0 {
                wavePhase = 0
                layoutGlass()
            }
        }
        startLink()
    }

    func collapse(force: Bool = false) {
        guard expanded else { return }
        if !force {
            guard scrubFraction == nil, !scrolling else { return }
            if let pinnedUntil, pinnedUntil > Date() { return }
        }
        if let fraction = scrubFraction, let track = player.track {
            player.seek(to: fraction * track.duration)
        }
        scrubFraction = nil
        scrolling = false
        player.scrubPosition = nil
        pinnedUntil = nil
        expanded = false
        overWave = false
        iconPressed = false
        onClosing?()
        if reduceMotion {
            reveal = 0
            velocity = 0
        }
        startLink()
    }

    // MARK: Frames

    private func startLink() {
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        lastFrame = CACurrentMediaTime()
    }

    @objc private func frame(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrame, 1.0 / 240), 1.0 / 20)
        lastFrame = now

        // A gently springy pill out, a firm one back in. With Reduce Motion it just appears.
        let target: CGFloat = expanded ? 1 : 0
        if reduceMotion {
            reveal = target
            velocity = 0
        } else {
            let (stiffness, damping): (CGFloat, CGFloat) = expanded ? (180, 22) : (300, 35)
            velocity += (stiffness * (target - reveal) - damping * velocity) * CGFloat(dt)
            reveal += velocity * CGFloat(dt)
            if abs(target - reveal) < 0.002, abs(velocity) < 0.05 {
                reveal = target
                velocity = 0
            }
        }

        // The line travels towards the handle at about the cog's rim speed.
        if playingNow, !reduceMotion {
            wavePhase -= abs(CogClock.rate) * Double(Ink.cogRadius / wavelength) * 2 * .pi * dt
        }

        layoutGlass()
        canvas.needsDisplay = true
        onReveal?(max(reveal, 0))

        if !expanded && reveal <= 0.001 {
            reveal = 0
            velocity = 0
            link.invalidate()
            self.link = nil
            onClosed?()
        }
    }

    // MARK: Geometry (all from the right edge)

    /// The glass capsule: a circle behind the cog that stretches left as `reveal` grows.
    var pillRect: NSRect {
        let height = min(bounds.height - 2, 22)
        let grown = min(max(reveal, 0), 1)
        let width = Ink.iconWidth + grown * (bounds.width - Ink.iconWidth)
        return NSRect(x: bounds.maxX - width, y: (bounds.height - height) / 2, width: width, height: height)
    }

    /// The container makes its glass fill it, so it's the container that grows.
    private func layoutGlass() {
        let pill = pillRect
        container.frame = pill
        glass.frame = container.bounds
        glass.cornerRadius = pill.height / 2
        container.isHidden = reveal < 0.02
    }

    private var iconRect: NSRect {
        NSRect(x: bounds.maxX - Ink.iconWidth, y: 0, width: Ink.iconWidth, height: bounds.height)
    }

    /// While the pill grows, the time and line sit pushed right, under the cog, and slide out with it.
    private var contentSlide: CGFloat {
        (1 - min(max(reveal, 0), 1)) * (bounds.width - Ink.iconWidth - Self.iconGap - Self.edgePadding)
    }

    private var waveRect: NSRect {
        let right = iconRect.minX - Self.iconGap + contentSlide
        return NSRect(x: right - Self.waveWidth, y: 0, width: Self.waveWidth, height: bounds.height)
    }

    private var timeRect: NSRect {
        NSRect(x: waveRect.minX - Self.timeGap - Self.timeWidth, y: 0, width: Self.timeWidth, height: bounds.height)
    }

    private func fraction(at x: CGFloat) -> Double {
        let inset: CGFloat = 2
        return Double(min(max((x - waveRect.minX - inset) / (waveRect.width - inset * 2), 0), 1))
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let over = expanded && isReady && reveal > 0.9 && point.x >= waveRect.minX - 4 && point.x < iconRect.minX
        if over != overWave {
            overWave = over
            canvas.needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if overWave {
            overWave = false
            canvas.needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return onMenu?() ?? () }
        let point = convert(event.locationInWindow, from: nil)
        if iconRect.contains(point) {
            iconPressed = true
        } else if expanded, reveal > 0.6, isReady, let track = player.track, point.x >= waveRect.minX - 6 {
            scrubFraction = fraction(at: point.x)
            player.scrubPosition = scrubFraction! * track.duration
            playerChanged()
        }
        canvas.needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if scrubFraction != nil, let track = player.track {
            scrubFraction = fraction(at: point.x)
            player.scrubPosition = scrubFraction! * track.duration
        } else if iconPressed != iconRect.contains(point) {
            iconPressed.toggle()
        }
        canvas.needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let fraction = scrubFraction, let track = player.track {
            scrubFraction = nil
            player.scrubPosition = nil
            player.seek(to: fraction * track.duration)
            playerChanged()
        } else if iconPressed {
            iconPressed = false
            if iconRect.contains(point) { player.primaryAction() }
        }
        canvas.needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        onMenu?()
    }

    /// A sideways swipe on the line scrubs too: it previews like a drag, then seeks once the
    /// fingers stop.
    override func scrollWheel(with event: NSEvent) {
        guard expanded, isReady, let track = player.track else { return }
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let seconds: Double
        if event.hasPreciseScrollingDeltas {
            guard abs(dx) > abs(dy) else { return }
            // Fingers moving right means forward, whichever way scrolling is set to go.
            let fingersRight = event.isDirectionInvertedFromDevice ? dx : -dx
            seconds = Double(fingersRight) * 0.12
        } else {
            seconds = Double(dy) * 5  // a mouse wheel: 5 seconds a notch
        }
        let current = scrubFraction ?? player.fraction(at: Date())
        scrubFraction = min(max(current + seconds / track.duration, 0), 1)
        player.scrubPosition = scrubFraction! * track.duration
        scrolling = true
        playerChanged()
        scrollCommit?.invalidate()
        scrollCommit = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.commitScroll() }
        }
    }

    private func commitScroll() {
        guard scrolling, let fraction = scrubFraction, let track = player.track else { return }
        scrolling = false
        scrubFraction = nil
        player.scrubPosition = nil
        player.seek(to: fraction * track.duration)
        playerChanged()
    }

    // MARK: Drawing

    private func amp(at date: Date) -> Double {
        let t = min(max(date.timeIntervalSince(ampStart) / 0.45, 0), 1)
        return ampFrom + (ampTo - ampFrom) * t * t * (3 - 2 * t)
    }

    private func accent() -> NSColor {
        player.albumColour ? player.palette.menuBarAccent(dark: Ink.isDark(effectiveAppearance)) : Ink.solid(effectiveAppearance)
    }

    /// The cog's angle: the shared spin plus the roll that pays the line out.
    private var cogAngle: Double {
        clock.angle() - Double(max(reveal, 0)) * rollTurns * 2 * .pi
    }

    private func drawContent() {
        let now = Date()
        let ink = Ink.solid(effectiveAppearance)
        let shown = min(max(reveal, 0), 1)

        if shown > 0.01, isReady {
            // The time and line slide out from under the cog, clipped to the capsule.
            NSGraphicsContext.saveGraphicsState()
            let pill = pillRect
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).addClip()
            NSBezierPath(rect: NSRect(x: pill.minX, y: pill.minY, width: iconRect.minX + 2 - pill.minX, height: pill.height)).addClip()
            let t = min(max((shown - 0.6) / 0.4, 0), 1)  // the time fades in once the line is nearly out
            drawTime(ink: ink, alpha: t * t * (3 - 2 * t), now: now)
            drawWave(ink: ink, alpha: min(1, shown * 2.5), grown: shown, now: now)
            NSGraphicsContext.restoreGraphicsState()
        }

        Ink.drawCog(in: iconRect, angle: cogAngle, playing: playingNow, ink: ink, pressed: iconPressed)
    }

    private func drawTime(ink: NSColor, alpha: CGFloat, now: Date) {
        guard alpha > 0 else { return }
        let seconds = player.scrubPosition ?? player.position(at: now)
        let color = scrubFraction != nil ? accent() : ink
        Ink.drawText(Ink.format(seconds), in: timeRect, font: Ink.timeFont,
                     color: color.withAlphaComponent(color.alphaComponent * alpha), align: .right)
    }

    private func drawWave(ink: NSColor, alpha: CGFloat, grown: CGFloat, now: Date) {
        let color = accent().withAlphaComponent(alpha)
        let rail = ink.withAlphaComponent(0.35 * alpha)  // still to play: dimmer, so progress reads at a glance
        let mid = bounds.midY
        let inset: CGFloat = 2
        let start = waveRect.minX + inset, end = waveRect.maxX - inset
        let fraction = scrubFraction ?? player.fraction(at: now)
        let x = start + (end - start) * CGFloat(fraction)
        let active = scrubFraction != nil
        let thumbWidth: CGFloat = active ? 3 : 2.5
        let thumbHeight: CGFloat = active || overWave ? 15 : 12
        let gap: CGFloat = 3

        // Played: a wave, flat while it's still coming out, tapered at both ends.
        let waveEnd = x - gap - thumbWidth / 2
        if waveEnd > start {
            let height = amplitude * CGFloat(amp(at: now)) * grown * grown
            let wave = NSBezierPath()
            var px = start
            while true {
                let taper = max(min(1, (px - start) / 6, (waveEnd - px) / 6), 0)
                let local = Double((px - waveRect.minX) / wavelength) * 2 * .pi
                let y = mid + height * taper * CGFloat(sin(local + wavePhase))
                px == start ? wave.move(to: NSPoint(x: px, y: y)) : wave.line(to: NSPoint(x: px, y: y))
                if px >= waveEnd { break }
                px = min(px + 1, waveEnd)
            }
            wave.lineWidth = lineWidth
            wave.lineCapStyle = .round
            wave.lineJoinStyle = .round
            color.setStroke()
            wave.stroke()
        }

        // Still to play: a flat rail ending in a stop dot.
        let railStart = x + gap + thumbWidth / 2
        if railStart < end {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: railStart, y: mid))
            line.line(to: NSPoint(x: end, y: mid))
            line.lineWidth = lineWidth
            line.lineCapStyle = .round
            rail.setStroke()
            line.stroke()
        }
        if end - x > 8 {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: end - 1.25, y: mid - 1.25, width: 2.5, height: 2.5)).fill()
        }

        // The handle: a slim upright bar.
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x - thumbWidth / 2, y: mid - thumbHeight / 2, width: thumbWidth, height: thumbHeight),
                     xRadius: thumbWidth / 2, yRadius: thumbWidth / 2).fill()
    }

    // MARK: Render support

    /// For `--render`: a frozen frame part-way out, without animating.
    func settle(reveal: CGFloat, scrubbing fraction: Double? = nil) {
        expanded = reveal > 0
        self.reveal = reveal
        wavePhase = 1.2
        scrubFraction = fraction
        let target = waving ? 1.0 : 0.0
        ampFrom = target
        ampTo = target
    }

    func drawForRender() {
        drawContent()
    }
}
