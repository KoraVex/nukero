import Carbon
import Foundation
import Observation

/// A global shortcut as Carbon wants it, plus the label shown to the user.
public struct HotkeyShortcut: Equatable, Sendable {
    public let keyCode: UInt32
    /// Carbon modifier mask (`cmdKey | optionKey | controlKey | shiftKey`).
    public let modifiers: UInt32
    public let display: String

    public static let `default` = HotkeyShortcut(
        keyCode: UInt32(kVK_ANSI_V),
        modifiers: UInt32(cmdKey | optionKey | controlKey),
        display: "⌃⌥⌘V"
    )

    public init(keyCode: UInt32, modifiers: UInt32, display: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.display = display
    }

    /// Builds a shortcut from a recorded key press. A global shortcut must hold ⌘, ⌥ or ⌃:
    /// a bare key (or ⇧ + key) would swallow ordinary typing in every app.
    public static func from(keyCode: UInt16, command: Bool, option: Bool, control: Bool, shift: Bool, characters: String?) -> HotkeyShortcut? {
        guard command || option || control else { return nil }
        guard !modifierOnlyKeyCodes.contains(Int(keyCode)) else { return nil }
        var mods: UInt32 = 0
        var label = ""
        if control { mods |= UInt32(controlKey); label += "⌃" }
        if option { mods |= UInt32(optionKey); label += "⌥" }
        if shift { mods |= UInt32(shiftKey); label += "⇧" }
        if command { mods |= UInt32(cmdKey); label += "⌘" }
        label += keyLabel(keyCode: Int(keyCode), characters: characters)
        return HotkeyShortcut(keyCode: UInt32(keyCode), modifiers: mods, display: label)
    }

    private static let modifierOnlyKeyCodes: Set<Int> = [
        kVK_Command, kVK_RightCommand, kVK_Option, kVK_RightOption, kVK_Control, kVK_RightControl,
        kVK_Shift, kVK_RightShift, kVK_CapsLock, kVK_Function,
    ]

    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    static func keyLabel(keyCode: Int, characters: String?) -> String {
        if let named = namedKeys[keyCode] { return named }
        let chars = (characters ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return chars.isEmpty ? "#\(keyCode)" : chars
    }
}

/// Global keyboard shortcut manager using Carbon `RegisterEventHotKey` (requires zero TCC permissions).
/// Disabled by default; persisted in `UserDefaults`.
@MainActor
@Observable
public final class GlobalHotkeyManager {
    public static let shared = GlobalHotkeyManager()

    public static let enabledKey = "globalHotkeyEnabled"
    public static let keyCodeKey = "globalHotkeyKeyCode"
    public static let modifiersKey = "globalHotkeyModifiers"
    public static let displayKey = "globalHotkeyDisplay"

    @ObservationIgnored private var hotKeyRef: EventHotKeyRef?
    @ObservationIgnored private var eventHandlerRef: EventHandlerRef?
    @ObservationIgnored private var onTrigger: (() -> Void)?
    /// Bumped on every persisted change so SwiftUI views reading `isEnabled`/`shortcut` refresh.
    private var revision = 0

    public private(set) var lastRegistrationError: String? = nil

    private init() {}

    public var isEnabled: Bool {
        _ = revision
        return UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    /// The saved shortcut; `HotkeyShortcut.default` until the user records one.
    /// `object(forKey:)` (not `integer`) so key code 0 (`A`) is a valid stored value.
    public var shortcut: HotkeyShortcut {
        _ = revision
        let d = UserDefaults.standard
        guard let code = d.object(forKey: Self.keyCodeKey) as? Int,
              let mods = d.object(forKey: Self.modifiersKey) as? Int, mods > 0,
              let display = d.string(forKey: Self.displayKey), !display.isEmpty else {
            return .default
        }
        return HotkeyShortcut(keyCode: UInt32(code), modifiers: UInt32(mods), display: display)
    }

    private func persist(_ shortcut: HotkeyShortcut) {
        let d = UserDefaults.standard
        d.set(Int(shortcut.keyCode), forKey: Self.keyCodeKey)
        d.set(Int(shortcut.modifiers), forKey: Self.modifiersKey)
        d.set(shortcut.display, forKey: Self.displayKey)
        revision += 1
    }

    public func configure(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        if isEnabled {
            _ = register(shortcut)
        }
    }

    /// Switches to `newShortcut`. When enabled, the new combination must register first; if another
    /// app owns it, the previous shortcut is re-registered and kept, so a failed change never
    /// leaves the user without a working hotkey.
    @discardableResult
    public func changeShortcut(to newShortcut: HotkeyShortcut) -> Bool {
        let previous = shortcut
        guard isEnabled else {
            persist(newShortcut)
            lastRegistrationError = nil
            return true
        }
        if register(newShortcut) {
            persist(newShortcut)
            return true
        }
        let error = lastRegistrationError
        _ = register(previous)
        lastRegistrationError = error
        return false
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            let ok = register(shortcut)
            UserDefaults.standard.set(ok, forKey: Self.enabledKey)
            revision += 1
            return ok
        } else {
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            revision += 1
            unregister()
            lastRegistrationError = nil
            return true
        }
    }

    /// Registers `shortcut` with Carbon; persists nothing (callers decide what to keep).
    @discardableResult
    private func register(_ shortcut: HotkeyShortcut) -> Bool {
        unregister()
        lastRegistrationError = nil
        let keyCode = shortcut.keyCode
        let modifiers = shortcut.modifiers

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
            return false
        }
        return true
    }

    /// While the user records a new combination, the current one must not fire (it would toggle
    /// protection instead of being captured).
    public func suspendForRecording() {
        unregister()
    }

    public func resumeAfterRecording() {
        if isEnabled && hotKeyRef == nil {
            _ = register(shortcut)
        }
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
