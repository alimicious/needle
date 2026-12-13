import AppKit
import SwiftUI

/// A small glass card that drops in under the menu bar when a new song starts (the New songs tile in
/// Settings), or on ⌃⌥⇧N: the cover, the title and the artist. It stays about three seconds, longer while
/// the pointer is on it, and a click on it brings the music app forward.
@MainActor
final class SongCard: NSObject {
    static let size = NSSize(width: 290, height: 58)
    private static let radius: CGFloat = 18

    private let panel: GlassPanel
    private var hideTimer: Timer?
    private var hoverPoll: Timer?
    private var shownAt = Date.distantPast
    /// The status item's frame on screen, to hang the card under it.
    var anchor: (() -> NSRect?)?
    var onClick: (() -> Void)?

    init(player: Player) {
        let host = NSHostingView(rootView: SongCardView(player: player))
        host.frame = NSRect(origin: .zero, size: Self.size)
        let surface = GlassKit.surface(host, cornerRadius: Self.radius)
        surface.frame = NSRect(origin: .zero, size: Self.size)
        panel = GlassPanel(contentView: surface, size: Self.size)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.alphaValue = 0
        super.init()
        host.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
    }

    @objc private func clicked() {
        onClick?()
        hide()
    }

    var isShowing: Bool { panel.isVisible && panel.alphaValue > 0 }

    func show() {
        guard let item = anchor?(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(item) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let x = min(max(item.maxX + 8 - Self.size.width, visible.minX + 8), visible.maxX - Self.size.width - 8)
        // Hung from the menu bar's bottom edge (the icon sits in the middle of a taller bar).
        let y = min(item.minY, visible.maxY) - 8 - Self.size.height
        let frame = NSRect(x: x, y: y, width: Self.size.width, height: Self.size.height)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !isShowing {
            panel.setFrame(reduceMotion ? frame : frame.offsetBy(dx: 0, dy: 8), display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.15 : 0.32
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = 1
        }
        shownAt = Date()
        scheduleHide(after: 3.2)
        startHoverPoll()
    }

    /// Stays while the pointer is on it, then goes a moment after it leaves.
    private func startHoverPoll() {
        guard hoverPoll == nil else { return }
        hoverPoll = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShowing else { return }
                if self.panel.frame.contains(NSEvent.mouseLocation) { self.scheduleHide(after: 1.2) }
            }
        }
    }

    private func scheduleHide(after seconds: TimeInterval) {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    func hide() {
        hideTimer?.invalidate()
        hideTimer = nil
        hoverPoll?.invalidate()
        hoverPoll = nil
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.panel.alphaValue == 0 else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    /// For the self-test.
    var frameOnScreen: NSRect? { panel.isVisible ? panel.frame : nil }
}

struct SongCardView: View {
    @ObservedObject var player: Player

    var body: some View {
        HStack(spacing: 11) {
            ArtTile(artwork: player.artwork, size: 42, radius: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(player.track?.title ?? "")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                Text(player.track?.artist ?? "")
                    .font(.system(size: 12, weight: .regular, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.trailing, 6)
        .frame(width: SongCard.size.width, height: SongCard.size.height)
        .contentShape(Rectangle())
    }
}

/// The album art as a rounded square, or a note while there's none. The menu header and the card
/// share it.
struct ArtTile: View {
    let artwork: NSImage?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            Rectangle().fill(.quaternary)
            if let artwork {
                Image(nsImage: artwork).resizable().interpolation(.high).scaledToFill()
            } else {
                Image(systemName: "music.note").font(.system(size: size * 0.36, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(tile)
        .overlay(tile.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
    }
}
