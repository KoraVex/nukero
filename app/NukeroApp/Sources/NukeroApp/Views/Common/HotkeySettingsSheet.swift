import AppKit
import SwiftUI

/// Global shortcut settings: on/off, record a new combination, reset to ⌃⌥⌘V.
struct HotkeySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel

    @State private var enabled: Bool = GlobalHotkeyManager.shared.isEnabled
    @State private var current: HotkeyShortcut = GlobalHotkeyManager.shared.shortcut
    @State private var isRecording: Bool = false
    @State private var monitor: Any?
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 0) {
            Text(L("Глобальный хоткей"))
                .font(VGTokens.Typography.sheetTitle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(alignment: .leading, spacing: 14) {
                SakugaCheckbox(isChecked: Binding(
                    get: { enabled },
                    set: { newValue in
                        let ok = GlobalHotkeyManager.shared.setEnabled(newValue)
                        enabled = GlobalHotkeyManager.shared.isEnabled
                        errorText = ok ? nil : GlobalHotkeyManager.shared.lastRegistrationError
                    }
                ), label: L("Включать и выключать защиту сочетанием клавиш"))

                HStack(spacing: 10) {
                    Text(L("Сочетание:"))
                        .font(VGTokens.Typography.caption)
                    Text(isRecording ? L("Нажмите сочетание…") : current.display)
                        .font(VGTokens.Typography.monoCaption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isRecording ? VGTokens.Colors.accentPrimary : VGTokens.Colors.textSecondary.opacity(0.4))
                        )
                    Spacer()
                    SakugaButton(isRecording ? L("Отмена") : L("Записать"), variant: .secondary, impact: .light, compact: true) {
                        isRecording ? stopRecording() : startRecording()
                    }
                    SakugaButton(L("Сбросить"), variant: .secondary, impact: .light, compact: true) {
                        apply(.default)
                    }
                    .disabled(isRecording || current == .default)
                }

                Text(L("Нужен хотя бы один из модификаторов ⌘, ⌥ или ⌃. Esc отменяет запись."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)

                if let errorText {
                    Text(errorText)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                Spacer()
                SakugaButton(L("Готово"), variant: .primary, impact: .medium, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isRecording)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 460)
        .background(SakugaTheme.background)
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        errorText = nil
        isRecording = true
        GlobalHotkeyManager.shared.suspendForRecording()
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
            GlobalHotkeyManager.shared.resumeAfterRecording()
        }
    }

    private func apply(_ shortcut: HotkeyShortcut) {
        if GlobalHotkeyManager.shared.changeShortcut(to: shortcut) {
            errorText = nil
        } else {
            errorText = GlobalHotkeyManager.shared.lastRegistrationError
        }
        current = GlobalHotkeyManager.shared.shortcut
        enabled = GlobalHotkeyManager.shared.isEnabled
    }
}
