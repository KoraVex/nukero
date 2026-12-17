import AppKit
import SwiftUI

/// Global shortcut, set right in the Settings row: a switch, and keycaps that record a new combination
/// when clicked (Esc cancels). Replaces the old separate sheet.
struct HotkeySettingRow: View {
    private var manager: GlobalHotkeyManager { GlobalHotkeyManager.shared }

    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: VGPrimitives.Space.s12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Горячая клавиша"))
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(SakugaTheme.ink)
                    Text(L("Включает и выключает защиту из любого приложения, даже когда окно Nukero закрыто"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(SakugaTheme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: VGPrimitives.Space.s12)
                SakugaCompactToggle(isOn: Binding(
                    get: { manager.isEnabled },
                    set: { newValue in
                        stopRecording()
                        let ok = manager.setEnabled(newValue)
                        errorText = ok ? nil : manager.lastRegistrationError
                    }
                ), label: L("Горячая клавиша"))
            }

            HStack(spacing: 10) {
                Button {
                    isRecording ? stopRecording() : startRecording()
                } label: {
                    Group {
                        if isRecording {
                            Text(L("Нажмите сочетание…"))
                                .font(VGTokens.Typography.captionStrong)
                                .foregroundStyle(SakugaTheme.ink)
                                .frame(minHeight: 20)
                        } else {
                            HotkeyKeycaps(display: manager.shortcut.display, isEnabled: manager.isEnabled)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(SakugaTheme.surface2))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isRecording ? SakugaTheme.accent : SakugaTheme.divider, lineWidth: isRecording ? 2 : 1.2)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!manager.isEnabled)
                .help(L("Нажмите, чтобы записать другое сочетание"))
                .accessibilityLabel(Text(L("Сочетание: %@", manager.shortcut.display)))
                .accessibilityHint(Text(L("Нажмите, чтобы записать другое сочетание")))

                Text(hint)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(errorText == nil ? SakugaTheme.dim : VGTokens.Colors.statusDanger)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                if manager.isEnabled && manager.shortcut != .default && !isRecording {
                    Button(L("Сбросить")) { apply(.default) }
                        .buttonStyle(.plain)
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(SakugaTheme.effectLine)
                        .help(L("Вернуть %@", HotkeyShortcut.default.display))
                }
            }
        }
        .onDisappear { stopRecording() }
    }

    private var hint: String {
        if let errorText { return errorText }
        if isRecording { return L("Нужен ⌘, ⌥ или ⌃. Esc — отмена.") }
        return manager.isEnabled
            ? L("Нажмите на клавиши, чтобы записать другое сочетание")
            : L("Включите, чтобы пользоваться сочетанием")
    }

    private func startRecording() {
        errorText = nil
        isRecording = true
        manager.suspendForRecording()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc
                stopRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard let shortcut = HotkeyShortcut.from(
                keyCode: event.keyCode,
                command: flags.contains(.command),
                option: flags.contains(.option),
                control: flags.contains(.control),
                shift: flags.contains(.shift),
                characters: event.charactersIgnoringModifiers
            ) else {
                errorText = L("Добавьте ⌘, ⌥ или ⌃ к клавише.")
                return nil
            }
            stopRecording()
            apply(shortcut)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        if isRecording {
            isRecording = false
            manager.resumeAfterRecording()
        }
    }

    private func apply(_ shortcut: HotkeyShortcut) {
        errorText = manager.changeShortcut(to: shortcut) ? nil : manager.lastRegistrationError
    }
}
