import AppKit
import ServiceManagement
import SwiftUI

/// Which app Needle follows (the Music app tile in Settings).
enum SourceChoice: String, CaseIterable {
    case automatic
    case spotify
    case music

    var title: String {
        switch self {
        case .automatic: "Whichever Is Playing"
        case .spotify: "Spotify"
        case .music: "Apple Music"
        }
    }
}

/// All of Needle's state and actions. Views observe it; StatusController owns it.
@MainActor
final class Player: ObservableObject {
    enum Status: Equatable {
        case notRunning
        case needsPermission  // macOS hasn't asked yet
        case denied           // switched off in Automation settings
        case idle             // the app is open, nothing loaded
        case ready
    }

    /// The app being followed: Spotify or Apple Music.
    @Published private(set) var source: Source
    @Published private(set) var status: Status = .notRunning
    @Published private(set) var track: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var artwork: NSImage?
    @Published private(set) var palette: Palette = .fallback
    /// The position is an anchor plus the time since it, while playing, so it moves smoothly between
    /// readings without asking the app every frame.
    @Published private(set) var anchorPosition: Double = 0
    @Published private(set) var anchorDate = Date()
    /// Where the pointer is while scrubbing in the menu bar.
    @Published var scrubPosition: Double?
    /// The app's own volume, 0 to 100, once read.
    @Published private(set) var volume: Int?
    @Published private(set) var shuffle = false
    @Published private(set) var repeating = false

    // Previews (`--render`) run as the real app, so their players never save settings.
    @Published var titleInMenuBar: Bool {
        didSet { save(titleInMenuBar, Prefs.titleInMenuBar) }
    }
    /// The icon turns like a cog while music plays.
    @Published var spinIcon: Bool {
        didSet { save(spinIcon, Prefs.spinIcon) }
    }
    /// The pause marks blink now and then, and glance aside.
    @Published var blinks: Bool {
        didSet { save(blinks, Prefs.blinks) }
    }
    /// The menu bar icon's outline (the Icon tile in Settings).
    @Published var iconShape: IconShape {
        didSet { save(iconShape.rawValue, Prefs.iconShape) }
    }
    /// The wave takes the album art's colour; off, it matches the menu bar's text.
    @Published var albumColour: Bool {
        didSet { save(albumColour, Prefs.albumColour) }
    }
    /// A small glass card under the menu bar when a new song starts.
    @Published var announceSongs: Bool {
        didSet { save(announceSongs, Prefs.announceSongs) }
    }
    /// ⌃⌥⇧ shortcuts that work from any app.
    @Published var shortcuts: Bool {
        didSet { save(shortcuts, Prefs.shortcuts) }
    }
    @Published var sourceChoice: SourceChoice {
        didSet {
            save(sourceChoice.rawValue, Prefs.sourceChoice)
            switchSource(to: Self.preferredSource(sourceChoice))
        }
    }

    /// A new song has started playing. Called once its artwork has loaded, or after a short wait for it.
    var onSongStarted: (() -> Void)?

    private let bridges: [Source: Bridge]
    private var bridge: Bridge { bridges[source]! }
    private var poll: Timer?
    private var artworkKey: String?
    /// Whether the cover for `artworkKey` has come in (or there isn't one).
    private var artworkLoaded = true
    /// The song the artwork on show belongs to.
    private var artworkTrackID: String?
    private var artworkTask: URLSessionDataTask?
    /// Bumped by every user action, so a reading that left before the action can't undo it on screen.
    private var actionGeneration = 0
    private var observers: [NSObjectProtocol] = []
    private let isPreview: Bool

    // Volume, shuffle and repeat changed here stay as set while the app catches up.
    private var volumeTouched = Date.distantPast
    private var switchesTouched = Date.distantPast
    /// The volume with the fractions a trackpad swipe adds up, between whole steps.
    private var volumeExact: Double?
    private var pendingVolume: Int?
    private var volumeInFlight = false

    // New-song announcements.
    /// The last song announced, or the one already on when Needle started following the app.
    private var announcedID: String?
    private var pendingAnnounceID: String?
    private var announceWait: Timer?

    enum Prefs {
        static let titleInMenuBar = "titleInMenuBar"
        static let spinIcon = "spinIcon"
        static let blinks = "blinks"
        static let albumColour = "albumColour"
        static let iconShape = "iconShape"
        static let announceSongs = "announceSongs"
        static let shortcuts = "shortcuts"
        static let sourceChoice = "sourceChoice"
        static let lastSource = "lastSource"
    }

    init() {
        isPreview = false
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            Prefs.titleInMenuBar: true, Prefs.spinIcon: true, Prefs.blinks: true, Prefs.albumColour: false,
            Prefs.announceSongs: false, Prefs.shortcuts: true,
        ])
        titleInMenuBar = defaults.bool(forKey: Prefs.titleInMenuBar)
        spinIcon = defaults.bool(forKey: Prefs.spinIcon)
        blinks = defaults.bool(forKey: Prefs.blinks)
        albumColour = defaults.bool(forKey: Prefs.albumColour)
        announceSongs = defaults.bool(forKey: Prefs.announceSongs)
        shortcuts = defaults.bool(forKey: Prefs.shortcuts)
        iconShape = defaults.string(forKey: Prefs.iconShape).flatMap(IconShape.init(rawValue:)) ?? .cog
        let choice = defaults.string(forKey: Prefs.sourceChoice).flatMap(SourceChoice.init(rawValue:)) ?? .automatic
        sourceChoice = choice
        source = Self.preferredSource(choice)
        bridges = Dictionary(uniqueKeysWithValues: Source.allCases.map { ($0, Bridge(source: $0)) })
        startObserving()
        checkPermissionQuietly()
    }

    /// A fixed state for `--render`; it never talks to a music app.
    init(preview status: Status, track: Track?, playing: Bool, position: Double, artwork: NSImage?,
         shape: IconShape = .cog, source: Source = .spotify, volume: Int? = 62) {
        isPreview = true
        titleInMenuBar = false
        spinIcon = true
        blinks = false
        albumColour = false
        announceSongs = false
        shortcuts = false
        sourceChoice = .automatic
        iconShape = shape
        self.source = source
        bridges = [:]
        self.status = status
        self.track = track
        self.isPlaying = playing
        self.anchorPosition = position
        self.anchorDate = .distantFuture  // frozen: position(at:) never moves past the anchor
        self.artwork = artwork
        self.volume = volume
        if let artwork { palette = Palette.from(artwork) }
    }

    private func save(_ value: Any, _ key: String) {
        if !isPreview { UserDefaults.standard.set(value, forKey: key) }
    }

    // MARK: Which app

    /// The app to follow for a choice. Whichever Is Playing starts with the app followed last, unless
    /// only the other one is open (or installed).
    private static func preferredSource(_ choice: SourceChoice) -> Source {
        switch choice {
        case .spotify: return .spotify
        case .music: return .music
        case .automatic:
            let last = UserDefaults.standard.string(forKey: Prefs.lastSource).flatMap(Source.init(rawValue:)) ?? .spotify
            if last.isRunning { return last }
            if last.other.isRunning { return last.other }
            if last.appURL == nil, last.other.appURL != nil { return last.other }
            return last
        }
    }

    private func switchSource(to new: Source) {
        guard new != source, !isPreview else { return }
        Log.bridge.notice("following \(new.rawValue, privacy: .public)")
        source = new
        save(new.rawValue, Prefs.lastSource)
        actionGeneration += 1
        announcedID = nil
        pendingAnnounceID = nil
        volume = nil
        volumeExact = nil
        withAnimation(GlassKit.spring) {
            track = nil
            isPlaying = false
            shuffle = false
            repeating = false
            anchorPosition = 0
            // Never ready until macOS says so: a reading before that would pop up its prompt unasked.
            status = new.isRunning ? .needsPermission : .notRunning
        }
        loadArtwork(for: nil)
        checkPermissionQuietly()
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
    /// made in the app itself. (The app's broadcasts keep the icon right the rest of the time.)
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
        case .notRunning: openApp()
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

    /// Like the app's own button: back to the start of the song, or to the previous song when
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

    /// Sets the app's volume. Changes come quicker than the app answers while a slider moves, so
    /// only the latest waits its turn.
    func setVolume(_ value: Int) {
        guard canControl else { return }
        let clamped = min(max(value, 0), 100)
        volumeTouched = Date()
        volumeExact = Double(clamped)
        guard clamped != volume || pendingVolume != nil else { return }
        volume = clamped
        pendingVolume = clamped
        sendVolume()
    }

    /// Turns the volume up (or down) by a fraction of a step at a time, for swipes.
    func nudgeVolume(by delta: Double) {
        guard canControl, let volume else { return }
        let exact = min(max((volumeExact ?? Double(volume)) + delta, 0), 100)
        setVolume(Int(exact.rounded()))
        volumeExact = exact
    }

    private func sendVolume() {
        guard !volumeInFlight, let value = pendingVolume else { return }
        pendingVolume = nil
        volumeInFlight = true
        bridge.setVolume(value) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.volumeInFlight = false
                if case .failure(let error) = result { self.apply(error) }
                self.sendVolume()
            }
        }
    }

    func toggleShuffle() {
        guard canControl else { return }
        switchesTouched = Date()
        shuffle.toggle()
        bridge.setShuffle(shuffle) { [weak self] result in MainActor.assumeIsolated { self?.finish(result) } }
    }

    func toggleRepeat() {
        guard canControl else { return }
        switchesTouched = Date()
        repeating.toggle()
        bridge.setRepeat(repeating) { [weak self] result in MainActor.assumeIsolated { self?.finish(result) } }
    }

    /// A link anyone can open: Spotify songs and episodes have one; Apple Music's dictionary gives none.
    var songLink: URL? {
        guard source == .spotify, let id = track?.id else { return nil }
        let parts = id.split(separator: ":")
        guard parts.count == 3, parts[0] == "spotify", parts[1] == "track" || parts[1] == "episode" else { return nil }
        return URL(string: "https://open.spotify.com/\(parts[1])/\(parts[2])")
    }

    /// Copies the song's link, or its title and artist when it has no link.
    func copySong() {
        guard let track else { return }
        let board = NSPasteboard.general
        board.clearContents()
        if let link = songLink {
            board.setString(link.absoluteString, forType: .string)
            board.setString(link.absoluteString, forType: .URL)
        } else {
            board.setString(track.artist.isEmpty ? track.title : "\(track.title) – \(track.artist)", forType: .string)
        }
    }

    func openApp() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: source.bundleID).first(where: { !$0.isTerminated }) {
            app.activate()
            return
        }
        guard let url = source.appURL else {
            // Not installed (Spotify in a browser, say): the download page is the way forward.
            if let page = source.downloadURL { NSWorkspace.shared.open(page) }
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func requestPermission() {
        guard source.isRunning else { return openApp() }  // macOS can only ask about a running app
        let asked = source
        bridge.permission(ask: true) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.source == asked else { return }
                self.apply(permission: result)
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

    var canControl: Bool { status == .ready || status == .idle }

    // MARK: Reading the app

    func refresh() {
        guard !isPreview else { return }
        guard source.isRunning else { return setNotRunning() }
        // Until macOS has said yes, only ask quietly: a script would pop up the permission prompt,
        // and that should wait for the user to click Connect.
        guard canControl else { return checkPermissionQuietly() }
        let generation = actionGeneration
        let asked = source
        bridge.snapshot { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.source == asked else { return }
                switch result {
                case .success(let snapshot): self.apply(snapshot, keepPosition: generation != self.actionGeneration)
                case .failure(let error): self.apply(error)
                }
            }
        }
    }

    private func finish(_ result: Result<Void, BridgeError>) {
        if case .failure(let error) = result { apply(error) }
        // The app takes a moment to switch songs; read again once it has.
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
            if Date().timeIntervalSince(switchesTouched) > 1.5 {
                if let shuffle = snapshot.shuffle { self.shuffle = shuffle }
                if let repeating = snapshot.repeating { self.repeating = repeating }
            }
        }
        if let volume = snapshot.volume, Date().timeIntervalSince(volumeTouched) > 1.5, pendingVolume == nil, !volumeInFlight {
            self.volume = volume
            volumeExact = nil
        }
        loadArtwork(for: snapshot.track)
        noteSong()
    }

    private func apply(_ error: BridgeError) {
        switch error {
        case .notRunning: setNotRunning()
        case .notPermitted: status = .denied
        case .needsConsent: status = .needsPermission
        case .failed: break  // a one-off hiccup; the next reading will tell
        }
    }

    private func apply(permission: Result<Void, BridgeError>) {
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
        volume = nil
        announcedID = nil
        loadArtwork(for: nil)
    }

    /// Learns the permission state without prompting; the prompt waits for a click.
    private func checkPermissionQuietly() {
        guard !isPreview else { return }
        guard source.isRunning else { return setNotRunning() }
        let asked = source
        bridge.permission(ask: false) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.source == asked else { return }
                self.apply(permission: result)
            }
        }
    }

    private func reanchor(playing: Bool) {
        let now = Date()
        anchorPosition = position(at: now)
        anchorDate = now
        withAnimation(GlassKit.spring) { isPlaying = playing }
    }

    private func startObserving() {
        // Both apps broadcast every change, permission or not.
        for source in Source.allCases {
            observers.append(DistributedNotificationCenter.default().addObserver(
                forName: source.changedNotification, object: nil, queue: .main
            ) { [weak self] note in
                let info = note.userInfo ?? [:]
                MainActor.assumeIsolated { self?.handle(notification: info, from: source) }
            })
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let source = Source.allCases.first(where: { $0.bundleID == app?.bundleIdentifier }) else { return }
                let launched = name == NSWorkspace.didLaunchApplicationNotification
                MainActor.assumeIsolated { self?.appChanged(source, launched: launched) }
            })
        }
    }

    private func appChanged(_ app: Source, launched: Bool) {
        if launched {
            // Give the app a moment to answer Apple Events. Spotify can take several seconds after
            // it opens, and a check that comes too early reads as "closed", so look again if so.
            for (attempt, delay) in [1.5, 4.0, 10.0].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if app == self.source {
                            if attempt == 0 || self.status == .notRunning { self.checkPermissionQuietly() }
                        } else if attempt == 0, self.sourceChoice == .automatic, !self.source.isRunning {
                            self.switchSource(to: app)
                        }
                    }
                }
            }
        } else if app == source, !app.isRunning {
            if sourceChoice == .automatic, app.other.isRunning {
                switchSource(to: app.other)
            } else {
                setNotRunning()
            }
        }
    }

    private func handle(notification info: [AnyHashable: Any], from app: Source) {
        if app != source {
            // Whichever Is Playing: the other app starting to play takes over.
            guard sourceChoice == .automatic, bridges[app]?.parse(notification: info)?.playing == true else { return }
            switchSource(to: app)
        }
        guard let snapshot = bridge.parse(notification: info) else { return }
        // The app just spoke, so it's open, whatever an earlier check said.
        if status == .notRunning { checkPermissionQuietly() }
        if canControl {
            // Allowed: the full reading also brings the artwork, volume and switches.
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
            noteSong()
        }
    }

    // MARK: Debug

    /// For `--stuck-test`: believe the app is closed, the state 0.1.2 could get stuck in.
    func debugForgetApp() { setNotRunning() }

    /// For `--stuck-test`: a broadcast as the app would send it.
    func debugBroadcast(_ info: [AnyHashable: Any]) { handle(notification: info, from: source) }

    // MARK: New songs

    /// Announces a song once, when it starts playing. The one already on when Needle starts
    /// following an app isn't news.
    private func noteSong() {
        guard let track else { return }
        guard let announcedID else {
            announcedID = track.id
            return
        }
        guard track.id != announcedID, isPlaying else { return }
        self.announcedID = track.id
        pendingAnnounceID = track.id
        announceWait?.invalidate()
        if artworkTrackID == track.id { return announce() }
        // Wait a moment for the cover, so the card doesn't show the last song's.
        announceWait = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.announce() }
        }
    }

    private func announce() {
        announceWait?.invalidate()
        announceWait = nil
        guard let id = pendingAnnounceID else { return }
        pendingAnnounceID = nil
        guard track?.id == id else { return }
        onSongStarted?()
    }

    private func artworkArrived(for trackID: String?) {
        artworkTrackID = trackID
        if let trackID, pendingAnnounceID == trackID { announce() }
    }

    // MARK: Artwork

    /// Spotify's covers are at a URL; Music's are inside the song and come through AppleScript.
    private func loadArtwork(for track: Track?) {
        let key: String? = switch source {
        case .spotify: track?.artworkURL?.absoluteString
        case .music: track.map { "music:\($0.id)" }
        }
        guard key != artworkKey else {
            // Same cover (the next song on the same album): once it's in, it belongs to this song too.
            if artworkLoaded { artworkArrived(for: track?.id) }
            return
        }
        artworkKey = key
        artworkLoaded = false
        artworkTask?.cancel()
        guard let key, let track else {
            withAnimation(GlassKit.spring) { artwork = nil; palette = .fallback }
            artworkLoaded = true
            artworkArrived(for: track?.id)  // a song without a cover: nothing to wait for
            return
        }
        let trackID = track.id
        let show: (NSImage?, Palette) -> Void = { [weak self] image, palette in
            guard let self, self.artworkKey == key else { return }
            withAnimation(.easeInOut(duration: 0.45)) {
                self.artwork = image
                self.palette = palette
            }
            self.artworkLoaded = true
            self.artworkArrived(for: trackID)
        }
        // Decoding, trimming letterbox bands (they'd show as bars in the menu's square) and picking
        // the colour happen off the main thread.
        let prepare: (Data?) -> Void = { data in
            DispatchQueue.global(qos: .userInitiated).async {
                let image = data.flatMap(NSImage.init(data:)).map(Artwork.trimmingBands)
                let palette = image.map(Palette.from) ?? .fallback
                DispatchQueue.main.async { MainActor.assumeIsolated { show(image, palette) } }
            }
        }
        switch source {
        case .spotify:
            guard let url = track.artworkURL else { return }
            artworkTask = URLSession.shared.dataTask(with: url) { data, _, _ in prepare(data) }
            artworkTask?.resume()
        case .music:
            bridge.artworkData { data in prepare(data) }
        }
    }
}
