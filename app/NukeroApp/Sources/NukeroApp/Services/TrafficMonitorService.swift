import Foundation
import Observation
import SwiftUI

private struct ClashTrafficFrame: Codable, Sendable {
    let up: Int64
    let down: Int64
}

private actor ClashPayloadDecoder {
    private let decoder = JSONDecoder()

    func decodeSnapshot(_ data: Data) throws -> ClashConnectionSnapshot {
        try decoder.decode(ClashConnectionSnapshot.self, from: data)
    }

    func decodeTrafficFrame(_ data: Data) throws -> ClashTrafficFrame {
        try decoder.decode(ClashTrafficFrame.self, from: data)
    }
}

@MainActor
@Observable
public final class TrafficMonitorService {
    public static let shared = TrafficMonitorService()

    // MARK: - Published Properties
    public var isMonitoring: Bool = false
    public var isSpeedOnlyMonitoring: Bool = false
    public var isConnected: Bool = false
    public var connections: [ClashConnection] = []
    public private(set) var connectionsVersion: UInt64 = 0
    public var downloadTotal: Int64 = 0
    public var uploadTotal: Int64 = 0
    public var uploadSpeed: Int64 = 0
    public var downloadSpeed: Int64 = 0
    public var lastError: String? = nil
    public var lastUpdated: Date? = nil
    /// Session spend per app and speed history for the Overview (see `TrafficSessionLedger`).
    public private(set) var ledger = TrafficSessionLedger()

    // MARK: - Internal Configuration
    @ObservationIgnored private var apiUrl: String = "127.0.0.1:9090"
    @ObservationIgnored private var apiSecret: String = ""

    /// Who wants the `/connections` stream: the Traffic Monitor view and the main window (for the ledger).
    @ObservationIgnored private var connectionDemand: Set<String> = []
    @ObservationIgnored private var connectionsTask: Task<Void, Never>?
    @ObservationIgnored private var trafficTask: Task<Void, Never>?
    @ObservationIgnored private var connectionsWs: URLSessionWebSocketTask?
    @ObservationIgnored private var trafficWs: URLSessionWebSocketTask?

    private let urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 0
        return URLSession(configuration: config)
    }()

    private let payloadDecoder = ClashPayloadDecoder()

    private init() {
        if let localSecret = NukeroService.shared.readLocalApiSecret() {
            self.apiSecret = localSecret
        }
    }

    // MARK: - Configuration
    public func configure(url: String?, secret: String?) {
        var changed = false
        if let u = url, !u.isEmpty, u != self.apiUrl {
            self.apiUrl = u
            changed = true
        }
        if let s = secret, !s.isEmpty, s != self.apiSecret {
            self.apiSecret = s
            changed = true
        }
        if changed && (isMonitoring || isSpeedOnlyMonitoring) {
            restartWebSockets()
        }
    }

    // MARK: - Lifecycle Controls
    public func startMonitoring(owner: String = "traffic") {
        connectionDemand.insert(owner)
        guard !isMonitoring else { return }
        isMonitoring = true
        if apiSecret.isEmpty, let localSecret = NukeroService.shared.readLocalApiSecret() {
            apiSecret = localSecret
        }
        restartWebSockets()
    }

    /// Drops `owner`'s demand and stops the stream once nobody needs it; `nil` stops it for everyone.
    public func stopMonitoring(owner: String? = nil) {
        if let owner {
            connectionDemand.remove(owner)
            guard connectionDemand.isEmpty else { return }
        } else {
            connectionDemand.removeAll()
        }
        isMonitoring = false
        connectionsTask?.cancel()
        connectionsTask = nil
        connectionsWs?.cancel(with: .normalClosure, reason: nil)
        connectionsWs = nil
        if !isSpeedOnlyMonitoring {
            cancelTrafficTask()
            uploadSpeed = 0
            downloadSpeed = 0
        }
    }

    /// Lightweight Menu Bar speed mode: opens ONLY `/traffic` WebSocket (never `/connections`).
    public func setSpeedOnlyMonitoring(_ enabled: Bool) {
        guard isSpeedOnlyMonitoring != enabled else { return }
        isSpeedOnlyMonitoring = enabled
        if enabled {
            if apiSecret.isEmpty, let localSecret = NukeroService.shared.readLocalApiSecret() {
                apiSecret = localSecret
            }
            if trafficTask == nil {
                trafficTask = Task { [weak self] in
                    await self?.runTrafficStream()
                }
            }
        } else if !isMonitoring {
            cancelTrafficTask()
            uploadSpeed = 0
            downloadSpeed = 0
        }
    }

    private func cancelTrafficTask() {
        trafficTask?.cancel()
        trafficTask = nil
        trafficWs?.cancel(with: .normalClosure, reason: nil)
        trafficWs = nil
    }

    private func cancelTasks() {
        connectionsTask?.cancel()
        connectionsTask = nil
        connectionsWs?.cancel(with: .normalClosure, reason: nil)
        connectionsWs = nil
        cancelTrafficTask()
    }

    private func restartWebSockets() {
        cancelTasks()
        if isMonitoring {
            connectionsTask = Task { [weak self] in
                await self?.runConnectionsStream()
            }
        }
        if isMonitoring || isSpeedOnlyMonitoring {
            trafficTask = Task { [weak self] in
                await self?.runTrafficStream()
            }
        }
    }

    // MARK: - WebSocket Streams
    private func makeWebSocketRequest(path: String) -> URLRequest? {
        guard let url = URL(string: "ws://\(apiUrl)\(path)") else { return nil }
        var req = URLRequest(url: url)
        if !apiSecret.isEmpty {
            req.setValue("Bearer \(apiSecret)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func runConnectionsStream() async {
        // Immediate HTTP snapshot for instant first paint
        await fetchConnectionsOnce()

        while isMonitoring && !Task.isCancelled {
            guard let req = makeWebSocketRequest(path: "/connections") else {
                self.isConnected = false
                self.lastError = L("Некорректный адрес Clash API")
                return
            }

            let ws = urlSession.webSocketTask(with: req)
            self.connectionsWs = ws
            ws.resume()

            do {
                while isMonitoring && !Task.isCancelled {
                    let message = try await ws.receive()
                    let payloadData: Data?
                    switch message {
                    case .string(let text):
                        payloadData = text.data(using: .utf8)
                    case .data(let data):
                        payloadData = data
                    @unknown default:
                        payloadData = nil
                    }

                    if let data = payloadData {
                        let snapshot = try await payloadDecoder.decodeSnapshot(data)
                        guard isMonitoring && !Task.isCancelled else { break }
                        self.isConnected = true
                        self.lastError = nil
                        self.lastUpdated = Date()
                        self.uploadTotal = snapshot.uploadTotal
                        self.downloadTotal = snapshot.downloadTotal
                        self.connections = snapshot.connections
                        self.connectionsVersion &+= 1
                        self.ledger.ingest(
                            connections: snapshot.connections,
                            downloadTotal: snapshot.downloadTotal,
                            uploadTotal: snapshot.uploadTotal
                        ) { connection in
                            connection.metadata.processPath.map { RulesStore.canonicalProcessTarget(from: $0).name } ?? connection.processName
                        }
                    }
                }
            } catch {
                if !Task.isCancelled && isMonitoring {
                    self.isConnected = false
                    self.lastError = L("Clash API переподключение: %@", "\(error.localizedDescription)")
                }
            }

            ws.cancel(with: .goingAway, reason: nil)
            if self.connectionsWs === ws {
                self.connectionsWs = nil
            }
            if isMonitoring && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private var isTrafficStreamActive: Bool { isMonitoring || isSpeedOnlyMonitoring }

    private func runTrafficStream() async {
        while isTrafficStreamActive && !Task.isCancelled {
            guard let req = makeWebSocketRequest(path: "/traffic") else { return }
            let ws = urlSession.webSocketTask(with: req)
            self.trafficWs = ws
            ws.resume()

            do {
                while isTrafficStreamActive && !Task.isCancelled {
                    let message = try await ws.receive()
                    let payloadData: Data?
                    switch message {
                    case .string(let text):
                        payloadData = text.data(using: .utf8)
                    case .data(let data):
                        payloadData = data
                    @unknown default:
                        payloadData = nil
                    }

                    if let data = payloadData {
                        let frame = try await payloadDecoder.decodeTrafficFrame(data)
                        guard isTrafficStreamActive && !Task.isCancelled else { break }
                        self.uploadSpeed = frame.up
                        self.downloadSpeed = frame.down
                        self.ledger.recordSpeed(download: frame.down, upload: frame.up)
                    }
                }
            } catch {
                if !Task.isCancelled && isTrafficStreamActive {
                    self.uploadSpeed = 0
                    self.downloadSpeed = 0
                }
            }

            ws.cancel(with: .goingAway, reason: nil)
            if self.trafficWs === ws {
                self.trafficWs = nil
            }
            if isTrafficStreamActive && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    /// One `/connections` snapshot for the traffic history, without touching the live monitor's state.
    public func fetchSnapshot() async -> ClashConnectionSnapshot? {
        if apiSecret.isEmpty, let localSecret = NukeroService.shared.readLocalApiSecret() {
            apiSecret = localSecret
        }
        guard let requestUrl = URL(string: "http://\(apiUrl)/connections") else { return nil }
        var request = URLRequest(url: requestUrl)
        request.httpMethod = "GET"
        if !apiSecret.isEmpty {
            request.setValue("Bearer \(apiSecret)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await urlSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 64 * 1024 * 1024
        else { return nil }
        return try? await payloadDecoder.decodeSnapshot(data)
    }

    // MARK: - One-Shot HTTP Snapshot Fallback
    public func fetchConnectionsOnce() async {
        guard let requestUrl = URL(string: "http://\(apiUrl)/connections") else {
            self.isConnected = false
            self.lastError = L("Некорректный адрес Clash API")
            return
        }

        var request = URLRequest(url: requestUrl)
        request.httpMethod = "GET"
        if !apiSecret.isEmpty {
            request.setValue("Bearer \(apiSecret)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let httpResp = response as? HTTPURLResponse else { return }

            if httpResp.statusCode == 200 {
                let snapshot = try await payloadDecoder.decodeSnapshot(data)
                self.isConnected = true
                self.lastError = nil
                self.lastUpdated = Date()
                self.uploadTotal = snapshot.uploadTotal
                self.downloadTotal = snapshot.downloadTotal
                self.connections = snapshot.connections
                self.connectionsVersion &+= 1
            } else if httpResp.statusCode == 401 {
                self.isConnected = false
                self.lastError = L("401 Unauthorized: неверный секрет токена Clash API")
            } else {
                self.isConnected = false
                self.lastError = L("Ошибка Clash API: HTTP %@", "\(httpResp.statusCode)")
            }
        } catch {
            self.isConnected = false
            self.lastError = error.localizedDescription
        }
    }

    // MARK: - Close Connection
    public func closeConnection(id: String) async -> Bool {
        let endpoint = "http://\(apiUrl)/connections/\(id)"
        guard let requestUrl = URL(string: endpoint) else { return false }

        var request = URLRequest(url: requestUrl)
        request.httpMethod = "DELETE"
        if !apiSecret.isEmpty {
            request.setValue("Bearer \(apiSecret)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (_, response) = try await urlSession.data(for: request)
            if let httpResp = response as? HTTPURLResponse, (200...204).contains(httpResp.statusCode) {
                self.connections.removeAll { $0.id == id }
                self.connectionsVersion &+= 1
                return true
            }
        } catch {}
        return false
    }

    // MARK: - Close All Connections
    public func closeAllConnections() async -> Bool {
        let endpoint = "http://\(apiUrl)/connections"
        guard let requestUrl = URL(string: endpoint) else { return false }

        var request = URLRequest(url: requestUrl)
        request.httpMethod = "DELETE"
        if !apiSecret.isEmpty {
            request.setValue("Bearer \(apiSecret)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (_, response) = try await urlSession.data(for: request)
            if let httpResp = response as? HTTPURLResponse, (200...204).contains(httpResp.statusCode) {
                self.connections.removeAll()
                self.connectionsVersion &+= 1
                return true
            }
        } catch {}
        return false
    }
}
