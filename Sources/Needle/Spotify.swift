import AppKit
import os

enum Log {
    static let spotify = Logger(subsystem: "com.alimicious.needle", category: "spotify")
    static let strip = Logger(subsystem: "com.alimicious.needle", category: "strip")
    static let updates = Logger(subsystem: "com.alimicious.needle", category: "updates")
}

/// A song as Spotify describes it.
struct Track: Equatable {
    var id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double  // seconds
    var artworkURL: URL?
}

/// One reading of Spotify's player.
struct Snapshot {
    var playing: Bool
    var position: Double  // seconds
    var track: Track?
}

enum SpotifyError: Error, Equatable {
    case notRunning
    case notPermitted   // the user said no (or turned it off) in Automation settings
    case needsConsent   // macOS hasn't asked the user yet
    case failed(String)
}

/// Talks to Spotify through its AppleScript dictionary. Every script runs on one serial queue, off the
/// main thread, because Apple Events block until Spotify answers (and the very first one waits for
/// the user to answer macOS's permission prompt).
///
/// Each script checks `is running` first, so reading the player never launches Spotify by accident.
final class SpotifyBridge {
    static let bundleID = "com.spotify.client"
    static let changedNotification = Notification.Name("com.spotify.client.PlaybackStateChanged")

    private let queue = DispatchQueue(label: "needle.spotify", qos: .userInitiated)
    private var snapshotScript: NSAppleScript?  // compiled once; only touched on `queue`

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    // MARK: Reading

    /// The player's state, the song and where it is. Completion runs on the main queue.
    func snapshot(_ completion: @escaping (Result<Snapshot, SpotifyError>) -> Void) {
        queue.async { [self] in
            if snapshotScript == nil {
                snapshotScript = NSAppleScript(source: Self.wrap("""
                    set needleState to player state as string
                    set needlePosition to player position
                    try
                        set needleTrack to current track
                        set needleArt to ""
                        try
                            set needleArt to artwork url of needleTrack
                        end try
                        return {needleState, needlePosition, id of needleTrack, name of needleTrack, artist of needleTrack, album of needleTrack, duration of needleTrack, needleArt}
                    on error
                        return {needleState, needlePosition}
                    end try
                    """))
            }
            let result = Self.execute(snapshotScript).flatMap { output -> Result<Snapshot, SpotifyError> in
                guard output.numberOfItems >= 2 else {
                    Log.spotify.notice("snapshot: \(output.numberOfItems, privacy: .public) items, type \(output.descriptorType, privacy: .public)")
                    return .failure(.notRunning)
                }
                return .success(Self.parse(output))
            }
            switch result {
            case .success(let snap):
                Log.spotify.debug("snapshot: playing \(snap.playing, privacy: .public) at \(snap.position, privacy: .public), track \(snap.track != nil, privacy: .public)")
            case .failure(let error):
                Log.spotify.notice("snapshot failed: \(String(describing: error), privacy: .public)")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func parse(_ list: NSAppleEventDescriptor) -> Snapshot {
        func text(_ i: Int) -> String { list.atIndex(i)?.stringValue ?? "" }
        let playing = text(1) == "playing"
        let position = list.atIndex(2)?.doubleValue ?? 0
        guard list.numberOfItems >= 8, !text(3).isEmpty else {
            return Snapshot(playing: playing, position: position, track: nil)
        }
        let art = text(8)
        let track = Track(
            id: text(3), title: text(4), artist: text(5), album: text(6),
            duration: Double(list.atIndex(7)?.int32Value ?? 0) / 1000,
            artworkURL: art.isEmpty ? nil : URL(string: art))
        return Snapshot(playing: playing, position: position, track: track)
    }

    /// Reads a PlaybackStateChanged notification, which Spotify broadcasts to every app with no
    /// permission needed. It has no artwork, so the snapshot script fills that in when allowed.
    static func parse(notification info: [AnyHashable: Any]) -> Snapshot? {
        guard let state = info["Player State"] as? String else { return nil }
        let position = (info["Playback Position"] as? NSNumber)?.doubleValue ?? 0
        var track: Track?
        if let id = info["Track ID"] as? String, !id.isEmpty {
            track = Track(
                id: id,
                title: info["Name"] as? String ?? "",
                artist: info["Artist"] as? String ?? "",
                album: info["Album"] as? String ?? "",
                duration: ((info["Duration"] as? NSNumber)?.doubleValue ?? 0) / 1000,
                artworkURL: nil)
        }
        return Snapshot(playing: state == "Playing", position: position, track: state == "Stopped" ? nil : track)
    }

    // MARK: Commands

    func playPause(_ done: @escaping (Result<Void, SpotifyError>) -> Void) { command("playpause", done) }
    func nextTrack(_ done: @escaping (Result<Void, SpotifyError>) -> Void) { command("next track", done) }
    func previousTrack(_ done: @escaping (Result<Void, SpotifyError>) -> Void) { command("previous track", done) }

    func seek(to seconds: Double, _ done: @escaping (Result<Void, SpotifyError>) -> Void) {
        // String(format:) always writes a dot, which is what AppleScript source expects.
        command(String(format: "set player position to %.3f", max(0, seconds)), done)
    }

    private func command(_ body: String, _ done: @escaping (Result<Void, SpotifyError>) -> Void) {
        queue.async {
            let result = Self.execute(NSAppleScript(source: Self.wrap(body))).map { _ in () }
            if case .failure(let error) = result {
                Log.spotify.notice("command \(body, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    // MARK: Permission

    /// Whether macOS lets Needle send Spotify Apple Events. With `ask`, shows the system prompt if
    /// the user hasn't answered it yet (which blocks until they do, so never on the main thread).
    ///
    /// Checking uses the wildcard event ("may we send anything?"), which never prompts. Asking names
    /// a real event (core/getd, the one every script read sends), because a wildcard ask came back
    /// "needs consent" without showing the prompt. If even that doesn't prompt, a real read does:
    /// sending an actual Apple Event always makes macOS ask.
    func permission(ask: Bool, _ completion: @escaping (Result<Void, SpotifyError>) -> Void) {
        queue.async {
            let target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
            let eventClass: AEEventClass = ask ? 0x636F_7265 : typeWildCard  // 'core'
            let eventID: AEEventID = ask ? 0x6765_7464 : typeWildCard        // 'getd'
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, ask)
            var result = Self.permissionResult(status)
            Log.spotify.notice("permission ask=\(ask, privacy: .public) status=\(status, privacy: .public)")
            if ask, case .failure(.needsConsent) = result {
                let read = Self.execute(NSAppleScript(source: Self.wrap("return player state as string")))
                Log.spotify.notice("permission fallback read: \(String(describing: read), privacy: .public)")
                switch read {
                case .success: result = .success(())
                case .failure(let error): result = .failure(error)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func permissionResult(_ status: OSStatus) -> Result<Void, SpotifyError> {
        switch Int(status) {
        case 0: .success(())
        case -1743: .failure(.notPermitted)
        case -1744: .failure(.needsConsent)
        case -600: .failure(.notRunning)
        default: .failure(.failed("Permission check failed (\(status))"))
        }
    }

    // MARK: Plumbing

    private static func wrap(_ body: String) -> String {
        """
        if application id "\(bundleID)" is running then
            tell application id "\(bundleID)"
                \(body)
            end tell
        end if
        """
    }

    private static func execute(_ script: NSAppleScript?) -> Result<NSAppleEventDescriptor, SpotifyError> {
        guard isRunning else { return .failure(.notRunning) }
        guard let script else { return .failure(.failed("Couldn't build the script")) }
        var error: NSDictionary?
        let output = script.executeAndReturnError(&error)
        guard let error else { return .success(output) }
        let code = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        switch code {
        case -1743: return .failure(.notPermitted)
        case -1744: return .failure(.needsConsent)
        case -600, -609, -10810: return .failure(.notRunning)
        default: return .failure(.failed(error[NSAppleScript.errorMessage] as? String ?? "Spotify error \(code)"))
        }
    }
}
