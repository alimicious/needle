import AppKit
import Combine
import SwiftUI

/// Owns the status item. There's no panel: hovering opens the scrubber pill over the item, which
/// widens behind it so the icons to its left move out of the way, and right-click opens a menu
/// headed by the song, with volume, shuffle and repeat, connecting and a Settings submenu. It also
/// owns the new-song card and the keyboard shortcuts.
@MainActor
final class StatusController: NSObject {
    let player: Player
    let strip: MenuBarStrip
    let pill: PillController
    let updates = Updates()
    let songCard: SongCard
    private let hotKeys = HotKeys()
    private let clock = CogClock()
    /// True while the right-click menu is up, so an update never relaunches under it.
    private var menuOpen = false
    /// True while the pill is coming out or out: the item is as wide as the pill.
    private var makingRoom = false
    private let item = NSStatusBar.system.statusItem(withLength: Ink.capWidth)
    private var subscriptions: Set<AnyCancellable> = []

    init(player: Player) {
        self.player = player
        strip = MenuBarStrip(player: player, clock: clock)
        pill = PillController(player: player, clock: clock)
        songCard = SongCard(player: player)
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
        pill.restingWidth = { [weak self] in self?.strip.restingLength ?? Ink.capWidth }
        pill.onOpenChanged = { [weak self] open in
            guard let self else { return }
            self.strip.pillShowing = open
            self.readyForRoom = false
            open ? self.player.beginWatching() : self.player.endWatching()
            guard open else { return }
            // Make room a frame later, once the item is blank on screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { [weak self] in
                guard let self, self.strip.pillShowing else { return }
                self.readyForRoom = true
                self.updateLength()
            }
        }
        pill.onRoomChanged = { [weak self] room in
            self?.makingRoom = room
            self?.updateLength()
        }
        pill.view.drawUnder = { [weak self] icon, ink, fade in
            self?.strip.drawTicker(beside: icon, ink: ink, fade: fade)
        }
        pill.view.onMenu = { [weak self] in self?.showMenu() }
        songCard.anchor = { [weak self] in
            guard let button = self?.item.button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
        songCard.onClick = { [weak self] in self?.player.openApp() }
        player.onSongStarted = { [weak self] in
            guard let self, self.player.announceSongs, !self.strip.pillShowing, !self.menuOpen else { return }
            self.songCard.show()
        }
        hotKeys.onAction = { [weak self] action in self?.perform(action) }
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
    ///
    /// It widens only once the item has stopped drawing. On a width change macOS shows the item at
    /// its old place at the new width, then slides it over in about a third of a second (the app's
    /// own frame settles at once; the slide is the compositor's, and moving the window yourself
    /// doesn't stop it). So anything the item draws jumps right and slides back. Widening as soon
    /// as the pill asked did that whenever a second hover event came before the hand-over.
    private func updateLength() {
        let room = PillView.fullWidth - PillView.overhang(for: player.iconShape)
        let length = makingRoom && readyForRoom ? max(strip.restingLength, room) : strip.restingLength
        guard item.length != length else { return }
        lengthChanged?(item.length, length, !strip.pillShowing)
        item.length = length
    }

    /// The item has been blank on screen for a frame, under the pill: it may widen now.
    private var readyForRoom = false

    /// For `--hover-test`: old length, new length, and whether the item was drawing the cog then.
    private var lengthChanged: ((CGFloat, CGFloat, Bool) -> Void)?

    private func playerChanged() {
        let playing = player.isPlaying && player.status == .ready
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        clock.setRunning(playing && player.spinIcon && !reduceMotion)
        clock.lively = player.blinks && !reduceMotion
        strip.playerChanged()
        pill.view.playerChanged()
        hotKeys.setEnabled(player.shortcuts)
    }

    /// A keyboard shortcut. Skipping shows the scrubber for a moment, so the jump can be seen.
    private func perform(_ action: HotKeys.Action) {
        switch action {
        case .playPause:
            player.primaryAction()
        case .back, .forward:
            guard player.canControl, let track = player.track else { return }
            player.skip(by: action == .back ? -10 : 10)
            if player.status == .ready, track.duration > 0, !menuOpen { pill.open(pinnedFor: 1.5) }
        case .showSong:
            if player.track != nil, !menuOpen { songCard.show() }
        }
    }

    // MARK: Right-click menu

    /// If the pill is out it stays out under the menu (the menu hangs from it, the way a menu hangs
    /// from its item), and closes as usual once the pointer is elsewhere.
    private func showMenu() {
        if !player.canControl { player.refresh() }  // in case the pointer never passed over the icon
        let menu = NSMenu()
        menu.autoenablesItems = false

        // The song, or what's needed before there can be one.
        let app = player.source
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
            add(to: menu, "Connect to \(app.name)…", #selector(connect), symbol: "link")
            menu.addItem(.separator())
        case .denied:
            add(to: menu, "Allow Needle in System Settings…", #selector(openAutomationSettings), symbol: "lock.open")
            menu.addItem(.separator())
        case .notRunning:
            if app.isInstalled {
                add(to: menu, "Open \(app.appName)", #selector(showApp), symbol: "arrow.up.forward.app")
            }
            // Spotify in a browser looks like Spotify but can't be reached: say so, and where the app is.
            let spotify = Source.spotify
            if player.sourceChoice != .music {
                if !spotify.isInstalled {
                    add(to: menu, "Get the Spotify App…", #selector(getSpotify), symbol: "arrow.down.circle")
                }
                if !spotify.isInstalled || spotify.webAppRunning {
                    menu.addItem(withTitle: "Needle can't control Spotify in a browser", action: nil, keyEquivalent: "").isEnabled = false
                }
            }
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

        // The app's own volume, shuffle and repeat, and the song to share.
        if canControl, let volume = player.volume {
            let row = NSMenuItem()
            let slider = VolumeRow(volume: volume)
            slider.onChange = { [weak self] value in self?.player.setVolume(value) }
            row.view = slider
            menu.addItem(row)
        }
        toggle(in: menu, "Shuffle", #selector(toggleShuffle), on: player.shuffle, symbol: "shuffle", enabled: canControl)
        toggle(in: menu, "Repeat", #selector(toggleRepeat), on: player.repeating, symbol: "repeat", enabled: canControl)
        if let track = player.track {
            let link = player.songLink != nil
            add(to: menu, link ? "Copy Song Link" : "Copy Song Name", #selector(copySong),
                symbol: link ? "link" : "doc.on.doc", enabled: !track.title.isEmpty)
        }
        menu.addItem(.separator())
        if player.status != .notRunning {
            add(to: menu, "Show \(app.appName)", #selector(showApp), symbol: "arrow.up.forward.app")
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
        let apps = NSMenuItem(title: "Music App", action: nil, keyEquivalent: "")
        apps.submenu = sourceMenu()
        menu.addItem(apps)
        menu.addItem(.separator())
        toggle(in: menu, "Show Song in Menu Bar", #selector(toggleTitle), on: player.titleInMenuBar)
        toggle(in: menu, "Show New Songs", #selector(toggleAnnounce), on: player.announceSongs)
        toggle(in: menu, "Spin Icon While Playing", #selector(toggleSpin), on: player.spinIcon)
        toggle(in: menu, "Blink Now and Then", #selector(toggleBlinks), on: player.blinks)
        let shapes = NSMenuItem(title: "Icon Shape", action: nil, keyEquivalent: "")
        shapes.submenu = shapeMenu()
        menu.addItem(shapes)
        toggle(in: menu, "Colour Line from Album Art", #selector(toggleColour), on: player.albumColour)
        let keys = NSMenuItem(title: "Keyboard Shortcuts", action: nil, keyEquivalent: "")
        keys.submenu = shortcutMenu()
        menu.addItem(keys)
        toggle(in: menu, "Launch at Login", #selector(toggleLaunchAtLogin), on: player.launchesAtLogin)
        toggle(in: menu, "Update Automatically", #selector(toggleAutomaticUpdates), on: updates.automatic)
        menu.addItem(.separator())

        let app = player.source
        let access: String
        switch player.status {
        case .needsPermission: access = "\(app.name) access: not connected"
        case .denied: access = "\(app.name) access: turned off"
        case .notRunning: access = app.isInstalled ? "\(app.name) access: \(app.appName) is closed" : "\(app.name) access: app not installed"
        case .idle, .ready: access = "\(app.name) access: connected"
        }
        menu.addItem(withTitle: access, action: nil, keyEquivalent: "").isEnabled = false
        if player.status == .needsPermission {
            add(to: menu, "Connect to \(app.name)…", #selector(connect))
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

    /// Whichever is playing, or always one app.
    private func sourceMenu() -> NSMenu {
        let menu = NSMenu()
        for choice in SourceChoice.allCases {
            let entry = menu.addItem(withTitle: choice.title, action: #selector(pickSource(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = choice.rawValue
            entry.state = choice == player.sourceChoice ? .on : .off
            if choice == .automatic { menu.addItem(.separator()) }
        }
        return menu
    }

    /// The switch, then each shortcut with its keys (listed, not clickable).
    private func shortcutMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        toggle(in: menu, "Use Keyboard Shortcuts", #selector(toggleShortcuts), on: player.shortcuts)
        menu.addItem(.separator())
        for action in HotKeys.Action.allCases {
            let entry = menu.addItem(withTitle: action.title, action: nil, keyEquivalent: action.keyEquivalent)
            entry.keyEquivalentModifierMask = HotKeys.modifierFlags
            entry.isEnabled = false
        }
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

    private func toggle(in menu: NSMenu, _ title: String, _ action: Selector, on: Bool, symbol: String? = nil, enabled: Bool = true) {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.state = on ? .on : .off
        entry.isEnabled = enabled
        if let symbol { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    @objc private func connect() { player.requestPermission() }
    @objc private func openAutomationSettings() { player.openAutomationSettings() }
    @objc private func playPause() { player.playPause() }
    @objc private func nextTrack() { player.next() }
    @objc private func previousTrack() { player.previous() }
    @objc private func getSpotify() {
        if let page = Source.spotify.downloadURL { NSWorkspace.shared.open(page) }
    }

    @objc private func showApp() { player.openApp() }
    @objc private func toggleShuffle() { player.toggleShuffle() }
    @objc private func toggleRepeat() { player.toggleRepeat() }
    @objc private func copySong() { player.copySong() }
    @objc private func toggleAnnounce() { player.announceSongs.toggle() }
    @objc private func toggleShortcuts() { player.shortcuts.toggle() }
    @objc private func pickSource(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let choice = SourceChoice(rawValue: raw) { player.sourceChoice = choice }
    }
    @objc private func toggleTitle() { player.titleInMenuBar.toggle() }
    @objc private func toggleSpin() { player.spinIcon.toggle() }
    @objc private func toggleBlinks() { player.blinks.toggle() }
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

    /// `--card-demo [seconds]`: shows the new-song card, for screenshots, then quits.
    func cardDemo(seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            songCard.show()
            print("card: \(songCard.frameOnScreen.map { NSStringFromRect($0) } ?? "not shown")")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
    }

    /// `--switch-test`: turns shuffle and repeat on in the music app and straight back off, setting the
    /// volume to what it already is, and reports what the app read back each time. Then quits.
    func switchTest() {
        var steps: [(String, () -> Void)] = []
        func read(_ label: String) -> (String, () -> Void) {
            // A fresh reading, once the change's 1.5 s hold is over, so this is the app's own answer.
            (label, { [self] in
                player.refresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                    print("\(label): volume \(player.volume.map(String.init) ?? "?") shuffle \(player.shuffle) repeat \(player.repeating)")
                }
            })
        }
        steps.append(read("before"))
        steps.append(("same volume", { [self] in if let v = player.volume { player.setVolume(v) } }))
        steps.append(("shuffle", { [self] in player.toggleShuffle() }))
        steps.append(read("after shuffle"))
        steps.append(("shuffle back", { [self] in player.toggleShuffle() }))
        steps.append(read("after shuffle back"))
        steps.append(("repeat", { [self] in player.toggleRepeat() }))
        steps.append(read("after repeat"))
        steps.append(("repeat back", { [self] in player.toggleRepeat() }))
        steps.append(read("after repeat back"))
        for (i, step) in steps.enumerated() {
            // Readings wait past the 1.5 s in which a change made here holds against the app's answer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + Double(i) * 1.8) { step.1() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + Double(steps.count) * 1.8) { NSApp.terminate(nil) }
    }

    /// `--menu-demo [seconds]`: opens the right-click menu for a while, for screenshots, then quits.
    /// `--hover-test`: opens the pill the way a hover does, with a second open 20 ms later (a mouse
    /// move landing before the item has handed over), lets it close, and reports each change of the
    /// item's width and whether the item was still drawing the cog when it happened: macOS slides a
    /// status item whenever its width changes, so anything drawn in it then jumps. Then quits.
    func hoverTest() {
        let start = Date()
        var drawn = 0
        lengthChanged = { old, new, drawing in
            if drawing { drawn += 1 }
            print(String(format: "%.3f s  width %.0f → %.0f  %@", Date().timeIntervalSince(start), old, new,
                         drawing ? "while the item draws the cog: JUMPS" : "while the item is blank"))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            print(String(format: "%.3f s  open", Date().timeIntervalSince(start)))
            pill.open(pinnedFor: 1.2)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [self] in
                print(String(format: "%.3f s  open again (mouse moved)", Date().timeIntervalSince(start)))
                pill.open(pinnedFor: 1.2)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            print("width changes while drawing: \(drawn)")
            NSApp.terminate(nil)
        }
    }

    /// `--stuck-test`: makes Needle believe the music app is closed while it runs (where 0.1.2 could
    /// stay for good), then checks the two ways out: the pointer coming over the icon, and the app
    /// broadcasting a change. Reads only; never prompts. Then quits.
    func stuckTest() {
        let app = player.source
        print("\(app.name): running \(app.isRunning), installed \(app.isInstalled), web app running \(app.webAppRunning)")
        func status() -> String { String(describing: player.status) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
            print("at launch: \(status())")
            player.debugForgetApp()
            print("made to forget: \(status())")
            strip.mouseEntered(with: NSEvent())  // what the pointer coming over the icon does
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                print("after a hover: \(status())")
                player.debugForgetApp()
                print("made to forget again: \(status())")
                player.debugBroadcast(["Player State": player.isPlaying ? "Playing" : "Paused",
                                       "Track ID": player.track?.id ?? "spotify:track:test", "Name": "Test"])
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                    print("after a broadcast: \(status())")
                    NSApp.terminate(nil)
                }
            }
        }
    }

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
            report("icon: \(player.iconShape.rawValue) ink \(player.iconShape.inkWidth) slot \(player.iconShape.slotWidth) pill reaches \(PillView.overhang(for: player.iconShape)) past the item")
            report("a click on the icon lands on: \(strip.iconHitDescription())")
            report("source: \(player.source.rawValue) (\(player.sourceChoice.rawValue)) status: \(player.status) playing: \(player.isPlaying) spinning: \(clock.running)")
            report("volume: \(player.volume.map(String.init) ?? "unknown") shuffle: \(player.shuffle) repeat: \(player.repeating) link: \(player.songLink?.absoluteString ?? "none") shortcuts: \(hotKeys.enabled)")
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
        HStack(spacing: 11) {
            ArtTile(artwork: player.artwork, size: 44, radius: 10)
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

/// The volume slider in the right-click menu, between a quiet and a loud speaker, as wide as the
/// header above it.
final class VolumeRow: NSView {
    var onChange: ((Int) -> Void)?
    private let slider: NSSlider

    init(volume: Int, width: CGFloat = 260) {
        slider = NSSlider(value: Double(volume), minValue: 0, maxValue: 100, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let quiet = Self.symbol("speaker.fill", x: 14)
        let loud = Self.symbol("speaker.wave.3.fill", x: width - 14 - 18)
        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)
        slider.frame = NSRect(x: quiet.frame.maxX + 6, y: 4, width: loud.frame.minX - 6 - quiet.frame.maxX - 6, height: 20)
        slider.setAccessibilityLabel("Volume")
        [quiet, slider, loud].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func symbol(_ name: String, x: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        view.contentTintColor = .secondaryLabelColor
        view.frame = NSRect(x: x, y: 5, width: 18, height: 18)
        return view
    }

    @objc private func changed() {
        onChange?(Int(slider.doubleValue.rounded()))
    }
}
