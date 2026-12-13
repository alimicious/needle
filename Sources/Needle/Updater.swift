import AppKit
import CryptoKit

/// A newer release found on GitHub, with its zip and the zip's signature.
struct AvailableUpdate: Equatable {
    let version: String
    let pageURL: URL
    let zipURL: URL
    let signatureURL: URL
}

enum UpdateError: LocalizedError {
    case badSignature
    case wrongApp
    case cantInstall(String)

    var errorDescription: String? {
        switch self {
        case .badSignature: return "The download's signature didn't match, so it wasn't installed."
        case .wrongApp: return "The download wasn't the expected version of Needle, so it wasn't installed."
        case .cantInstall(let reason): return reason
        }
    }
}

/// Built-in updates from GitHub releases (made by release.sh). Each release zip is signed with a
/// private key that never leaves the maintainer's Keychain; the app only installs zips that verify
/// against the public key below, so a tampered download or a hijacked GitHub account can't push
/// a bad update.
enum Updater {
    static let feedURL = URL(string: "https://api.github.com/repos/alimicious/needle/releases/latest")!

    /// The public half of the release signing key (Curve25519, raw, base64).
    static let publicKey = "jCois1PTWsNf6zctmoyUHzqyGQ1pVxvtjiDJj53hdBw="

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Compares dotted version numbers: 1.10.0 is newer than 1.9.2.
    static func isNewer(_ version: String, than other: String) -> Bool {
        let a = version.split(separator: ".").map { Int($0) ?? 0 }
        let b = other.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Asks GitHub for the latest release. Nil when it isn't newer, or has no signed zip to install.
    static func check(feed: URL = feedURL, current: String = currentVersion) async throws -> AvailableUpdate? {
        struct Release: Decodable {
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
        }
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        var request = URLRequest(url: feed)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, _) = try await URLSession.shared.data(for: request)
        let release = try JSONDecoder().decode(Release.self, from: data)
        let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard isNewer(version, than: current),
              let zip = release.assets.first(where: { $0.name == "Needle-\(version).zip" }),
              let signature = release.assets.first(where: { $0.name == "Needle-\(version).zip.sig" }) else { return nil }
        return AvailableUpdate(version: version, pageURL: release.html_url,
                               zipURL: zip.browser_download_url, signatureURL: signature.browser_download_url)
    }

    /// Downloads the update, checks its signature, unzips it and checks the app inside.
    /// Returns the new app, in a temporary folder on the same disk as `destination`.
    static func prepare(_ update: AvailableUpdate, nextTo destination: URL) async throws -> URL {
        let work = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: destination, create: true)
        let (zipData, _) = try await URLSession.shared.data(from: update.zipURL)
        let (signature, _) = try await URLSession.shared.data(from: update.signatureURL)
        guard verify(zipData, signature: signature) else { throw UpdateError.badSignature }

        let zip = work.appendingPathComponent("update.zip")
        try zipData.write(to: zip)
        try run("/usr/bin/ditto", "-x", "-k", zip.path, work.path)
        let app = work.appendingPathComponent("Needle.app")

        // Belt and braces: the same app, the version promised, and an intact code signature.
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == update.version else { throw UpdateError.wrongApp }
        try run("/usr/bin/codesign", "--verify", "--deep", "--strict", app.path)
        return app
    }

    /// Swaps the new app in where the old one is, putting the old one back if anything fails.
    static func install(_ newApp: URL, replacing appURL: URL) throws {
        if appURL.path.contains("/AppTranslocation/") {
            throw UpdateError.cantInstall("Move Needle into your Applications folder, open it from there, then try again.")
        }
        let fm = FileManager.default
        let work = newApp.deletingLastPathComponent()
        let previous = work.appendingPathComponent("Needle-previous.app")
        do {
            try fm.moveItem(at: appURL, to: previous)
        } catch {
            throw UpdateError.cantInstall("macOS didn't let Needle replace itself. Download the update from GitHub instead.")
        }
        do {
            try fm.moveItem(at: newApp, to: appURL)
        } catch {
            try? fm.moveItem(at: previous, to: appURL)
            throw UpdateError.cantInstall("Couldn't put the new version in place, so the current one was kept.")
        }
        try? fm.removeItem(at: work)
    }

    /// Quits, and reopens the app once this copy has fully exited.
    @MainActor static func relaunch(_ appURL: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$1\"", "sh", appURL.path]
        try? relauncher.run()
        NSApp.terminate(nil)
    }

    // MARK: - Signing

    static func verify(_ data: Data, signature: Data) -> Bool {
        let text = String(decoding: signature, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signatureData = Data(base64Encoded: text) else { return false }
        return key.isValidSignature(signatureData, for: data)
    }

    /// For release.sh: signs a zip with the private key (base64, read from stdin).
    static func sign(_ data: Data, privateKey base64: String) throws -> String {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw UpdateError.cantInstall("That isn't a valid signing key.")
        }
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw).signature(for: data).base64EncodedString()
    }

    private static func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.wrongApp }
    }
}

/// When to check, download and install. Checks 20 seconds after launch and every 4 hours. With
/// "Update Automatically" on (the default), a verified update installs itself as soon as the
/// scrubber and the menu are closed, and Needle relaunches into it in about a second.
@MainActor
final class Updates {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(String)
        case ready(String)      // downloaded and verified, waiting to install
        case installing
        case failed(String)
    }

    private(set) var state: State = .idle
    /// Says whether now is a good moment to relaunch (nothing open under the pointer).
    var canInstallNow: () -> Bool = { true }

    private var prepared: (update: AvailableUpdate, app: URL)?
    private var timer: Timer?
    /// GitHub, unless `--update-feed <url or local JSON file>` points it at a test release.
    /// Updates from any feed still have to carry a valid signature.
    private let feed: URL
    private static let automaticKey = "updateAutomatically"

    var automatic: Bool {
        get { UserDefaults.standard.bool(forKey: Self.automaticKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.automaticKey)
            if newValue { Task { await check(userInitiated: false) } }
        }
    }

    init() {
        UserDefaults.standard.register(defaults: [Self.automaticKey: true])
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--update-feed"), i + 1 < args.count {
            feed = args[i + 1].hasPrefix("https://") ? URL(string: args[i + 1])! : URL(fileURLWithPath: args[i + 1])
        } else {
            feed = Updater.feedURL
        }
    }

    func start() {
        Task {
            try? await Task.sleep(for: .seconds(20))
            await checkIfAutomatic()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkIfAutomatic() }
        }
    }

    private func checkIfAutomatic() async {
        guard automatic else { return }
        await check(userInitiated: false)
    }

    /// Looks for a newer release and downloads it. A background check that fails stays quiet;
    /// one the user asked for says what happened.
    func check(userInitiated: Bool) async {
        switch state {
        case .checking, .downloading, .installing: return
        case .ready:
            if userInitiated { offerInstall() }
            return
        default: break
        }
        state = .checking
        do {
            guard let update = try await Updater.check(feed: feed) else {
                state = .upToDate
                if userInitiated { tell("You're up to date", "Needle \(Updater.currentVersion) is the latest version.") }
                return
            }
            state = .downloading(update.version)
            let app = try await Updater.prepare(update, nextTo: Bundle.main.bundleURL)
            prepared = (update, app)
            state = .ready(update.version)
            Log.updates.info("update \(update.version, privacy: .public) downloaded and verified")
            if userInitiated {
                offerInstall()
            } else if automatic {
                installWhenIdle()
            }
        } catch {
            Log.updates.error("update check failed: \(error.localizedDescription, privacy: .public)")
            state = userInitiated ? .failed(error.localizedDescription) : .idle
            if userInitiated {
                tell("Couldn't check for updates", (error as? UpdateError)?.errorDescription
                     ?? "Needle couldn't reach GitHub. Check your connection and try again.")
            }
        }
    }

    /// Installs once the scrubber and the menu are closed, so it never pulls the rug mid-scrub.
    private func installWhenIdle() {
        guard case .ready = state, automatic else { return }
        if canInstallNow() {
            install()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.installWhenIdle() }
        }
    }

    func install() {
        guard case .ready = state, let prepared else { return }
        let appURL = Bundle.main.bundleURL
        // The download sits in a temporary folder macOS may have cleared since; fetch it again if so.
        guard FileManager.default.fileExists(atPath: prepared.app.path) else {
            self.prepared = nil
            state = .idle
            Task { await check(userInitiated: false) }
            return
        }
        state = .installing
        Task {
            do {
                try await Task.detached { try Updater.install(prepared.app, replacing: appURL) }.value
                Log.updates.info("installed \(prepared.update.version, privacy: .public), relaunching")
                Updater.relaunch(appURL)
            } catch {
                state = .failed(error.localizedDescription)
                tell("Couldn't install the update", error.localizedDescription)
            }
        }
    }

    // MARK: Alerts, for checks the user asked for

    private func offerInstall() {
        guard case .ready(let version) = state else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Needle \(version) is ready"
        alert.informativeText = "You have \(Updater.currentVersion). Needle will close and reopen in about a second."
        alert.addButton(withTitle: "Install and Relaunch")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { install() }
    }

    private func tell(_ title: String, _ text: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}
