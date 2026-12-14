import Foundation
import Observation

@MainActor
@Observable
public final class LanAllowController {
    public var status: LanAllowStatus = .empty
    public var isLoading: Bool = false
    public var isApplying: Bool = false
    public var isDiscovering: Bool = false
    public var discoveredDevices: [LanDiscoveredDevice] = []
    public var discoveredSubnet: String? = nil
    public var hasDiscoveredOnce: Bool = false

    private let service: VPNGuardService
    private let onToast: (String, Bool) -> Void
    @ObservationIgnored private var mutationGeneration: UInt64 = 0

    public init(
        service: VPNGuardService = .shared,
        onToast: @escaping (String, Bool) -> Void
    ) {
        self.service = service
        self.onToast = onToast
    }

    public func loadStatus() async {
        guard !isLoading, !isApplying else { return }
        let capturedGen = mutationGeneration
        isLoading = true
        defer { isLoading = false }
        do {
            let fetched = try await service.fetchLanAllowStatus()
            guard !isApplying, capturedGen == mutationGeneration else { return }
            self.status = fetched
        } catch {
            // Keep existing status quietly on transient read failures
        }
    }

    public func setEnabled(_ enabled: Bool) async {
        await apply(enabled: enabled, hosts: status.hosts, successMessage: enabled
                    ? L("Доступ песочницы к локальным устройствам включён")
                    : L("Доступ песочницы к локальным устройствам выключен (Zero-LAN)"))
    }

    @discardableResult
    public func addHost(ip: String, label: String) async -> Bool {
        let trimmedIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LanAllowValidator.isValidRFC1918HostIP(trimmedIP) else {
            onToast(L("Укажите одиночный RFC1918 IPv4 (10.x, 172.16-31.x, 192.168.x)"), true)
            return false
        }
        guard !status.hosts.contains(where: { $0.ip == trimmedIP }) else {
            onToast(L("Устройство %@ уже в списке", "\(trimmedIP)"), true)
            return false
        }
        guard status.hosts.count < LanAllowValidator.maxHosts else {
            onToast(L("Достигнут лимит (%@ устройств)", "\(LanAllowValidator.maxHosts)"), true)
            return false
        }
        let cleanLabel = String(
            label.trimmingCharacters(in: .whitespacesAndNewlines)
                .filter { $0.asciiValue.map { $0 >= 32 && $0 != 127 } ?? true }
                .prefix(64)
        )
        var nextHosts = status.hosts
        nextHosts.append(LanHostEntry(ip: trimmedIP, label: cleanLabel))
        return await apply(enabled: status.enabled, hosts: nextHosts, successMessage: L("Добавлено устройство %@", "\(trimmedIP)"))
    }

    public func removeHost(ip: String) async {
        let nextHosts = status.hosts.filter { $0.ip != ip }
        await apply(enabled: status.enabled, hosts: nextHosts, successMessage: L("Удалено устройство %@", "\(ip)"))
    }

    public func addDefaultGateway() async {
        guard let gw = status.defaultGateway, LanAllowValidator.isValidRFC1918HostIP(gw) else {
            onToast(L("Шлюз по умолчанию (RFC1918) не обнаружен"), true)
            return
        }
        await addHost(ip: gw, label: L("Роутер"))
    }

    public func discoverDevices() async {
        guard !isDiscovering else { return }
        isDiscovering = true
        defer { isDiscovering = false }
        do {
            let resp = try await service.discoverLanDevices()
            self.discoveredDevices = resp.devices
            self.discoveredSubnet = resp.subnet
            self.hasDiscoveredOnce = true
        } catch {
            onToast(error.localizedDescription, true)
        }
    }

    public func clearDiscoveredDevices() {
        discoveredDevices = []
        discoveredSubnet = nil
        hasDiscoveredOnce = false
    }

    @discardableResult
    private func apply(enabled: Bool, hosts: [LanHostEntry], successMessage: String) async -> Bool {
        guard !isApplying else { return false }
        mutationGeneration &+= 1
        isApplying = true
        defer { isApplying = false }

        do {
            let resp = try await service.applyLanAllow(LanAllowApplyPayload(enabled: enabled, hosts: hosts))
            self.status = LanAllowStatus(
                enabled: resp.enabled,
                hosts: resp.hosts,
                activePfIps: resp.activePfIps,
                defaultGateway: self.status.defaultGateway
            )
            onToast(successMessage, false)
            return true
        } catch {
            onToast(L("Ошибка обновления LAN-доступа: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }
}
