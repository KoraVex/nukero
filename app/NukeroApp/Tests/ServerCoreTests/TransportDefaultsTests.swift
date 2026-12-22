import Foundation
import NukeroSchema
import ServerCore
import XCTest

final class TransportDefaultsTests: XCTestCase {
    func testDaemonDoesNotImposeExperimentalBufferOrKeepAlive() {
        var config: [String: JSONValue] = ["outbounds": .array([.object(["protocol": .string("vless")])])]
        XrayConfigBuilder.normalizeDaemonConfig(&config)
        XCTAssertNil(config["policy"]?["levels"]?["0"]?["bufferSize"])
        XCTAssertNil(config["outbounds"]?.arrayValue?.first?["streamSettings"]?["sockopt"]?["tcpKeepAliveInterval"])
        let policy = JSONValue.object(["levels": .object(["0": .object(["bufferSize": .int(64)])])])
        config["policy"] = policy
        XrayConfigBuilder.normalizeDaemonConfig(&config)
        XCTAssertEqual(config["policy"], policy)
    }

    func testDefaultAndExplicitMTU() throws {
        for mtu in [nil, 1360] as [Int?] {
            let config = try AWGConfig.parseConf("""
            [Interface]
            PrivateKey = \(Data(repeating: 17, count: 32).base64EncodedString())
            Address = 10.8.0.2/32
            \(mtu.map { "MTU = \($0)" } ?? "")
            [Peer]
            PublicKey = \(Data(repeating: 34, count: 32).base64EncodedString())
            Endpoint = 203.0.113.70:51820
            AllowedIPs = 0.0.0.0/0
            """)
            XCTAssertEqual(config["interface"]?["mtu"]?.intValue, mtu ?? 1280)
        }
    }
}
