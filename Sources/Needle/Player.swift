import AppKit
import ServiceManagement
import SwiftUI

/// All of Needle's state and actions. Views observe it; StatusController owns it.
@MainActor
final class Player: ObservableObject {
    enum Status: Equatable {
        case notRunning
        case needsPermission  // macOS hasn't asked yet
        case denied           // switched off in Automation settings
        case idle             // Spotify open, nothing loaded
        case ready
    }

    @Published private(set) var status: Status = .notRunning
    @Published private(set) var track: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var artwork: NSImage?
    @Published private(set) var palette: Palette = .fallback
    /// The position is an anchor plus the time since it, while playing, so it moves smoothly between
    /// readings without asking Spotify every frame.
    @Published private(set) var anchorPosition: Double = 0
    @Published private(set) var anchorDate = Date()
    /// Where the pointer is while scrubbing in the menu bar.
    @Published var scrubPosition: Double?
    // Previews (`--render`) run as the real app, so their players never save settings.
    @Published var titleInMenuBar: Bool {
        didSet { if !isPreview { UserDefaults.standard.set(titleInMenuBar, forKey: Prefs.titleInMenuBar) } }
    }
    /// The icon turns like a cog while music plays.
    @Published var spinIcon: Bool {
        didSet { if !isPreview { UserDefaults.standard.set(spinIcon, forKey: Prefs.spinIcon) } }
    }
    /// The menu bar icon's outline (Settings › Icon Shape).
    @Published var iconShape: IconShape {
        didSet { if !isPreview { UserDefaults.standard.set(iconShape.rawValue, forKey: Prefs.iconShape) } }
    }
    /// The wave takes the album art's colour; off, it matches the menu bar's text.
    @Published var albumColour: Bool {
        didSet { if !isPreview { UserDefaults.standard.set(albumColour, forKey: Prefs.albumColour) } }
    }

    private let bridge = SpotifyBridge()
    private var poll: Timer?
    private var artworkURL: URL?
    private var artworkTask: URLSessionDataTask?
    /// Bumped by every user action, so a reading that left before the action can't undo it on screen.
    private var actionGeneration = 0
    private var observers: [NSObjectProtocol] = []
    private let isPreview: Bool

    enum Prefs {
        static let titleInMenuBar = "titleInMenuBar"
        static let spinIcon = "spinIcon"
        static let albumColour = "albumColour"
        static let iconShape = "iconShape"
    }

    init() {
        isPreview = false
        UserDefaults.standard.register(defaults: [Prefs.titleInMenuBar: true, Prefs.spinIcon: true, Prefs.albumColour: false])
        titleInMenuBar = UserDefaults.standard.bool(forKey: Prefs.titleInMenuBar)
        spinIcon = UserDefaults.standard.bool(forKey: Prefs.spinIcon)
        albumColour = UserDefaults.standard.bool(forKey: Prefs.albumColour)
        iconShape = UserDefaults.standard.string(forKey: Prefs.iconShape).flatMap(IconShape.init(rawValue:)) ?? .cog
        startObserving()
        checkPermissionQuietly()
    }

    /// A fixed state for `--render`; it never talks to Spotify.
    init(preview status: Status, track: Track?, playing: Bool, position: Double, artwork: NSImage?, shape: IconShape = .cog) {
        isPreview = true
        titleInMenuBar = false
        spinIcon = true
        albumColour = false
        iconShape = shape
        self.status = status
        self.track = track
        self.isPlaying = playing
        self.anchorPosition = position
        self.anchorDate = .distantFuture  // frozen: position(at:) never moves past the anchor
        self.artwork = artwork
        if let artwork { palette = Palette.from(artwork) }
    }

    // MARK: Position

    func position(at date: Date) -> Double {
        if let scrubPosition { return scrubPosition }
        guard let track else { return 0 }
        let elapsed = isPlaying ? max(0, date.timeIntervalSince(anchorDate)) : 0
        return min(max(anchorPosition + elapsed, 0), max(track.duration, 0))
    }

    func fraction(at date: Date) -> Double {
        guard let track, track.duration > 0 else { return 0 }
        return position(at: date) / track.duration
    }

    // MARK: Watching

    /// While the scrubber is out: read now, then every couple of seconds, to stay in step with changes
    /// made in Spotify itself. (Spotify's broadcasts keep the icon right the rest of the time.)
    func beginWatching() {
        refresh()
        guard poll == nil else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func endWatching() {
        poll?.invalidate()
        poll = nil
    }

    // MARK: Actions

    /// The big button: plays or pauses, or does whatever the current state needs first.
    func primaryAction() {
        Log.strip.notice("primary action in state \(String(describing: self.status), privacy: .public)")
        switch status {
        case .notRunning: openSpotify()
        case .needsPermission: requestPermission()
        case .denied: openAutomationSettings()
        case .idle, .ready: playPause()
        }
    }

    func playPause() {
        guard canControl else { return primaryAction() }
        actionGeneration += 1
        reanchor(playing: !isPlaying)
        bridge.playPause { [weak self] result in MainActor.assumeIsolated { self?.finish(result) } }
    }

    func next() {
        guard canControl else { return }
        actionGeneration += 1
        bridge.nextTrack { [weak self] result in MainActor.assumeIsolated { self?.finish(result) } }
    }

    /// Like Spotify's own button: back to the start of the song, or to the previous song when
    /// it's only just begun.
    func previous() {
        guard canControl else { return }
        if position(at: Date()) > 3 { return seek(to: 0) }
        actionGeneration += 1
        bridge.previousTrack { [weak self] result in MainActor.assumeIsolated { self?.finish(result) } }
    }

    func seek(to seconds: Double) {
        guard canControl, let track else { return }
        actionGeneration += 1
        let target = min(max(seconds, 0), max(track.duration - 0.5, 0))
        anchorPosition = target
        anchorDate = Date()
        bridge.seek(to: target) { [weak self] result in MainActor.assumeIsolated { self?.finish(result) } }
    }

    func skip(by delta: Double) {
        seek(to: position(at: Date()) + delta)
    }

    func openSpotify() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: SpotifyBridge.bundleID).first {
            app.activate()
            return
        }
        guard let url = SpotifyBridge.appURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func requestPermission() {
        guard SpotifyBridge.isRunning else { return openSpotify() }  // macOS can only ask about a running app
        bridge.permission(ask: true) { [weak self] result in
            MainActor.assumeIsolated {
                self?.apply(permission: result)
            }
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    var launchesAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func toggleLaunchAtLogin() {
        if launchesAtLogin { try? SMAppService.mainApp.unregister() } else { try? SMAppService.mainApp.register() }
    }

    private var canControl: Bool { status == .ready || status == .idle }

    // MARK: Reading Spotify

    func refresh() {
        guard !isPreview else { return }
        guard SpotifyBridge.isRunning else { return setNotRunning() }
        // Until macOS has said yes, only ask quietly: a script would pop up the permission prompt,
        // and that should wait for the user to click Connect.
        guard status == .ready || status == .idle else { return checkPermissionQuietly() }
        let generation = actionGeneration
        bridge.snapshot { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch result {
                case .success(let snapshot): self.apply(snapshot, keepPosition: generation != self.actionGeneration)
                case .failure(let error): self.apply(error)
                }
            }
        }
    }

    private func finish(_ result: Result<Void, SpotifyError>) {
        if case .failure(let error) = result { apply(error) }
        // Spotify takes a moment to switch songs; read again once it has.
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func apply(_ snapshot: Snapshot, keepPosition: Bool) {
        withAnimation(GlassKit.spring) {
            track = snapshot.track
            status = snapshot.track == nil ? .idle : .ready
            if !keepPosition {
                isPlaying = snapshot.playing
                anchorPosition = snapshot.position
                anchorDate = Date()
            }
        }
        loadArtwork(snapshot.track?.artworkURL)
    }

    private func apply(_ error: SpotifyError) {
        switch error {
        case .notRunning: setNotRunning()
        case .notPermitted: status = .denied
        case .needsConsent: status = .needsPermission
        case .failed: break  // a one-off hiccup; the next reading will tell
        }
    }

    private func apply(permission: Result<Void, SpotifyError>) {
        switch permission {
        case .success:
            if status != .ready { status = .idle }
            refresh()
        case .failure(let error): apply(error)
        }
    }

    private func setNotRunning() {
        withAnimation(GlassKit.spring) {
            status = .notRunning
            track = nil
            isPlaying = false
            anchorPosition = 0
        }
        loadArtwork(nil)
    }

    /// Learns the permission state at launch without prompting; the prompt waits for a click.
    private func checkPermissionQuietly() {
        guard SpotifyBridge.isRunning else { return setNotRunning() }
        bridge.permission(ask: false) { [weak self] result in
            MainActor.assumeIsolated { self?.apply(permission: result) }
        }
    }

    private func reanchor(playing: Bool) {
        let now = Date()
        anchorPosition = position(at: now)
        anchorDate = now
        withAnimation(GlassKit.spring) { isPlaying = playing }
    }

    private func startObserving() {
        // Spotify broadcasts every change, permission or not.
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: SpotifyBridge.changedNotification, object: nil, queue: .main
        ) { [weak self] note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated { self?.handle(notification: info) }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == SpotifyBridge.bundleID else { return }
                let launched = name == NSWorkspace.didLaunchApplicationNotification
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if launched {
                        // Give Spotify a moment to answer Apple Events.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                            MainActor.assumeIsolated { self?.checkPermissionQuietly() }
                        }
                    } else {
                        self.setNotRunning()
                    }
                }
            })
        }
    }

    private func handle(notification info: [AnyHashable: Any]) {
        guard let snapshot = SpotifyBridge.parse(notification: info) else { return }
        if status == .ready || status == .idle {
            // Allowed: the full reading also brings the artwork.
            refresh()
        } else {
            // Not allowed yet: show what the broadcast says, without artwork.
            let artwork = track?.id == snapshot.track?.id ? track?.artworkURL : nil
            var withArt = snapshot
            withArt.track?.artworkURL = artwork
            withAnimation(GlassKit.spring) {
                track = withArt.track
                isPlaying = snapshot.playing
                anchorPosition = snapshot.position
                anchorDate = Date()
            }
        }
    }

    private func loadArtwork(_ url: URL?) {
        guard url != artworkURL else { return }
        artworkURL = url
        artworkTask?.cancel()
        guard let url else {
            withAnimation(GlassKit.spring) { artwork = nil; palette = .fallback }
            return
        }
        artworkTask = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let cover = NSImage(data: data) else { return }
            // Letterbox bands baked into a cover would show as bars in the menu's square.
            let image = Artwork.trimmingBands(cover)
            let palette = Palette.from(image)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.artworkURL == url else { return }
                    withAnimation(.easeInOut(duration: 0.45)) {
                        self.artwork = image
                        self.palette = palette
                    }
                }
            }
        }
        artworkTask?.resume()
    }
}
