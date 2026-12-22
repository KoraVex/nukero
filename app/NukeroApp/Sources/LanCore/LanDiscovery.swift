import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Read-only discovery of local RFC1918 Wi-Fi/LAN devices on the physical egress interface.
/// Runs as root without `StateLock`: UDP ARP wakeup (`/24` cap), direct QU-bit mDNS (`MDNSCodec`),
/// kernel ARP table parsing, OUI / `Private MAC` vendor lookup, and bounded parallel TCP probes.
public enum LanDiscovery {
    public static let ouiVendors: [String: String] = [
        // Routers & Network
        "50:ff:20": "Keenetic", "28:28:5d": "Keenetic", "e4:18:6b": "Keenetic", "10:7b:44": "Keenetic",
        "94:83:c4": "GL.iNet",
        "50:c7:bf": "TP-Link", "b0:be:76": "TP-Link", "18:d6:c7": "TP-Link", "98:da:c4": "TP-Link",
        "c0:06:c3": "TP-Link", "d8:07:b6": "TP-Link", "ec:08:6b": "TP-Link", "f4:f2:6d": "TP-Link",
        "04:92:26": "Asus", "0c:9d:92": "Asus", "1c:87:2c": "Asus", "2c:fd:a1": "Asus",
        "38:d5:47": "Asus", "50:46:5d": "Asus", "ac:9e:17": "Asus", "f8:32:e4": "Asus",
        "48:8f:5a": "MikroTik", "64:d1:54": "MikroTik", "74:4d:28": "MikroTik", "b8:69:f4": "MikroTik",
        "c4:ad:34": "MikroTik", "cc:2d:e0": "MikroTik", "d4:ca:6d": "MikroTik", "dc:2c:6e": "MikroTik",
        "e4:8d:8c": "MikroTik",
        "04:18:d6": "Ubiquiti", "18:e8:29": "Ubiquiti", "24:5a:4c": "Ubiquiti", "44:d9:e7": "Ubiquiti",
        "68:72:51": "Ubiquiti", "74:83:c2": "Ubiquiti", "78:8a:20": "Ubiquiti", "80:2a:a8": "Ubiquiti",
        "b4:fb:e4": "Ubiquiti", "f0:9f:c2": "Ubiquiti",
        // Apple
        "00:03:93": "Apple", "00:1b:63": "Apple", "00:25:00": "Apple", "28:cf:e9": "Apple",
        "3c:15:c2": "Apple", "40:6c:8f": "Apple", "60:f8:1d": "Apple", "70:56:81": "Apple",
        "88:66:5a": "Apple", "a4:83:e7": "Apple", "ac:bc:32": "Apple", "bc:52:b7": "Apple",
        "d0:81:7a": "Apple", "f0:18:98": "Apple", "f4:5c:89": "Apple",
        // Xiaomi
        "04:cf:8c": "Xiaomi", "14:f6:5a": "Xiaomi", "28:6c:07": "Xiaomi", "34:ce:00": "Xiaomi",
        "50:64:2b": "Xiaomi", "64:09:80": "Xiaomi", "74:23:44": "Xiaomi", "78:11:dc": "Xiaomi",
        "8c:be:be": "Xiaomi", "9c:99:a0": "Xiaomi", "f0:b4:29": "Xiaomi", "f8:a4:5f": "Xiaomi",
        // Espressif (ESP32 / ESP8266)
        "18:fe:34": "Espressif", "24:0a:c4": "Espressif", "24:6f:28": "Espressif", "30:ae:a4": "Espressif",
        "3c:71:bf": "Espressif", "40:f5:20": "Espressif", "48:3f:da": "Espressif", "5c:cf:7f": "Espressif",
        "60:01:94": "Espressif", "7c:9e:bd": "Espressif", "84:0d:8e": "Espressif", "84:cc:a8": "Espressif",
        "94:b9:7e": "Espressif", "a4:cf:12": "Espressif", "ac:67:b2": "Espressif", "b4:e6:2d": "Espressif",
        "bc:dd:c2": "Espressif", "c4:4f:33": "Espressif", "cc:50:e3": "Espressif", "dc:4f:22": "Espressif",
        "ec:fa:bc": "Espressif", "f4:cf:a2": "Espressif",
        // Raspberry Pi
        "28:cd:c1": "Raspberry Pi", "b8:27:eb": "Raspberry Pi", "d8:3a:dd": "Raspberry Pi",
        "dc:a6:32": "Raspberry Pi", "e4:5f:01": "Raspberry Pi",
        // TV Boxes / SoCs (Amlogic / Rockchip)
        "00:1e:c0": "Amlogic", "0c:c6:55": "Amlogic", "10:d0:7a": "Amlogic", "20:59:a0": "Rockchip",
        "30:4a:26": "Rockchip", "90:0e:b3": "Amlogic", "c8:ff:28": "Amlogic",
        // Samsung / LG / Sony / Synology
        "00:16:32": "Samsung", "00:26:5d": "Samsung", "18:3a:2d": "Samsung", "38:01:95": "Samsung",
        "50:01:bb": "Samsung", "60:57:c8": "Samsung", "84:25:db": "Samsung", "94:35:0a": "Samsung",
        "bc:14:85": "Samsung", "cc:07:ab": "Samsung", "e4:7c:f9": "Samsung",
        "00:1c:62": "LG", "00:e0:91": "LG", "10:68:3f": "LG", "34:4d:f7": "LG",
        "64:99:5d": "LG", "a8:23:fe": "LG", "c4:36:6c": "LG",
        "00:13:a9": "Sony", "00:1a:80": "Sony", "04:5d:4b": "Sony", "30:17:c8": "Sony",
        "54:42:49": "Sony", "70:9e:29": "Sony", "ac:9b:0a": "Sony", "f8:46:1c": "Sony",
        "00:11:32": "Synology", "90:09:d0": "Synology",
    ]

    public static let discoveryTCPPorts: [(port: UInt16, label: String)] = [
        (5555, "ADB"),
        (8008, "Cast"),
        (8009, "Cast"),
        (22, "SSH"),
        (80, "Web"),
        (443, "Web"),
    ]

    private static let ipBoundIfDarwin: Int32 = 25
    private static let arpLineRegex = try? NSRegularExpression(
        pattern: #"^\S+\s+\((\d{1,3}(?:\.\d{1,3}){3})\)\s+at\s+([0-9a-fA-F:]+|\(incomplete\))\b"#
    )
    private static let ifconfigInetRegex = try? NSRegularExpression(
        pattern: #"\binet\s+(\d{1,3}(?:\.\d{1,3}){3})\s+netmask\s+0x([0-9a-fA-F]{8})\b"#
    )

    // MARK: - Pure helpers

    /// Normalize macOS `arp` MAC output (e.g. `6:42:5:1:9e:f6`) to zero-padded lowercase `aa:bb:cc:dd:ee:ff`.
    public static func normalizeMacAddress(_ rawMac: String) -> String? {
        let text = rawMac.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty, text != "(incomplete)" else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var norm: [String] = []
        norm.reserveCapacity(6)
        for part in parts {
            guard !part.isEmpty, part.count <= 2, let val = UInt8(part, radix: 16) else {
                return nil
            }
            norm.append(String(format: "%02x", val))
        }
        let mac = norm.joined(separator: ":")
        if mac == "ff:ff:ff:ff:ff:ff" || mac == "00:00:00:00:00:00" {
            return nil
        }
        return mac
    }

    /// Resolve vendor from normalized MAC OUI prefix, flagging locally administered (`Private MAC`) addresses.
    public static func lookupMacVendor(_ mac: String?) -> String? {
        guard let mac, mac.count >= 8, let firstByte = UInt8(mac.prefix(2), radix: 16) else {
            return nil
        }
        if (firstByte & 0x02) != 0 {
            return "Private MAC"
        }
        return ouiVendors[String(mac.prefix(8))]
    }

    /// Parse `arp -a -n -i <iface>` output into `[rfc1918IP: normalizedMAC]`.
    public static func parseArpTableOutput(_ arpOutput: String, localIP: String? = nil) -> [String: String] {
        guard let regex = arpLineRegex else { return [:] }
        var result: [String: String] = [:]
        for rawLine in arpOutput.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let ns = line as NSString
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges >= 3 else {
                continue
            }
            let ipStr = ns.substring(with: match.range(at: 1))
            let macRaw = ns.substring(with: match.range(at: 2))
            if let localIP, ipStr == localIP { continue }
            guard let validIP = try? LanAllowStore.validateRFC1918HostIP(ipStr),
                  let macNorm = normalizeMacAddress(macRaw) else {
                continue
            }
            result[validIP] = macNorm
        }
        return result
    }

    /// Compute local IPv4 network clamped to at most `/24` around `localIP`.
    public static func computeCappedIPv4ScanSubnet(
        localIP: String,
        netmask: String
    ) throws -> (subnet: String, hosts: [String]) {
        guard let ipVal = ipv4ToUInt32(localIP), let maskVal = ipv4ToUInt32(netmask) else {
            throw LanAllowStore.ValidationError.message("Invalid IPv4 address or netmask")
        }
        let prefixLen = maskToPrefixLength(maskVal)
        guard let prefixLen else {
            throw LanAllowStore.ValidationError.message("Non-contiguous netmask: \(netmask)")
        }
        let effectivePrefix = prefixLen < 24 ? 24 : prefixLen
        let effectiveMask: UInt32 = effectivePrefix == 0 ? 0 : (~UInt32(0) << UInt32(32 - effectivePrefix))
        let networkAddr = ipVal & effectiveMask
        let broadcastAddr = networkAddr | ~effectiveMask
        let subnetStr = "\(uint32ToIPv4(networkAddr))/\(effectivePrefix)"

        var hosts: [String] = []
        if effectivePrefix <= 30 {
            var cur = networkAddr &+ 1
            while cur < broadcastAddr {
                let candidate = uint32ToIPv4(cur)
                if candidate != localIP, let valid = try? LanAllowStore.validateRFC1918HostIP(candidate) {
                    hosts.append(valid)
                }
                cur &+= 1
            }
        }
        return (subnetStr, hosts)
    }

    /// Extract `{rfc1918_ip: clean_local_hostname}` from an mDNS response packet using `MDNSCodec`.
    public static func parseMDNSResponseNames(packet: Data, sourceIP: String? = nil) -> [String: String] {
        let parsed = MDNSCodec.parseResponse(packet: packet)
        var namesByIP: [String: String] = [:]
        for rec in parsed.aRecords {
            if namesByIP[rec.ip] == nil, let validIP = try? LanAllowStore.validateRFC1918HostIP(rec.ip) {
                namesByIP[validIP] = rec.hostname
            }
        }
        if let sourceIP, namesByIP[sourceIP] == nil, let firstSrv = parsed.srvTargets.first {
            if let validSrc = try? LanAllowStore.validateRFC1918HostIP(sourceIP) {
                namesByIP[validSrc] = firstSrv
            }
        }
        return namesByIP
    }

    /// Build a concise human-readable label for a discovered LAN device.
    public static func buildSuggestedDeviceLabel(
        isGateway: Bool,
        hostname: String?,
        vendor: String?,
        services: [String]
    ) -> String {
        let realVendor: String? = (vendor != nil && vendor != "Private MAC") ? vendor : nil
        if isGateway {
            if let realVendor { return "Роутер (\(realVendor))" }
            return "Роутер"
        }
        if let hostname, !hostname.isEmpty {
            if services.contains("ADB") && !hostname.lowercased().contains("tv") {
                return "\(hostname) (ADB)"
            }
            return hostname
        }
        if services.contains("ADB") {
            if let realVendor { return "Android TV (\(realVendor))" }
            return "Android TV (ADB)"
        }
        if services.contains("Cast") {
            if let realVendor { return "Smart TV (\(realVendor))" }
            return "Smart TV (Cast)"
        }
        if let realVendor {
            if services.contains("SSH") {
                return "\(realVendor) (SSH)"
            }
            return realVendor
        }
        if !services.isEmpty {
            return services.joined(separator: ", ")
        }
        if vendor == "Private MAC" {
            return "Устройство (Private MAC)"
        }
        return ""
    }

    /// Convert `LanDiscoverResponse` to `JSONValue` preserving explicit `null`s for optional fields.
    public static func discoverResponseJSON(_ resp: LanDiscoverResponse) -> JSONValue {
        .object([
            "interface": resp.interface.map(JSONValue.string) ?? .null,
            "subnet": resp.subnet.map(JSONValue.string) ?? .null,
            "devices": .array(resp.devices.map { d in
                .object([
                    "ip": .string(d.ip),
                    "mac": d.mac.map(JSONValue.string) ?? .null,
                    "hostname": d.hostname.map(JSONValue.string) ?? .null,
                    "vendor": d.vendor.map(JSONValue.string) ?? .null,
                    "services": .array(d.services.map(JSONValue.string)),
                    "suggested_label": .string(d.suggestedLabel),
                    "is_gateway": .bool(d.isGateway),
                ])
            }),
        ])
    }

    // MARK: - Live LAN discovery (root, no StateLock)

    public static func discoverDevices(runner: CommandRunner = BoundedProcess()) -> LanDiscoverResponse {
        let iface = PhysicalInterface.detectDefaultInterface(runner: runner) ?? "en0"
        let (localIP, netmask) = getInterfaceIPv4AndMask(iface: iface, runner: runner)
        var gatewayIP = LanAllowStore.getDefaultGatewayIP(iface: iface, runner: runner)
        if let gw = gatewayIP {
            gatewayIP = try? LanAllowStore.validateRFC1918HostIP(gw)
        }

        guard let localIP, let netmask,
              let (subnetStr, targetIPs) = try? computeCappedIPv4ScanSubnet(localIP: localIP, netmask: netmask) else {
            var devices: [LanDiscoveredDevice] = []
            if let gatewayIP {
                devices.append(LanDiscoveredDevice(
                    ip: gatewayIP,
                    mac: nil,
                    hostname: nil,
                    vendor: nil,
                    services: [],
                    suggestedLabel: "Роутер",
                    isGateway: true
                ))
            }
            return LanDiscoverResponse(interface: iface, subnet: nil, devices: devices)
        }

        let ifIndex = PhysicalInterface.interfaceIndex(for: iface)

        // 1. Non-blocking UDP ARP wakeup + direct QU-bit mDNS discovery
        wakeSubnetViaUDP(targetIPs: targetIPs, ifIndex: ifIndex)
        let mdnsNames = discoverMDNSNames(ifIndex: ifIndex, localIP: localIP, timeout: 0.85)

        // 2. Kernel ARP table for this interface
        var arpMap: [String: String] = [:]
        let resArp = runner.run("/usr/sbin/arp", ["-a", "-n", "-i", iface], timeout: 2.0)
        if resArp.succeeded {
            arpMap = parseArpTableOutput(resArp.stdout, localIP: localIP)
        }

        // 3. Merge unique RFC1918 IPs (gateway + ARP + mDNS)
        var allIPs = Set(arpMap.keys).union(mdnsNames.keys)
        if let gatewayIP, gatewayIP != localIP {
            allIPs.insert(gatewayIP)
        }

        let orderedIPs = allIPs.sorted { lhs, rhs in
            let lNotGw = (lhs != gatewayIP)
            let rNotGw = (rhs != gatewayIP)
            if lNotGw != rNotGw { return !lNotGw }
            return (ipv4ToUInt32(lhs) ?? 0) < (ipv4ToUInt32(rhs) ?? 0)
        }

        // 4. Bounded parallel TCP service probes on discovered live hosts
        let servicesMap = probeTCPServicesForHosts(ips: orderedIPs, ifIndex: ifIndex, timeout: 0.15)

        let devicesOut = orderedIPs.map { ipStr -> LanDiscoveredDevice in
            let mac = arpMap[ipStr]
            let vendor = lookupMacVendor(mac)
            let hostname = mdnsNames[ipStr]
            let services = servicesMap[ipStr] ?? []
            let isGw = (gatewayIP != nil && ipStr == gatewayIP)
            return LanDiscoveredDevice(
                ip: ipStr,
                mac: mac,
                hostname: hostname,
                vendor: vendor,
                services: services,
                suggestedLabel: buildSuggestedDeviceLabel(
                    isGateway: isGw,
                    hostname: hostname,
                    vendor: vendor,
                    services: services
                ),
                isGateway: isGw
            )
        }

        return LanDiscoverResponse(interface: iface, subnet: subnetStr, devices: devicesOut)
    }

    // MARK: - Private networking helpers

    private static func getInterfaceIPv4AndMaskNative(iface: String) -> (localIP: String?, netmask: String?)? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            if let namePtr = ifa.ifa_name,
               String(cString: namePtr) == iface,
               let addrPtr = ifa.ifa_addr,
               addrPtr.pointee.sa_family == UInt8(AF_INET),
               let maskPtr = ifa.ifa_netmask {
                let sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let maskSin = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrCopy = sin.sin_addr
                if inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ipStr = String(cString: ipBuf)
                    if let validIP = try? LanAllowStore.validateRFC1918HostIP(ipStr) {
                        let maskHostOrder = UInt32(bigEndian: maskSin.sin_addr.s_addr)
                        return (validIP, uint32ToIPv4(maskHostOrder))
                    }
                }
            }
            cursor = ifa.ifa_next
        }
        return nil
    }

    private static func getInterfaceIPv4AndMask(
        iface: String,
        runner: CommandRunner
    ) -> (localIP: String?, netmask: String?) {
        if runner is BoundedProcess, let native = getInterfaceIPv4AndMaskNative(iface: iface) {
            return native
        }
        var localIP: String? = nil
        var netmask: String? = nil

        let resIP = runner.run("/usr/sbin/ipconfig", ["getifaddr", iface], timeout: 2.0)
        if resIP.succeeded {
            let cand = resIP.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            localIP = try? LanAllowStore.validateRFC1918HostIP(cand)
        }

        if localIP != nil {
            let resMask = runner.run("/usr/sbin/ipconfig", ["getoption", iface, "subnet_mask"], timeout: 2.0)
            if resMask.succeeded {
                let cand = resMask.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                netmask = LanAllowStore.canonicalIPv4(cand)
            }
        }

        if localIP == nil || netmask == nil {
            let resIfc = runner.run("/sbin/ifconfig", [iface], timeout: 2.0)
            if resIfc.succeeded, let regex = ifconfigInetRegex {
                let ns = resIfc.stdout as NSString
                if let match = regex.firstMatch(in: resIfc.stdout, range: NSRange(location: 0, length: ns.length)),
                   match.numberOfRanges >= 3 {
                    let ipCand = ns.substring(with: match.range(at: 1))
                    let hexMask = ns.substring(with: match.range(at: 2))
                    if let validIP = try? LanAllowStore.validateRFC1918HostIP(ipCand),
                       let maskInt = UInt32(hexMask, radix: 16) {
                        localIP = validIP
                        netmask = uint32ToIPv4(maskInt)
                    }
                }
            }
        }

        return (localIP, netmask)
    }

    private static func wakeSubnetViaUDP(targetIPs: [String], ifIndex: UInt32?) {
        guard !targetIPs.isEmpty else { return }
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return }
        defer { Darwin.close(sock) }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }
        if var idx = ifIndex {
            _ = setsockopt(sock, IPPROTO_IP, ipBoundIfDarwin, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }

        var emptyByte: UInt8 = 0
        for ip in targetIPs {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(9).bigEndian
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { continue }
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(sock, &emptyByte, 0, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func discoverMDNSNames(ifIndex: UInt32?, localIP: String, timeout: TimeInterval) -> [String: String] {
        var namesByIP: [String: String] = [:]
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return namesByIP }
        defer { Darwin.close(sock) }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }
        if var idx = ifIndex {
            _ = setsockopt(sock, IPPROTO_IP, ipBoundIfDarwin, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }

        var localInAddr = in_addr()
        guard inet_pton(AF_INET, localIP, &localInAddr) == 1 else { return namesByIP }
        _ = setsockopt(sock, IPPROTO_IP, IP_MULTICAST_IF, &localInAddr, socklen_t(MemoryLayout<in_addr>.size))
        var ttl: UInt8 = 255
        _ = setsockopt(sock, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = localInAddr
        let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return namesByIP }

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = UInt16(5353).bigEndian
        guard inet_pton(AF_INET, "224.0.0.251", &destAddr.sin_addr) == 1 else { return namesByIP }

        let packet = MDNSCodec.buildQUQuery()
        let sent = packet.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafePointer(to: &destAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(sock, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent >= 0 else { return namesByIP }

        let deadline = Date().timeIntervalSinceReferenceDate + timeout
        var recvBuf = [UInt8](repeating: 0, count: 4096)

        while true {
            let remaining = deadline - Date().timeIntervalSinceReferenceDate
            if remaining <= 0 { break }
            var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1, Int((remaining * 1000.0).rounded(.up))))
            let ready = Darwin.poll(&pfd, 1, waitMs)
            if ready <= 0 { break }

            while true {
                var srcAddr = sockaddr_in()
                var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = recvBuf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return withUnsafeMutablePointer(to: &srcAddr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.recvfrom(sock, base, raw.count, 0, sa, &srcLen)
                        }
                    }
                }
                if n <= 0 { break }
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let srcIP: String?
                if inet_ntop(AF_INET, &srcAddr.sin_addr, &ipBuf, socklen_t(ipBuf.count)) != nil {
                    srcIP = String(cString: ipBuf)
                } else {
                    srcIP = nil
                }
                let data = Data(recvBuf[0..<n])
                for (ipStr, host) in parseMDNSResponseNames(packet: data, sourceIP: srcIP) {
                    if ipStr != localIP && namesByIP[ipStr] == nil {
                        namesByIP[ipStr] = host
                    }
                }
            }
        }

        return namesByIP
    }

    private static func probeTCPServicesForHosts(
        ips: [String],
        ifIndex: UInt32?,
        timeout: TimeInterval
    ) -> [String: [String]] {
        guard !ips.isEmpty else { return [:] }
        let capped = Array(ips.prefix(64))
        var servicesByIP: [String: [String]] = Dictionary(uniqueKeysWithValues: capped.map { ($0, []) })

        let tasks: [(ip: String, port: UInt16, label: String)] = capped.flatMap { ip in
            discoveryTCPPorts.map { (ip, $0.port, $0.label) }
        }
        guard !tasks.isEmpty else { return servicesByIP }

        let maxWorkers = min(32, tasks.count)
        let sem = DispatchSemaphore(value: maxWorkers)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "com.nukero.lan.tcp-probe", attributes: .concurrent)
        let lock = NSLock()
        var results = [(ip: String, label: String?)](repeating: ("", nil), count: tasks.count)

        for (idx, task) in tasks.enumerated() {
            sem.wait()
            group.enter()
            queue.async {
                let open = probeSingleTCPPort(ip: task.ip, port: task.port, ifIndex: ifIndex, timeout: timeout)
                lock.lock()
                results[idx] = (task.ip, open ? task.label : nil)
                lock.unlock()
                sem.signal()
                group.leave()
            }
        }
        group.wait()

        // Preserve deterministic port order matching Python `pool.map`.
        for (ip, label) in results {
            if let label, var list = servicesByIP[ip], !list.contains(label) {
                list.append(label)
                servicesByIP[ip] = list
            }
        }
        return servicesByIP
    }

    private static func probeSingleTCPPort(ip: String, port: UInt16, ifIndex: UInt32?, timeout: TimeInterval) -> Bool {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if var idx = ifIndex {
            _ = setsockopt(sock, IPPROTO_IP, ipBoundIfDarwin, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }
        let flags = fcntl(sock, F_GETFL, 0)
        guard flags >= 0, fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return false }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let waitMs = Int32(max(1, Int((timeout * 1000.0).rounded(.up))))
        let ready = Darwin.poll(&pfd, 1, waitMs)
        guard ready > 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else { return false }
        return soError == 0
    }

    private static func ipv4ToUInt32(_ ip: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func uint32ToIPv4(_ value: UInt32) -> String {
        let a = (value >> 24) & 0xFF
        let b = (value >> 16) & 0xFF
        let c = (value >> 8) & 0xFF
        let d = value & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    private static func maskToPrefixLength(_ mask: UInt32) -> Int? {
        // Valid contiguous netmask has leading 1-bits followed by 0-bits.
        let inverted = ~mask
        guard (inverted & (inverted &+ 1)) == 0 else { return nil }
        return mask.nonzeroBitCount
    }
}
