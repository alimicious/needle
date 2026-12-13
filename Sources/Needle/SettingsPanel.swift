import AppKit
import SwiftUI

/// Settings as a glass panel of tiles that hangs under the menu bar item, the most used at the top:
/// which music app (and whether Needle can reach it), then the icon and how it moves, then what
/// shows up while songs play, then shortcuts and login, and updates along the bottom. Opened from the
/// right-click menu's Settings…; closes with Esc, the close button, or a click anywhere else.
@MainActor
final class SettingsPanel: NSObject {
    static let width: CGFloat = 360
    private static let radius: CGFloat = 24

    let model: SettingsModel
    private let panel: GlassPanel
    private var monitors: [Any] = []
    /// The status item's frame on screen, to hang the panel under it.
    var anchor: (() -> NSRect?)?

    init(model: SettingsModel) {
        self.model = model
        let host = NSHostingView(rootView: SettingsView(model: model, player: model.player))
        let size = NSSize(width: Self.width, height: host.fittingSize.height)
        host.frame = NSRect(origin: .zero, size: size)
        let surface = GlassKit.surface(host, cornerRadius: Self.radius)
        surface.frame = NSRect(origin: .zero, size: size)
        panel = GlassPanel(contentView: surface, size: size)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.alphaValue = 0
        super.init()
        model.onClose = { [weak self] in self?.hide() }
    }

    var isShowing: Bool { panel.isVisible && panel.alphaValue > 0 }
    var frameOnScreen: NSRect? { isShowing ? panel.frame : nil }

    func show() {
        guard let item = anchor?(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(item) }) ?? NSScreen.main else { return }
        model.visible = true
        model.refresh()
        let size = panel.frame.size
        let visible = screen.visibleFrame
        let x = min(max(item.maxX + 8 - size.width, visible.minX + 8), visible.maxX - size.width - 8)
        let y = max(min(item.minY, visible.maxY) - 8 - size.height, visible.minY + 8)
        let frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !isShowing {
            panel.setFrame(reduceMotion ? frame : frame.offsetBy(dx: 0, dy: 8), display: false)
            panel.alphaValue = 0
        }
        panel.makeKeyAndOrderFront(nil)  // a non-activating panel: takes Esc without bringing Needle forward
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.15 : 0.32
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = 1
        }
        startMonitors()
    }

    func hide() {
        guard panel.isVisible else { return }
        stopMonitors()
        model.visible = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.model.visible else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    func toggle() { isShowing ? hide() : show() }

    /// Closes like a menu: a click in another app or another of Needle's windows, or Esc.
    private func startMonitors() {
        guard monitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in
            let key = event.type == .keyDown, escape = key && event.keyCode == 53
            let window = event.window.map(ObjectIdentifier.init)
            let swallow = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                if key {
                    if escape { self.hide() }
                    return escape
                }
                if window != ObjectIdentifier(self.panel) { self.hide() }
                return false
            }
            return swallow ? nil : event
        }) { monitors.append(local) }
    }

    private func stopMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}

/// What the tiles read and do that isn't on the player: updates, login, the icon's clock.
@MainActor
final class SettingsModel: ObservableObject {
    let player: Player
    let updates: Updates
    let clock: CogClock
    /// Whether the panel is on screen; the live icon only animates then.
    @Published var visible = false
    var onClose: (() -> Void)?
    /// The menu bar icon's eyes were set moving from here: it needs frames.
    var onEyes: (() -> Void)?
    private var ticker: Timer?

    init(player: Player, updates: Updates, clock: CogClock) {
        self.player = player
        self.updates = updates
        self.clock = clock
    }

    /// Updates and login aren't published, so the panel reads them again each second while it's open.
    func refresh() {
        objectWillChange.send()
        guard visible else {
            ticker?.invalidate()
            ticker = nil
            return
        }
        guard ticker == nil else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var version: String { Updater.currentVersion }

    var updateLine: String {
        switch updates.state {
        case .idle: "Updates itself from GitHub"
        case .upToDate: "Up to date"
        case .checking: "Checking for updates…"
        case .downloading(let next): "Downloading \(next)…"
        case .ready(let next): "\(next) is ready to install"
        case .installing: "Installing…"
        case .failed: "The last check failed"
        }
    }

    var busy: Bool {
        switch updates.state {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    var readyVersion: String? {
        if case .ready(let next) = updates.state { return next }
        return nil
    }

    var automaticUpdates: Bool { updates.automatic }
    func toggleAutomaticUpdates() { updates.automatic.toggle(); refresh() }
    func checkForUpdates() {
        Task { await updates.check(userInitiated: true); refresh() }
        refresh()
    }
    func installUpdate() { updates.install() }

    var launchesAtLogin: Bool { player.launchesAtLogin }
    func toggleLaunchAtLogin() { player.toggleLaunchAtLogin(); refresh() }

    /// Clicking the big icon: the new-song reaction, here and in the menu bar.
    func poke() {
        clock.surprise()
        onEyes?()
    }
}

// MARK: - The tiles

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var player: Player
    @Environment(\.colorScheme) private var scheme

    private static let gap: CGFloat = 8
    private static let padding: CGFloat = 12
    private static let smallTile: CGFloat = 80
    private var column: CGFloat { (SettingsPanel.width - Self.padding * 2 - Self.gap * 2) / 3 }
    private var accent: Color { player.palette.primary(scheme) }

    var body: some View {
        VStack(spacing: Self.gap) {
            header
            musicTile
            HStack(spacing: Self.gap) {
                iconTile.frame(width: column * 2 + Self.gap)
                VStack(spacing: Self.gap) {
                    SwitchTile(symbol: "arrow.clockwise", title: "Spin", detail: "While playing",
                               on: player.spinIcon, accent: accent) { player.spinIcon.toggle() }
                    SwitchTile(symbol: "eyes", title: "Eyes", detail: "Blink and react",
                               on: player.blinks, accent: accent) { player.blinks.toggle() }
                }
            }
            .frame(height: Self.smallTile * 2 + Self.gap)
            HStack(spacing: Self.gap) {
                SwitchTile(symbol: "textformat", title: "Song title", detail: "Next to the icon",
                           on: player.titleInMenuBar, accent: accent) { player.titleInMenuBar.toggle() }
                SwitchTile(symbol: "bell", title: "New songs", detail: "A card per song",
                           on: player.announceSongs, accent: accent) { player.announceSongs.toggle() }
                SwitchTile(symbol: "paintpalette", title: "Album colour", detail: "Tints the line",
                           on: player.albumColour, accent: accent) { player.albumColour.toggle() }
            }
            .frame(height: Self.smallTile)
            HStack(spacing: Self.gap) {
                shortcutsTile.frame(width: column * 2 + Self.gap)
                SwitchTile(symbol: "power", title: "Open at login", detail: "Starts with your Mac", detailLines: 2,
                           on: model.launchesAtLogin, accent: accent) { model.toggleLaunchAtLogin() }
            }
            .frame(height: 118)
            updatesTile
        }
        .padding(Self.padding)
        .frame(width: SettingsPanel.width)
        .fontDesign(.rounded)
    }

    private var header: some View {
        HStack {
            Text("Needle")
                .font(.system(size: 15, weight: .bold))
            Text("Settings")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Button { model.onClose?() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }

    // MARK: Music app

    private var musicTile: some View {
        Tile(accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "music.note")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("Music app").font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 4)
                    connection
                }
                Segments(options: SourceChoice.allCases.map { ($0.shortTitle, $0) },
                         selected: player.sourceChoice, accent: accent) { player.sourceChoice = $0 }
                Text(musicCaption)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(height: 98)
    }

    private var musicCaption: String {
        if player.sourceChoice != .music, Source.spotify.webAppRunning || !Source.spotify.isInstalled {
            return "Needle can't control Spotify in a browser."
        }
        switch player.sourceChoice {
        case .automatic: return "Follows whichever app is playing."
        case .spotify: return "Always follows the Spotify app."
        case .music: return "Always follows the Music app."
        }
    }

    /// Whether Needle can reach the app, or the one thing to do about it.
    @ViewBuilder private var connection: some View {
        let app = player.source
        switch player.status {
        case .ready, .idle:
            StatusDot(color: .green, text: "Connected to \(app.name)")
        case .needsPermission:
            SmallButton(title: "Connect to \(app.name)…", accent: accent, prominent: true) { player.requestPermission() }
        case .denied:
            SmallButton(title: "Allow in Settings…", accent: accent, prominent: true) { player.openAutomationSettings() }
        case .notRunning:
            if app.isInstalled {
                SmallButton(title: "Open \(app.appName)", accent: accent) { player.openApp() }
            } else if app == .spotify {
                SmallButton(title: "Get Spotify…", accent: accent, prominent: true) { player.openApp() }
            } else {
                StatusDot(color: .secondary, text: "\(app.appName) isn't installed")
            }
        }
    }

    // MARK: Icon

    private var iconTile: some View {
        Tile(accent: accent) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("Icon").font(.system(size: 13, weight: .semibold))
                    Text(player.iconShape.title).font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
                Button { model.poke() } label: {
                    LiveIcon(model: model, shape: player.iconShape, size: 68)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .help("Say hello")
                .accessibilityLabel("Needle's icon, \(player.iconShape.title)")
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    ForEach(IconShape.allCases, id: \.self) { shape in
                        let chosen = shape == player.iconShape
                        Button { player.iconShape = shape } label: {
                            Image(nsImage: MenuIcon.shape(shape))
                                .renderingMode(.template)
                                .foregroundStyle(chosen ? accent : Color.primary.opacity(0.7))
                                .frame(width: 26, height: 26)
                                .background(Circle().fill(chosen ? accent.opacity(0.18) : .clear))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(shape.title)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        if shape != IconShape.allCases.last { Spacer(minLength: 0) }
                    }
                }
            }
        }
    }

    // MARK: Shortcuts

    private var shortcutsTile: some View {
        Tile(on: player.shortcuts, accent: accent) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(player.shortcuts ? accent : .secondary)
                    Text("Shortcuts").font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    MiniSwitch(on: player.shortcuts, accent: accent)
                }
                .padding(.bottom, 2)
                ForEach(HotKeys.Action.allCases, id: \.self) { action in
                    HStack(spacing: 4) {
                        Text(action.title)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Keycap(text: "⌃⌥⇧ " + action.keyLabel)
                    }
                    .opacity(player.shortcuts ? 1 : 0.5)
                }
            }
        }
        .onTapGesture { player.shortcuts.toggle() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(player.shortcuts ? "On" : "Off")
    }

    // MARK: Updates

    private var updatesTile: some View {
        Tile(accent: accent) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Needle \(model.version)").font(.system(size: 12, weight: .semibold))
                    Text(model.updateLine).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { model.toggleAutomaticUpdates() } label: {
                    HStack(spacing: 5) {
                        Text("Auto").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                        MiniSwitch(on: model.automaticUpdates, accent: accent)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Install updates by themselves")
                .accessibilityLabel("Update automatically")
                .accessibilityValue(model.automaticUpdates ? "On" : "Off")
                if let next = model.readyVersion {
                    SmallButton(title: "Install \(next)", accent: accent, prominent: true) { model.installUpdate() }
                } else {
                    SmallButton(title: "Check", accent: accent) { model.checkForUpdates() }
                        .disabled(model.busy)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 50)
    }
}

// MARK: - Pieces

/// A rounded cell of the bento: a faint fill on the glass, tinted with the song's colour when on.
private struct Tile<Content: View>: View {
    var on = false
    let accent: Color
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(on ? accent.opacity(0.16) : Color.primary.opacity(0.05))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .animation(GlassKit.spring, value: on)
    }
}

/// A small square tile that is one switch: symbol and switch on top, the name and a line below.
private struct SwitchTile: View {
    let symbol: String
    let title: String
    let detail: String
    /// One line keeps the names of tiles in a row level with each other.
    var detailLines = 1
    let on: Bool
    let accent: Color
    let action: () -> Void

    var body: some View {
        Tile(on: on, accent: accent) {
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(on ? accent : .secondary)
                        .frame(height: 16)
                    Spacer(minLength: 0)
                    MiniSwitch(on: on, accent: accent)
                }
                Spacer(minLength: 0)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(detailLines)
                    .minimumScaleFactor(0.9)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }
}

/// A switch drawn by hand, so it matches the tiles and shows up in `--render` previews.
private struct MiniSwitch: View {
    let on: Bool
    let accent: Color

    var body: some View {
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? accent : Color.primary.opacity(0.18))
            Circle()
                .fill(.white)
                .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                .padding(2)
        }
        .frame(width: 26, height: 15)
        .animation(GlassKit.spring, value: on)
    }
}

/// A row of choices in one capsule, the chosen one raised.
private struct Segments<Value: Hashable>: View {
    let options: [(String, Value)]
    let selected: Value
    let accent: Color
    let pick: (Value) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let (title, value) = options[index]
                let chosen = value == selected
                Button { pick(value) } label: {
                    Text(title)
                        .font(.system(size: 11.5, weight: chosen ? .semibold : .medium))
                        .foregroundStyle(chosen ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background {
                            if chosen {
                                Capsule()
                                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.9))
                                    .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .animation(GlassKit.spring, value: selected)
    }
}

private struct StatusDot: View {
    let color: Color
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct SmallButton: View {
    let title: String
    let accent: Color
    var prominent = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: 22)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .background(Capsule().fill(prominent ? accent : Color.primary.opacity(0.09)))
                .contentShape(Capsule())
                .opacity(enabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
    }
}

private struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

/// The menu bar icon, big, turning and blinking with the same clock as the real one.
private struct LiveIcon: View {
    @ObservedObject var model: SettingsModel
    let shape: IconShape
    let size: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !model.visible)) { _ in
            Image(nsImage: IconArt.image(shape: shape, angle: model.clock.angle(), look: model.clock.look(), size: size))
                .renderingMode(.template)
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
    }
}

/// The icon drawn at any size, as a template image.
enum IconArt {
    @MainActor
    static func image(shape: IconShape, angle: Double, look: Look, size: CGFloat) -> NSImage {
        let slot: CGFloat = 22
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            MainActor.assumeIsolated {
                let scale = rect.width / slot
                let transform = NSAffineTransform()
                transform.scale(by: scale)
                transform.concat()
                Ink.drawCog(in: NSRect(x: 0, y: 0, width: slot, height: slot), angle: angle, playing: true,
                            ink: .black, pressed: false, shape: shape, look: look)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

extension SourceChoice {
    /// For the Music app segments.
    var shortTitle: String {
        switch self {
        case .automatic: "Auto"
        case .spotify: "Spotify"
        case .music: "Apple Music"
        }
    }
}

extension HotKeys.Action {
    /// The key after ⌃⌥⇧, as the Shortcuts tile shows it.
    var keyLabel: String {
        switch self {
        case .playPause: "Space"
        case .back: "←"
        case .forward: "→"
        case .showSong: "N"
        }
    }
}
