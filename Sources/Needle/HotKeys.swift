import AppKit
import Carbon.HIToolbox

/// Needle's keyboard shortcuts, which work whichever app is in front: ⌃⌥⇧ with Space, ← → or N.
/// System-wide hot keys (Carbon's RegisterEventHotKey) need no permission, unlike watching every key.
@MainActor
final class HotKeys {
    enum Action: UInt32, CaseIterable {
        case playPause = 1
        case back
        case forward
        case showSong

        var title: String {
            switch self {
            case .playPause: "Play or Pause"
            case .back: "Back 10 Seconds"
            case .forward: "Forward 10 Seconds"
            case .showSong: "Show What's Playing"
            }
        }

        fileprivate var keyCode: Int {
            switch self {
            case .playPause: kVK_Space
            case .back: kVK_LeftArrow
            case .forward: kVK_RightArrow
            case .showSong: kVK_ANSI_N
            }
        }

        /// For showing the shortcut in a menu.
        var keyEquivalent: String {
            switch self {
            case .playPause: " "
            case .back: String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
            case .forward: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
            case .showSong: "n"
            }
        }
    }

    static let modifierFlags: NSEvent.ModifierFlags = [.control, .option, .shift]
    private static let carbonModifiers = UInt32(controlKey | optionKey | shiftKey)
    private static let signature: OSType = 0x4E44_4C45  // 'NDLE'

    var onAction: ((Action) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private(set) var enabled = false

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        on ? register() : unregister()
    }

    private func register() {
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let me = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr, id.signature == HotKeys.signature, let action = Action(rawValue: id.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                let keys = Unmanaged<HotKeys>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { keys.onAction?(action) }
                return noErr
            }, 1, &type, me, &handler)
        }
        for action in Action.allCases {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let status = RegisterEventHotKey(UInt32(action.keyCode), Self.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                refs.append(ref)
            } else {
                Log.strip.notice("shortcut \(action.title, privacy: .public) not registered: \(status, privacy: .public)")
            }
        }
    }

    private func unregister() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }
}
