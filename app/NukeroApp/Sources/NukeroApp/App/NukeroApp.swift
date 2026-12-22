import SwiftUI
import AppKit

@main
enum NukeroEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--monitor-update" {
            guard getuid() != 0, let id = UUID(uuidString: args[2]), let parent = pid_t(args[3]), parent > 1 else { exit(2) }
            let ok = UpdateTransaction.live.monitor(id: id, parent: parent) { target in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = [target.path]
                do { try process.run() } catch { return false }
                for _ in 0..<100 where process.isRunning { usleep(100_000) }
                if process.isRunning { process.terminate(); return false }
                return process.terminationStatus == 0
            }
            exit(ok ? 0 : 1)
        }
        NukeroApp.main()
    }
}

public struct NukeroApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var vm = NukeroViewModel()
    @AppStorage("showMenuBarTrafficSpeed") private var showMenuBarTrafficSpeed: Bool = false
    @Environment(\.openWindow) private var openWindow
    private let trafficMonitor = TrafficMonitorService.shared
    
    public init() {}
    
    public var body: some Scene {
        // Menu Bar Extra Item
        MenuBarExtra {
            MenuBarExtraView(vm: vm) {
                openControlCenter()
            }
        } label: {
            HStack(spacing: 4) {
                if let pauseEnd = vm.pauseEndDate, vm.presentation == .paused {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        HStack(spacing: VGPrimitives.Space.s4) {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(VGTokens.Colors.statusWarning)
                            if let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: context.date) {
                                Text(countdown)
                                    .font(VGTokens.Typography.monoCaption.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(VGTokens.Colors.statusWarning)
                            }
                        }
                    }
                } else {
                    MenuBarShieldLabel(vm: vm)
                    if showMenuBarTrafficSpeed && vm.isProtectionActive {
                        MenuBarTrafficSpeedLabel()
                    }
                }
            }
            .onAppear {
                trafficMonitor.setSpeedOnlyMonitoring(showMenuBarTrafficSpeed && vm.isProtectionActive)
                GlobalHotkeyManager.shared.configure {
                    Task { @MainActor in
                        await vm.toggleProtection()
                    }
                }
            }
            .onChange(of: showMenuBarTrafficSpeed) { _, enabled in
                trafficMonitor.setSpeedOnlyMonitoring(enabled && vm.isProtectionActive)
            }
            .onChange(of: vm.isProtectionActive) { _, active in
                trafficMonitor.setSpeedOnlyMonitoring(showMenuBarTrafficSpeed && active)
            }
            // The menu bar label is always rendered, so it hosts the reopen hook.
            .onReceive(NotificationCenter.default.publisher(for: .nukeroOpenControlCenter)) { _ in
                openControlCenter()
            }
        }
        .menuBarExtraStyle(.window)
        
        // Main Control Center Window
        Window("Nukero Control Center", id: "control-center") {
            MainContainerView(vm: vm)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 860, height: 580)
        .commands {
            CommandGroup(replacing: .textEditing) {
                Button(L("Вырезать")) { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                    .keyboardShortcut("x", modifiers: .command)
                Button(L("Скопировать")) { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
                    .keyboardShortcut("c", modifiers: .command)
                Button(L("Вставить")) { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }
                    .keyboardShortcut("v", modifiers: .command)
                Button(L("Выбрать все")) { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                    .keyboardShortcut("a", modifiers: .command)
            }
        }
    }
    
    private func openControlCenter() {
        openWindow(id: "control-center")
        // Without a Dock icon (`.accessory`) opening the window alone leaves it behind the
        // frontmost app, so activate and order it front once SwiftUI has created it.
        NSApp.activate()
        DispatchQueue.main.async {
            NSApp.activate()
            NSApp.windows
                .first { $0.identifier?.rawValue.hasPrefix("control-center") == true }?
                .makeKeyAndOrderFront(nil)
        }
    }
}

/// Isolated leaf view so 1 Hz speed updates never re-evaluate `NukeroApp.body`.
private struct MenuBarTrafficSpeedLabel: View {
    private let trafficMonitor = TrafficMonitorService.shared

    var body: some View {
        Text("↓\(VGFormatters.formatSpeedCompact(trafficMonitor.downloadSpeed)) ↑\(VGFormatters.formatSpeedCompact(trafficMonitor.uploadSpeed))")
            .font(VGTokens.Typography.monoCaption)
            .monospacedDigit()
            .lineLimit(1)
    }
}
