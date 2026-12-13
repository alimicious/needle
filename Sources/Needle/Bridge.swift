import AppKit
import os

enum Log {
    static let bridge = Logger(subsystem: "com.alimicious.needle", category: "bridge")
    static let strip = Logger(subsystem: "com.alimicious.needle", category: "strip")
    static let updates = Logger(subsystem: "com.alimicious.needle", category: "updates")
}

/// The music apps Needle can follow. Both speak AppleScript and broadcast every change.
enum Source: String, CaseIterable {
    case spotify
    case music

    var name: String {
        switch self {
        case .spotify: "Spotify"
        case .music: "Apple Music"
        }
    }

    /// The app's own name, for "Open …" and "Show …".
    var appName: String {
        switch self {
        case .spotify: "Spotify"
        case .music: "Music"
        }
    }

    var bundleID: String {
        switch self {
        case .spotify: "com.spotify.client"
        case .music: "com.apple.Music"
        }
    }

    /// Broadcast on every play, pause and song change, to any app, no permission needed.
    var changedNotification: Notification.Name {
        switch self {
        case .spotify: Notification.Name("com.spotify.client.PlaybackStateChanged")
        case .music: Notification.Name("com.apple.Music.playerInfo")
        }
    }

    var other: Source { self == .spotify ? .music : .spotify }

    var isRunning: Bool {
        // A quitting copy can still be listed while its replacement (after an update, say) runs.
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { !$0.isTerminated }
    }

    var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    var isInstalled: Bool { appURL != nil }

    /// Where to get the app when it isn't installed. Music comes with macOS.
    var downloadURL: URL? {
        self == .spotify ? URL(string: "https://www.spotify.com/download/mac/") : nil
    }

    /// Spotify as a web app (a browser's "Install app", Safari's Add to Dock) has Spotify's name but
    /// not its bundle ID, and can't be scripted. A browser tab can't be seen at all.
    var webAppRunning: Bool {
        guard self == .spotify else { return false }
        return NSWorkspace.shared.runningApplications.contains { app in
            guard let id = app.bundleIdentifier, !id.hasPrefix(bundleID), !app.isTerminated else { return false }
            return app.localizedName?.localizedCaseInsensitiveContains("spotify") == true
        }
    }
}

/// A song as the music app describes it.
struct Track: Equatable {
    var id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double  // seconds
    var artworkURL: URL?
}

/// One reading of the player.
struct Snapshot {
    var playing: Bool
    var position: Double  // seconds
    var track: Track?
    /// 0 to 100; nil from a broadcast, which doesn't say.
    var volume: Int?
    var shuffle: Bool?
    var repeating: Bool?
}

enum BridgeError: Error, Equatable {
    case notRunning
    case notPermitted   // the user said no (or turned it off) in Automation settings
    case needsConsent   // macOS hasn't asked the user yet
    case failed(String)
}

/// Talks to one music app through its AppleScript dictionary. Every script runs on one serial queue,
/// off the main thread, because Apple Events block until the app answers (and the very first one
/// waits for the user to answer macOS's permission prompt).
///
/// Each script checks `is running` first, so reading the player never launches the app by accident.
final class Bridge {
    let source: Source
    private let queue: DispatchQueue
    private var snapshotScript: NSAppleScript?  // compiled once; only touched on `queue`

    init(source: Source) {
        self.source = source
        queue = DispatchQueue(label: "needle.\(source.rawValue)", qos: .userInitiated)
    }

    // MARK: Reading

    /// The player's state, the song, where it is, the volume and the shuffle and repeat switches.
    /// Completion runs on the main queue.
    func snapshot(_ completion: @escaping (Result<Snapshot, BridgeError>) -> Void) {
        queue.async { [self] in
            if snapshotScript == nil { snapshotScript = NSAppleScript(source: wrap(snapshotBody)) }
            let result = execute(snapshotScript).flatMap { output -> Result<Snapshot, BridgeError> in
                guard output.numberOfItems >= 5 else {
                    Log.bridge.notice("\(self.source.rawValue, privacy: .public) snapshot: \(output.numberOfItems, privacy: .public) items")
                    return .failure(.notRunning)
                }
                return .success(parse(output))
            }
            if case .failure(let error) = result {
                Log.bridge.notice("\(self.source.rawValue, privacy: .public) snapshot failed: \(String(describing: error), privacy: .public)")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Every reading returns {state, position, volume, shuffle, repeat} and, when a song is loaded,
    /// {id, name, artist, album, duration, artwork URL} after it.
    private var snapshotBody: String {
        switch source {
        case .spotify:
            """
            set needleState to player state as string
            set needlePosition to player position
            set needleVolume to sound volume
            set needleShuffle to false
            set needleRepeat to false
            try
                set needleShuffle to shuffling
            end try
            try
                set needleRepeat to repeating
            end try
            try
                set needleTrack to current track
                set needleArt to ""
                try
                    set needleArt to artwork url of needleTrack
                end try
                return {needleState, needlePosition, needleVolume, needleShuffle, needleRepeat, id of needleTrack, name of needleTrack, artist of needleTrack, album of needleTrack, duration of needleTrack, needleArt}
            on error
                return {needleState, needlePosition, needleVolume, needleShuffle, needleRepeat}
            end try
            """
        case .music:
            // Music's repeat is off, one or all; anything but off counts as on.
            """
            set needleState to player state as string
            set needlePosition to 0
            try
                set needlePosition to player position
            end try
            set needleVolume to sound volume
            set needleShuffle to false
            set needleRepeat to false
            try
                set needleShuffle to shuffle enabled
            end try
            try
                set needleRepeat to ((song repeat as string) is not "off")
            end try
            try
                set needleTrack to current track
                return {needleState, needlePosition, needleVolume, needleShuffle, needleRepeat, persistent ID of needleTrack, name of needleTrack, artist of needleTrack, album of needleTrack, duration of needleTrack, ""}
            on error
                return {needleState, needlePosition, needleVolume, needleShuffle, needleRepeat}
            end try
            """
        }
    }

    private func parse(_ list: NSAppleEventDescriptor) -> Snapshot {
        func text(_ i: Int) -> String { list.atIndex(i)?.stringValue ?? "" }
        var snap = Snapshot(
            playing: text(1) == "playing",
            position: list.atIndex(2)?.doubleValue ?? 0,
            track: nil,
            volume: list.atIndex(3).map { Int($0.int32Value) },
            shuffle: list.atIndex(4)?.booleanValue,
            repeating: list.atIndex(5)?.booleanValue)
        guard list.numberOfItems >= 11, !text(6).isEmpty else { return snap }
        let art = text(11)
        let rawDuration = list.atIndex(10)?.doubleValue ?? 0
        snap.track = Track(
            id: text(6), title: text(7), artist: text(8), album: text(9),
            // Spotify counts milliseconds, Music seconds.
            duration: source == .spotify ? rawDuration / 1000 : rawDuration,
            artworkURL: art.isEmpty ? nil : URL(string: art))
        return snap
    }

    /// Reads a broadcast, which every app receives with no permission needed. It has no artwork,
    /// volume or switches (and Music's has no position), so a full reading fills those in when allowed.
    func parse(notification info: [AnyHashable: Any]) -> Snapshot? {
        guard let state = info["Player State"] as? String else { return nil }
        var track: Track?
        var position: Double = 0
        switch source {
        case .spotify:
            position = (info["Playback Position"] as? NSNumber)?.doubleValue ?? 0
            if let id = info["Track ID"] as? String, !id.isEmpty {
                track = Track(id: id, title: info["Name"] as? String ?? "", artist: info["Artist"] as? String ?? "",
                              album: info["Album"] as? String ?? "",
                              duration: ((info["Duration"] as? NSNumber)?.doubleValue ?? 0) / 1000, artworkURL: nil)
            }
        case .music:
            if let number = info["PersistentID"] as? NSNumber {
                // The same spelling as AppleScript's `persistent ID`, so a song keeps one id either way.
                let id = String(format: "%016llX", UInt64(bitPattern: number.int64Value))
                track = Track(id: id, title: info["Name"] as? String ?? "", artist: info["Artist"] as? String ?? "",
                              album: info["Album"] as? String ?? "",
                              duration: ((info["Total Time"] as? NSNumber)?.doubleValue ?? 0) / 1000, artworkURL: nil)
            }
        }
        return Snapshot(playing: state == "Playing", position: position, track: state == "Stopped" ? nil : track)
    }

    /// Music keeps album art inside the song rather than at a URL: the picture's bytes, or nil.
    func artworkData(_ completion: @escaping (Data?) -> Void) {
        queue.async { [self] in
            let script = NSAppleScript(source: wrap(Self.artworkBody))
            let data: Data?
            switch execute(script) {
            case .success(let output): data = output.data.isEmpty ? nil : output.data
            case .failure: data = nil
            }
            DispatchQueue.main.async { completion(data) }
        }
    }

    private static let artworkBody = """
        try
            return raw data of artwork 1 of current track
        on error
            return data of artwork 1 of current track
        end try
        """

    // MARK: Commands

    func playPause(_ done: @escaping (Result<Void, BridgeError>) -> Void) { command("playpause", done) }
    func nextTrack(_ done: @escaping (Result<Void, BridgeError>) -> Void) { command("next track", done) }
    func previousTrack(_ done: @escaping (Result<Void, BridgeError>) -> Void) { command("previous track", done) }

    func seek(to seconds: Double, _ done: @escaping (Result<Void, BridgeError>) -> Void) {
        // String(format:) always writes a dot, which is what AppleScript source expects.
        command(String(format: "set player position to %.3f", max(0, seconds)), done)
    }

    func setVolume(_ volume: Int, _ done: @escaping (Result<Void, BridgeError>) -> Void) {
        command("set sound volume to \(min(max(volume, 0), 100))", done)
    }

    func setShuffle(_ on: Bool, _ done: @escaping (Result<Void, BridgeError>) -> Void) { command(shuffleBody(on), done) }
    func setRepeat(_ on: Bool, _ done: @escaping (Result<Void, BridgeError>) -> Void) { command(repeatBody(on), done) }

    private func shuffleBody(_ on: Bool) -> String {
        switch source {
        case .spotify: "set shuffling to \(on)"
        case .music: "set shuffle enabled to \(on)"
        }
    }

    private func repeatBody(_ on: Bool) -> String {
        switch source {
        case .spotify: "set repeating to \(on)"
        case .music: "set song repeat to \(on ? "all" : "off")"
        }
    }

    /// For `--check-scripts`: compiles every script against the app's dictionary without running
    /// it (nothing is sent to the app, so nothing changes and macOS doesn't ask). Nil means it compiled.
    func checkScripts() -> [(name: String, error: String?)] {
        // Spotify's covers come from a URL, so only Music has an artwork script.
        let artwork = source == .music ? [("artwork", Self.artworkBody)] : []
        let bodies = [("snapshot", snapshotBody)] + artwork + [
            ("play/pause", "playpause"),
            ("next", "next track"), ("previous", "previous track"), ("seek", "set player position to 12.5"),
            ("volume", "set sound volume to 50"), ("shuffle", shuffleBody(true)), ("repeat", repeatBody(false)),
        ]
        return bodies.map { name, body in
            var error: NSDictionary?
            NSAppleScript(source: wrap(body))?.compileAndReturnError(&error)
            return (name, error.map { "\($0[NSAppleScript.errorMessage] ?? "?") (\($0[NSAppleScript.errorNumber] ?? "?"))" })
        }
    }

    private func command(_ body: String, _ done: @escaping (Result<Void, BridgeError>) -> Void) {
        queue.async { [self] in
            let result = execute(NSAppleScript(source: wrap(body))).map { _ in () }
            if case .failure(let error) = result {
                Log.bridge.notice("\(self.source.rawValue, privacy: .public) command \(body, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    // MARK: Permission

    /// Whether macOS lets Needle send this app Apple Events. With `ask`, shows the system prompt if
    /// the user hasn't answered it yet (which blocks until they do, so never on the main thread).
    ///
    /// Checking uses the wildcard event ("may we send anything?"), which never prompts. Asking names
    /// a real event (core/getd, the one every script read sends), because a wildcard ask came back
    /// "needs consent" without showing the prompt. If even that doesn't prompt, a real read does:
    /// sending an actual Apple Event always makes macOS ask.
    func permission(ask: Bool, _ completion: @escaping (Result<Void, BridgeError>) -> Void) {
        queue.async { [self] in
            let target = NSAppleEventDescriptor(bundleIdentifier: source.bundleID)
            let eventClass: AEEventClass = ask ? 0x636F_7265 : typeWildCard  // 'core'
            let eventID: AEEventID = ask ? 0x6765_7464 : typeWildCard        // 'getd'
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, ask)
            var result = Self.permissionResult(status)
            Log.bridge.notice("\(self.source.rawValue, privacy: .public) permission ask=\(ask, privacy: .public) status=\(status, privacy: .public)")
            if ask, case .failure(.needsConsent) = result {
                switch execute(NSAppleScript(source: wrap("return player state as string"))) {
                case .success: result = .success(())
                case .failure(let error): result = .failure(error)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func permissionResult(_ status: OSStatus) -> Result<Void, BridgeError> {
        switch Int(status) {
        case 0: .success(())
        case -1743: .failure(.notPermitted)
        case -1744: .failure(.needsConsent)
        case -600: .failure(.notRunning)
        // Anything else is a state Needle doesn't know. Offering Connect is the way out: asking
        // ends in a real read, and that gets the true answer (and the prompt, if one is due).
        default: .failure(.needsConsent)
        }
    }

    // MARK: Plumbing

    private func wrap(_ body: String) -> String {
        """
        if application id "\(source.bundleID)" is running then
            tell application id "\(source.bundleID)"
                \(body)
            end tell
        end if
        """
    }

    private func execute(_ script: NSAppleScript?) -> Result<NSAppleEventDescriptor, BridgeError> {
        guard source.isRunning else { return .failure(.notRunning) }
        guard let script else { return .failure(.failed("Couldn't build the script")) }
        var error: NSDictionary?
        let output = script.executeAndReturnError(&error)
        guard let error else { return .success(output) }
        let code = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        switch code {
        case -1743: return .failure(.notPermitted)
        case -1744: return .failure(.needsConsent)
        case -600, -609, -10810: return .failure(.notRunning)
        default: return .failure(.failed(error[NSAppleScript.errorMessage] as? String ?? "\(source.name) error \(code)"))
        }
    }
}
