import Foundation

/// RFC 3492 Punycode + basic UTS #46 label normalization (NFC, lowercase, dot separators)
/// for DNS A-record query encoding without Foundation IDNA gaps.
public enum IDNA {
    public enum IDNAError: Error, Equatable, CustomStringConvertible {
        case emptyHostname
        case emptyLabel
        case invalidLabelLength
        case invalidCharacter
        case overflow

        public var description: String {
            switch self {
            case .emptyHostname: return "Empty hostname"
            case .emptyLabel: return "Empty DNS label"
            case .invalidLabelLength: return "Invalid DNS label length"
            case .invalidCharacter: return "Invalid character in DNS label"
            case .overflow: return "Punycode integer overflow"
            }
        }
    }

    private static let base: UInt32 = 36
    private static let tmin: UInt32 = 1
    private static let tmax: UInt32 = 26
    private static let skew: UInt32 = 38
    private static let damp: UInt32 = 700
    private static let initialBias: UInt32 = 72
    private static let initialN: UInt32 = 128

    /// UTS #46 label separator code points (`.`, `。`, `．`, `｡`).
    private static let labelSeparatorValues: Set<UInt32> = [
        0x002E, // .
        0x3002, // 。
        0xFF0E, // ．
        0xFF61, // ｡
    ]

    /// The full hostname in ASCII (IDNA/Punycode, lowercase for non-ASCII labels), e.g. for display
    /// where homographs must be visible: `пример.рф` -> `xn--e1afmkfd.xn--p1ai`.
    public static func asciiHostname(_ hostname: String) throws -> String {
        try encodeLabels(hostname)
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: ".")
    }

    /// Split a hostname into ASCII/Punycode-encoded DNS labels (`1...63` bytes each).
    public static func encodeLabels(_ hostname: String) throws -> [[UInt8]] {
        let trimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IDNAError.emptyHostname
        }

        // Strip trailing label separators (matching `hostname.strip().rstrip(".")` + UTS #46 dots).
        var scalars = Array(trimmed.unicodeScalars)
        while let last = scalars.last, labelSeparatorValues.contains(last.value) {
            scalars.removeLast()
        }
        guard !scalars.isEmpty else {
            throw IDNAError.emptyHostname
        }

        var rawLabels: [String] = []
        var current: [UnicodeScalar] = []
        for s in scalars {
            if labelSeparatorValues.contains(s.value) {
                rawLabels.append(String(String.UnicodeScalarView(current)))
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(s)
            }
        }
        rawLabels.append(String(String.UnicodeScalarView(current)))

        var encoded: [[UInt8]] = []
        encoded.reserveCapacity(rawLabels.count)
        for label in rawLabels {
            encoded.append(try encodeLabel(label))
        }
        return encoded
    }

    /// Encode a single DNS label into ASCII bytes (`1...63` bytes).
    public static func encodeLabel(_ label: String) throws -> [UInt8] {
        guard !label.isEmpty else {
            throw IDNAError.emptyLabel
        }

        // Fast path: pure ASCII label.
        if label.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
            let bytes = Array(label.utf8)
            guard (1...63).contains(bytes.count) else {
                throw IDNAError.invalidLabelLength
            }
            for b in bytes {
                if b <= 0x20 || b == 0x7F {
                    throw IDNAError.invalidCharacter
                }
            }
            return bytes
        }

        // Basic UTS #46 normalization: NFC + lowercase.
        let normalized = label.precomposedStringWithCanonicalMapping.lowercased()
        let scalars = Array(normalized.unicodeScalars)
        guard !scalars.isEmpty else {
            throw IDNAError.emptyLabel
        }

        // If normalization folded to pure ASCII (e.g. Kelvin sign), return ASCII bytes.
        if scalars.allSatisfy({ $0.value < 0x80 }) {
            let bytes = Array(normalized.utf8)
            guard (1...63).contains(bytes.count) else {
                throw IDNAError.invalidLabelLength
            }
            return bytes
        }

        let puny = try punycodeEncode(scalars)
        var result: [UInt8] = [0x78, 0x6E, 0x2D, 0x2D] // "xn--"
        result.append(contentsOf: puny)
        guard (1...63).contains(result.count) else {
            throw IDNAError.invalidLabelLength
        }
        return result
    }

    /// RFC 3492 §6.3 Punycode encoding with overflow-checked arithmetic.
    public static func punycodeEncode(_ input: [UnicodeScalar]) throws -> [UInt8] {
        var n: UInt32 = initialN
        var delta: UInt32 = 0
        var bias: UInt32 = initialBias
        var output: [UInt8] = []

        for s in input where s.value < 0x80 {
            output.append(UInt8(s.value))
        }

        let basicCount = UInt32(output.count)
        var handled = basicCount
        if basicCount > 0 {
            output.append(0x2D) // '-'
        }

        let total = UInt32(input.count)
        while handled < total {
            var m: UInt32 = UInt32.max
            for s in input {
                if s.value >= n && s.value < m {
                    m = s.value
                }
            }
            guard m < UInt32.max else {
                throw IDNAError.overflow
            }

            let diff = m - n
            let stepCount = handled + 1
            let (prod, mulOverflow) = diff.multipliedReportingOverflow(by: stepCount)
            if mulOverflow { throw IDNAError.overflow }
            let (nextDelta, addOverflow) = delta.addingReportingOverflow(prod)
            if addOverflow { throw IDNAError.overflow }
            delta = nextDelta
            n = m

            for s in input {
                if s.value < n {
                    let (inc, incOverflow) = delta.addingReportingOverflow(1)
                    if incOverflow { throw IDNAError.overflow }
                    delta = inc
                } else if s.value == n {
                    var q = delta
                    var k = base
                    while true {
                        let t: UInt32
                        if k <= bias {
                            t = tmin
                        } else if k >= bias + tmax {
                            t = tmax
                        } else {
                            t = k - bias
                        }
                        if q < t {
                            break
                        }
                        let digit = t + ((q - t) % (base - t))
                        output.append(try encodeDigit(digit))
                        q = (q - t) / (base - t)
                        let (nextK, kOverflow) = k.addingReportingOverflow(base)
                        if kOverflow { throw IDNAError.overflow }
                        k = nextK
                    }
                    output.append(try encodeDigit(q))
                    bias = adapt(delta: delta, numPoints: handled + 1, firstTime: handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }
            let (d2, d2Overflow) = delta.addingReportingOverflow(1)
            if d2Overflow { throw IDNAError.overflow }
            delta = d2
            let (n2, n2Overflow) = n.addingReportingOverflow(1)
            if n2Overflow { throw IDNAError.overflow }
            n = n2
        }

        return output
    }

    private static func adapt(delta: UInt32, numPoints: UInt32, firstTime: Bool) -> UInt32 {
        var d = firstTime ? (delta / damp) : (delta >> 1)
        d += d / numPoints
        var k: UInt32 = 0
        while d > ((base - tmin) * tmax) / 2 {
            d /= (base - tmin)
            k += base
        }
        return k + (((base - tmin + 1) * d) / (d + skew))
    }

    private static func encodeDigit(_ d: UInt32) throws -> UInt8 {
        if d < 26 {
            return UInt8(0x61 + d) // 'a'...'z'
        }
        if d < 36 {
            return UInt8(0x30 + (d - 26)) // '0'...'9'
        }
        throw IDNAError.overflow
    }
}
