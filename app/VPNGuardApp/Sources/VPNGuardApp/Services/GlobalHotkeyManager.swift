import Carbon
import Foundation

/// Global keyboard shortcut manager using Carbon `RegisterEventHotKey` (requires zero TCC permissions).
/// Disabled by default; persisted in `UserDefaults`.
@MainActor
public final class GlobalHotkeyManager {
    public static let shared = GlobalHotkeyManager()

    public static let enabledKey = "globalHotkeyEnabled"
    public static let keyCodeKey = "globalHotkeyKeyCode"
    public static let modifiersKey = "globalHotkeyModifiers"

    /// Default shortcut: Control + Option + Command + V
    public static let defaultKeyCode: UInt32 = UInt32(kVK_ANSI_V)
    public static let defaultModifiers: UInt32 = UInt32(cmdKey | optionKey | controlKey)

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    public private(set) var lastRegistrationError: String? = nil

    private init() {}

    public var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    public var keyCode: UInt32 {
        let stored = UserDefaults.standard.integer(forKey: Self.keyCodeKey)
        return stored > 0 ? UInt32(stored) : Self.defaultKeyCode
    }

    public var modifiers: UInt32 {
        let stored = UserDefaults.standard.integer(forKey: Self.modifiersKey)
        return stored > 0 ? UInt32(stored) : Self.defaultModifiers
    }

    public func configure(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        if isEnabled {
            _ = register(keyCode: keyCode, modifiers: modifiers)
        }
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if enabled {
            return register(keyCode: keyCode, modifiers: modifiers)
        } else {
            unregister()
            lastRegistrationError = nil
            return true
        }
    }

    @discardableResult
    public func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        unregister()
        lastRegistrationError = nil

        UserDefaults.standard.set(Int(keyCode), forKey: Self.keyCodeKey)
        UserDefaults.standard.set(Int(modifiers), forKey: Self.modifiersKey)

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    mgr.onTrigger?()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        guard installStatus == noErr else {
            lastRegistrationError = L("Не удалось установить обработчик горячих клавиш (код %@)", "\(installStatus)")
            return false
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x5650_4E47), id: 1) // 'VPNG'
        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if regStatus != noErr {
            unregister()
            lastRegistrationError = L("Сочетание клавиш уже занято другим приложением (код %@)", "\(regStatus)")
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            return false
        }
        return true
    }

    public func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }
}
