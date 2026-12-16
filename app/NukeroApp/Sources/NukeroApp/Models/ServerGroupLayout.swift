import Foundation

/// Order of server groups on the Servers tab ("own" servers and one group per subscription).
/// The owner's stored order wins; groups it does not know yet are appended in their natural order,
/// and stored ids that no longer exist are dropped.
public enum ServerGroupLayout {
    public static let ownGroupId = "own"
    public static let orderDefaultsKey = "serverGroupOrder"

    public static func ordered(available: [String], stored: [String]) -> [String] {
        let present = Set(available)
        var seen = Set<String>()
        var result: [String] = []
        for id in stored where present.contains(id) && seen.insert(id).inserted {
            result.append(id)
        }
        for id in available where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    public static func move(_ order: [String], from: Int, to: Int) -> [String] {
        guard order.indices.contains(from) else { return order }
        let target = min(max(to, 0), order.count - 1)
        guard target != from else { return order }
        var next = order
        let id = next.remove(at: from)
        next.insert(id, at: target)
        return next
    }

    public static func decode(_ raw: String) -> [String] {
        raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    public static func encode(_ order: [String]) -> String {
        order.joined(separator: "\n")
    }
}
