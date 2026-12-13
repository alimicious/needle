import AppKit
import Combine
import SwiftUI

/// Owns the status item. There's no panel: hovering opens the scrubber pill over the item, which
/// widens behind it so the icons to its left move out of the way, and right-click opens a menu
/// headed by the song, with connecting and a Settings submenu.
@MainActor
final class StatusController: NSObject {
    let player: Player
    let strip: MenuBarStrip
    let pill: PillController
    let updates = Updates()
    private let clock = CogClock()
    /// True while the right-click menu is up, so an update never relaunches under it.
    private var menuOpen = false
    /// True while the pill is coming out or out: the item is as wide as the pill.
    private var makingRoom = false
    private let item = NSStatusBar.system.statusItem(withLength: Ink.iconWidth)
    private var subscriptions: Set<AnyCancellable> = []

    init(player: Player) {
        self.player = player
        strip = MenuBarStrip(player: player, clock: clock)
        pill = PillController(player: player, clock: clock)
        super.init()

        if let button = item.button {
            // The strip draws everything, but an empty button collapses to zero height, which would
            // hide the strip and swallow its clicks. A blank image keeps it the menu bar's height.
            button.image = NSImage(size: NSSize(width: 1, height: NSStatusBar.system.thickness))
            button.imagePosition = .imageOnly
            button.title = ""
            strip.frame = button.bounds
            button.addSubview(strip)
        }
        item.length = strip.restingLength
        strip.onLength = { [weak self] _ in self?.updateLength() }
        strip.onHover = { [weak self] in self?.pill.open() }
        strip.onMenu = { [weak self] in self?.showMenu() }

        pill.anchor = { [weak self] in
            guard let button = self?.item.button, let window = button.window else { return nil }
            return (window.convertToScreen(button.convert(button.bounds, to: nil)), button.effectiveAppearance)
        }
        pill.restingWidth = { [weak self] in self?.strip.restingLength ?? Ink.iconWidth }
        pill.onOpenChanged = { [weak self] open in
            guard let self else { return }
            self.strip.pillShowing = open
            open ? self.player.beginWatching() : self.player.endWatching()
        }
        pill.onRoomChanged = { [weak self] room in
            self?.makingRoom = room
            self?.updateLength()
        }
        pill.view.drawUnder = { [weak self] icon, ink, fade in
            self?.strip.drawTicker(beside: icon, ink: ink, fade: fade)
        }
        pill.view.onMenu = { [weak self] in self?.showMenu() }
        updates.canInstallNow = { [weak self] in
            guard let self else { return true }
            return !self.strip.pillShowing && !self.menuOpen
        }

        player.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.playerChanged() }
            }
            .store(in: &subscriptions)
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.playerChanged() }
            }
            .store(in: &subscriptions)
        playerChanged()
    }

    /// The item's width: the cog and ticker at rest, the pill's width while the pill is out, so the
    /// menu bar slides the icons on the left out of its way (and back as it goes in).
    private func updateLength() {
        let length = makingRoom ? max(strip.restingLength, PillView.fullWidth) : strip.restingLength
        if item.length != length { item.length = length }
    }

    private func playerChanged() {
        let playing = player.isPlaying && player.status == .ready
        clock.setRunning(playing && player.spinIcon && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        strip.playerChanged()
        pill.view.playerChanged()
    }

    // MARK: Right-click menu

    /// If the pill is out it stays out under the menu (the menu hangs from it, the way a menu hangs
    /// from its item), and closes as usual once the pointer is elsewhere.
    private func showMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // The song, or what's needed before there can be one.
        if player.status == .ready, player.track != nil {
            let header = NSMenuItem()
            let hosting = NSHostingView(rootView: MenuHeader(player: player))
            hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
            header.view = hosting
            menu.addItem(header)
            menu.addItem(.separator())
        }
        switch player.status {
        case .needsPermission:
            add(to: menu, "Connect to Spotify…", #selector(connect), symbol: "link")
            menu.addItem(.separator())
        case .denied:
            add(to: menu, "Allow Needle in System Settings…", #selector(openAutomationSettings), symbol: "lock.open")
            menu.addItem(.separator())
        case .notRunning:
            add(to: menu, "Open Spotify", #selector(showSpotify), symbol: "arrow.up.forward.app")
            menu.addItem(.separator())
        case .idle, .ready:
            break
        }

        let canControl = player.status == .ready || player.status == .idle
        add(to: menu, player.isPlaying ? "Pause" : "Play", #selector(playPause),
            symbol: player.isPlaying ? "pause.fill" : "play.fill", enabled: canControl)
        add(to: menu, "Next", #selector(nextTrack), symbol: "forward.fill", enabled: canControl)
        add(to: menu, "Previous", #selector(previousTrack), symbol: "backward.fill", enabled: canControl)
        menu.addItem(.separator())
        if player.status != .notRunning {
            add(to: menu, "Show Spotify", #selector(showSpotify), symbol: "arrow.up.forward.app")
        }

        if case .ready(let version) = updates.state {
            add(to: menu, "Install Needle \(version) and Relaunch", #selector(installUpdate), symbol: "arrow.down.circle")
        }
        let settings = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.submenu = settingsMenu()
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Needle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        item.menu = menu
        menuOpen = true
        item.button?.performClick(nil)  // returns once the menu closes
        menuOpen = false
        item.menu = nil
    }

    private func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        toggle(in: menu, "Show Song in Menu Bar", #selector(toggleTitle), on: player.titleInMenuBar)
        toggle(in: menu, "Spin Icon While Playing", #selector(toggleSpin), on: player.spinIcon)
        let shapes = NSMenuItem(title: "Icon Shape", action: nil, keyEquivalent: "")
        shapes.submenu = shapeMenu()
        menu.addItem(shapes)
        toggle(in: menu, "Colour Line from Album Art", #selector(toggleColour), on: player.albumColour)
        toggle(in: menu, "Launch at Login", #selector(toggleLaunchAtLogin), on: player.launchesAtLogin)
        toggle(in: menu, "Update Automatically", #selector(toggleAutomaticUpdates), on: updates.automatic)
        menu.addItem(.separator())

        let access: String
        switch player.status {
        case .needsPermission: access = "Spotify access: not connected"
        case .denied: access = "Spotify access: turned off"
        case .notRunning: access = "Spotify access: Spotify is closed"
        case .idle, .ready: access = "Spotify access: connected"
        }
        menu.addItem(withTitle: access, action: nil, keyEquivalent: "").isEnabled = false
        if player.status == .needsPermission {
            add(to: menu, "Connect to Spotify…", #selector(connect))
        }
        add(to: menu, "Open Automation Settings…", #selector(openAutomationSettings))
        menu.addItem(.separator())
        let version = Updater.currentVersion
        let line: String
        switch updates.state {
        case .idle: line = "Needle \(version)"
        case .upToDate: line = "Needle \(version) · up to date"
        case .checking: line = "Needle \(version) · checking for updates…"
        case .downloading(let next): line = "Downloading Needle \(next)…"
        case .ready(let next): line = "Needle \(next) is ready to install"
        case .installing: line = "Installing the update…"
        case .failed: line = "Needle \(version) · the last update check failed"
        }
        menu.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
        let busy: Bool
        switch updates.state {
        case .checking, .downloading, .installing: busy = true
        default: busy = false
        }
        add(to: menu, "Check for Updates…", #selector(checkForUpdates), enabled: !busy)
        return menu
    }

    /// One entry per shape, each with its outline, the current one ticked.
    private func shapeMenu() -> NSMenu {
        let menu = NSMenu()
        for shape in IconShape.allCases {
            let entry = menu.addItem(withTitle: shape.title, action: #selector(pickShape(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = shape.rawValue
            entry.image = MenuIcon.shape(shape)
            entry.state = shape == player.iconShape ? .on : .off
        }
        return menu
    }

    private func add(to menu: NSMenu, _ title: String, _ action: Selector, symbol: String? = nil, enabled: Bool = true) {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.isEnabled = enabled
        if let symbol { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    private func toggle(in menu: NSMenu, _ title: String, _ action: Selector, on: Bool) {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.state = on ? .on : .off
    }

    @objc private func connect() { player.requestPermission() }
    @objc private func openAutomationSettings() { player.openAutomationSettings() }
    @objc private func playPause() { player.playPause() }
    @objc private func nextTrack() { player.next() }
    @objc private func previousTrack() { player.previous() }
    @objc private func showSpotify() { player.openSpotify() }
    @objc private func toggleTitle() { player.titleInMenuBar.toggle() }
    @objc private func toggleSpin() { player.spinIcon.toggle() }
    @objc private func pickShape(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let shape = IconShape(rawValue: raw) { player.iconShape = shape }
    }
    @objc private func toggleColour() { player.albumColour.toggle() }
    @objc private func toggleLaunchAtLogin() { player.toggleLaunchAtLogin() }
    @objc private func toggleAutomaticUpdates() { updates.automatic.toggle() }
    @objc private func checkForUpdates() { Task { await updates.check(userInitiated: true) } }
    @objc private func installUpdate() { updates.install() }

    // MARK: Debug

    /// `--demo [seconds]`: holds the scrubber open, for screenshots.
    func demo(seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in pill.open(pinnedFor: seconds) }
    }

    /// `--menu-demo [seconds]`: opens the right-click menu for a while, for screenshots, then quits.
    func menuDemo(seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
            let close = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.item.menu?.cancelTracking() }
            }
            RunLoop.main.add(close, forMode: .common)
            showMenu()
            NSApp.terminate(nil)
        }
    }

    /// `--selftest [file]`: checks where clicks land, then opens the scrubber and samples the item
    /// and the pill 30 times a second until it has closed again: the item should widen and shrink
    /// back while the pill's right edge never moves. Then quits.
    func selfTest(output: String?) {
        var lines: [String] = []
        func report(_ line: String) {
            print(line)
            lines.append(line)
        }
        func itemRect() -> NSRect? {
            item.button.flatMap { b in b.window.map { $0.convertToScreen(b.convert(b.bounds, to: nil)) } }
        }
        func describe(_ rect: NSRect?) -> String {
            rect.map { String(format: "x %7.1f w %6.1f right %7.1f", $0.minX, $0.width, $0.maxX) } ?? "none"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            report("item at rest: \(describe(itemRect())) length \(item.length)")
            report("a click on the icon lands on: \(strip.iconHitDescription())")
            report("status: \(player.status) playing: \(player.isPlaying) spinning: \(clock.running)")
            if let track = player.track {
                report("track: \(track.title) — \(track.artist) | \(Ink.format(player.position(at: Date()))) / \(Ink.format(track.duration))")
            }
            pill.open(pinnedFor: 1.2)
            let start = Date()
            let sampler = Timer(timeInterval: 1.0 / 30, repeats: true) { [self] timer in
                MainActor.assumeIsolated {
                    let t = Date().timeIntervalSince(start)
                    report(String(format: "t %4.2f  item %@  pill %@  reveal %.2f  item draws %@", t,
                                  describe(itemRect()), describe(pill.frameOnScreen), pill.view.reveal,
                                  strip.pillShowing ? "nothing" : "itself"))
                    if t > 3.4 {
                        timer.invalidate()
                        if let output { try? (lines.joined(separator: "\n") + "\n").write(toFile: output, atomically: true, encoding: .utf8) }
                        NSApp.terminate(nil)
                    }
                }
            }
            RunLoop.main.add(sampler, forMode: .common)
        }
    }
}

/// The top of the right-click menu: the album art as a rounded square, the title and the artist.
struct MenuHeader: View {
    @ObservedObject var player: Player

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 11) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let artwork = player.artwork {
                    Image(nsImage: artwork).resizable().interpolation(.high).scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.system(size: 16, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(tile)
            .overlay(tile.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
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
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(width: 260)
    }
}
