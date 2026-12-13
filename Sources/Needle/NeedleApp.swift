import AppKit
import CryptoKit
import SwiftUI

@main
struct NeedleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Flags.handle()
    }

    var body: some Scene {
        Settings { EmptyView() }  // the real UI is AppKit windows owned by StatusController
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = StatusController(player: Player())
        statusController = controller
        let args = CommandLine.arguments
        // --selftest [file]  open the real panel, report where it landed and what it shows, quit.
        // Launch with `open App --args --selftest file` so macOS treats Needle (not the shell) as
        // the app asking the music app, which is whose permission counts.
        if let i = args.firstIndex(of: "--selftest") {
            controller.selfTest(output: i + 1 < args.count ? args[i + 1] : nil)
        }
        // Checks GitHub for a newer release shortly after launch, then every few hours.
        if !args.contains("--selftest") && !args.contains("--menu-demo") && !args.contains("--card-demo") && !args.contains("--switch-test")
            && !args.contains("--hover-test") && !args.contains("--stuck-test") && !args.contains("--eyes-demo")
            && !args.contains("--settings-demo") { controller.updates.start() }
        // --demo [seconds]  hold the scrubber open, for screenshots
        if let i = args.firstIndex(of: "--demo") {
            controller.demo(seconds: i + 1 < args.count ? Double(args[i + 1]) ?? 8 : 8)
        }
        // --switch-test  shuffle and repeat on and back off in the music app, reading back each time
        if args.contains("--switch-test") { controller.switchTest() }
        // --hover-test  open the scrubber twice in quick succession and report any width change made while the item draws
        if args.contains("--hover-test") { controller.hoverTest() }
        // --eyes-demo  the new-song reaction (wide eyes) twice, then quit
        if args.contains("--eyes-demo") { controller.eyesDemo() }
        // --stuck-test  pretend the music app is closed while it runs, and check Needle finds it again
        if args.contains("--stuck-test") { controller.stuckTest() }
        // --card-demo [seconds]  show the new-song card, for screenshots
        if let i = args.firstIndex(of: "--card-demo") {
            controller.cardDemo(seconds: i + 1 < args.count ? Double(args[i + 1]) ?? 4 : 4)
        }
        // --settings-demo [seconds]  open the settings panel, for screenshots
        if let i = args.firstIndex(of: "--settings-demo") {
            controller.settingsDemo(seconds: i + 1 < args.count ? Double(args[i + 1]) ?? 4 : 4)
        }
        // --menu-demo [seconds]  open the right-click menu on its own, for screenshots
        if let i = args.firstIndex(of: "--menu-demo") {
            controller.menuDemo(seconds: i + 1 < args.count ? Double(args[i + 1]) ?? 4 : 4)
        }
    }
}

/// Build, release and debug flags. Each one does its job and exits.
///   --iconset <dir>  write the app icon at every size, for build.sh
///   --render <png>   draw the menu bar item in several states, light and dark, to <png>-menubar.png
/// For release.sh:
///   --generate-update-key            print a new private key, then its public key
///   --sign-update <zip>              sign with the private key read from stdin
///   --verify-update <zip> <sig>      check a signature against the built-in public key
///   --test-update <feed> <dir> [--pretend-version x]
///                                    run a whole update from a feed (a URL or a local JSON file)
///                                    into <dir>/Needle.app, without touching the running app
enum Flags {
    @MainActor
    static func handle() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--iconset"), i + 1 < args.count {
            AppIcon.writeIconset(to: args[i + 1])
            exit(0)
        }
        if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
            Preview.render(to: args[i + 1])
            exit(0)
        }
        // --check-scripts  compile every AppleScript for both apps, without sending anything
        if args.contains("--check-scripts") {
            var failed = false
            for source in Source.allCases {
                for check in Bridge(source: source).checkScripts() {
                    print("\(source.name) \(check.name): \(check.error ?? "ok")")
                    failed = failed || check.error != nil
                }
            }
            exit(failed ? 1 : 0)
        }
        if args.contains("--generate-update-key") {
            let key = Curve25519.Signing.PrivateKey()
            print(key.rawRepresentation.base64EncodedString())
            print(key.publicKey.rawRepresentation.base64EncodedString())
            exit(0)
        }
        if let i = args.firstIndex(of: "--sign-update"), i + 1 < args.count {
            let privateKey = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            guard let zip = try? Data(contentsOf: URL(fileURLWithPath: args[i + 1])),
                  let signature = try? Updater.sign(zip, privateKey: privateKey) else { print("Couldn't sign"); exit(1) }
            print(signature)
            exit(0)
        }
        if let i = args.firstIndex(of: "--verify-update"), i + 2 < args.count {
            let zip = (try? Data(contentsOf: URL(fileURLWithPath: args[i + 1]))) ?? Data()
            let signature = (try? Data(contentsOf: URL(fileURLWithPath: args[i + 2]))) ?? Data()
            let valid = Updater.verify(zip, signature: signature)
            print(valid ? "signature ok" : "signature INVALID")
            exit(valid ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--test-update"), i + 2 < args.count {
            let pretend = args.firstIndex(of: "--pretend-version").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            let feed = args[i + 1].hasPrefix("https://") ? URL(string: args[i + 1])! : URL(fileURLWithPath: args[i + 1])
            testUpdate(feed: feed, into: URL(fileURLWithPath: args[i + 2]), current: pretend ?? Updater.currentVersion)
        }
    }

    private static func testUpdate(feed: URL, into dir: URL, current: String) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                guard let update = try await Updater.check(feed: feed, current: current) else {
                    print("no signed update newer than \(current)")
                    exit(0)
                }
                print("found \(update.version)")
                let target = dir.appendingPathComponent("Needle.app")
                let app = try await Updater.prepare(update, nextTo: target)
                print("downloaded and verified")
                try Updater.install(app, replacing: target)
                print("installed into \(dir.lastPathComponent)")
            } catch {
                print("update failed: \(error.localizedDescription)")
                exit(1)
            }
            done.signal()
        }
        done.wait()
        exit(0)
    }
}
