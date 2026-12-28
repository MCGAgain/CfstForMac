import Darwin
import Foundation

public enum CIDRBlock: Sendable, Hashable {
    case ipv4(network: UInt32, prefixLength: Int)
    case ipv6(high: UInt64, low: UInt64, prefixLength: Int)

    public var canonicalString: String {
        switch self {
        case let .ipv4(network, prefixLength):
            let ip = CIDRParser.formatIPv4(network)
            return prefixLength == 32 ? ip : "\(ip)/\(prefixLength)"
        case let .ipv6(high, low, prefixLength):
            let ip = CIDRParser.formatIPv6(high: high, low: low)
            return prefixLength == 128 ? ip : "\(ip)/\(prefixLength)"
        }
    }
}

public enum CIDRParser {
    private static let maxSubnetsPerWideIPv4CIDR = 65_536

    /// Parses a single line into a `CIDRBlock`, ignoring inline `#` comments and surrounding whitespace.
    /// Returns `nil` for blank, comment-only, or invalid lines.
    public static func parseLine(_ rawLine: String) -> CIDRBlock? {
        let withoutComment: Substring
        if let hashIndex = rawLine.firstIndex(of: "#") {
            withoutComment = rawLine[..<hashIndex]
        } else {
            withoutComment = rawLine[...]
        }

        let trimmed = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }

        let ipPart = String(parts[0])
        let prefixPart = parts.count == 2 ? String(parts[1]) : nil

        if let ipv4 = parseIPv4(ipPart) {
            let prefixLength: Int
            if let prefixPart {
                guard let parsed = parseStrictPrefix(prefixPart, max: 32) else { return nil }
                prefixLength = parsed
            } else {
                prefixLength = 32
            }
            let mask: UInt32 = prefixLength == 0 ? 0 : (~UInt32(0) << (32 - prefixLength))
            return .ipv4(network: ipv4 & mask, prefixLength: prefixLength)
        }

        if let (high, low) = parseIPv6(ipPart) {
            let prefixLength: Int
            if let prefixPart {
                guard let parsed = parseStrictPrefix(prefixPart, max: 128) else { return nil }
                prefixLength = parsed
            } else {
                prefixLength = 128
            }
            let (maskedHigh, maskedLow) = maskIPv6(high: high, low: low, prefixLength: prefixLength)
            return .ipv6(high: maskedHigh, low: maskedLow, prefixLength: prefixLength)
        }

        return nil
    }

    /// Parses all valid CIDR/IP lines from multi-line text, deduplicating identical blocks while preserving order.
    public static func parseBlocks(from text: String) -> [CIDRBlock] {
        var seen = Set<CIDRBlock>()
        var blocks: [CIDRBlock] = []
        text.enumerateLines { line, _ in
            if let block = parseLine(line), seen.insert(block).inserted {
                blocks.append(block)
            }
        }
        return blocks
    }

    /// Expands a single `CIDRBlock` into candidate IP strings using the provided RNG.
    /// - IPv4 `/32`: returned directly.
    /// - IPv4 `/31`: returns both addresses, excluding `.0` and `.255` host octets.
    /// - IPv4 `/25`...`/30`: returns all usable host addresses directly (excluding subnet network/broadcast, which also avoids `.0`/`.255`).
    /// - IPv4 `<= /24`: expands into `/24` subnets and picks 1 random host octet in `1...254` per `/24`.
    /// - IPv6 `/128`: returned directly; `< /128`: picks 1 random non-network address in the prefix.
    public static func expand<G: RandomNumberGenerator>(
        _ block: CIDRBlock,
        using rng: inout G
    ) -> [String] {
        switch block {
        case let .ipv4(network, prefixLength):
            return expandIPv4(network: network, prefixLength: prefixLength, using: &rng)
        case let .ipv6(high, low, prefixLength):
            return expandIPv6(high: high, low: low, prefixLength: prefixLength, using: &rng)
        }
    }

    /// Parses text, expands all valid blocks, deduplicates IPs, and optionally caps to `maxSamplePerRound`
    /// (`nil` or `<= 0` means unlimited).
    public static func sampleIPs<G: RandomNumberGenerator>(
        from text: String,
        maxSamplePerRound: Int? = nil,
        using rng: inout G
    ) -> [String] {
        let blocks = parseBlocks(from: text)
        return sampleIPs(from: blocks, maxSamplePerRound: maxSamplePerRound, using: &rng)
    }

    /// Convenience overload using `SystemRandomNumberGenerator`.
    public static func sampleIPs(
        from text: String,
        maxSamplePerRound: Int? = nil
    ) -> [String] {
        var rng = SystemRandomNumberGenerator()
        return sampleIPs(from: text, maxSamplePerRound: maxSamplePerRound, using: &rng)
    }

    /// Expands pre-parsed blocks, deduplicates IPs, and optionally caps to `maxSamplePerRound`.
    public static func sampleIPs<G: RandomNumberGenerator>(
        from blocks: [CIDRBlock],
        maxSamplePerRound: Int? = nil,
        using rng: inout G
    ) -> [String] {
        var seen = Set<String>()
        var candidates: [String] = []

        for block in blocks {
            for ip in expand(block, using: &rng) {
                if seen.insert(ip).inserted {
                    candidates.append(ip)
                }
            }
        }

        if let cap = maxSamplePerRound, cap > 0, candidates.count > cap {
            // Partial Fisher-Yates shuffle for deterministic O(cap) random selection.
            for i in 0..<cap {
                let j = Int.random(in: i..<candidates.count, using: &rng)
                if i != j {
                    candidates.swapAt(i, j)
                }
            }
            return Array(candidates.prefix(cap))
        }

        return candidates
    }

    // MARK: - IPv4 Helpers

    private static func expandIPv4<G: RandomNumberGenerator>(
        network: UInt32,
        prefixLength: Int,
        using rng: inout G
    ) -> [String] {
        if prefixLength == 32 {
            return [formatIPv4(network)]
        }

        if prefixLength == 31 {
            var results: [String] = []
            for offset in UInt32(0)...UInt32(1) {
                let addr = network | offset
                let lastOctet = addr & 0xFF
                if lastOctet != 0 && lastOctet != 255 {
                    results.append(formatIPv4(addr))
                }
            }
            return results
        }

        if prefixLength > 24 {
            // 25...30: return all usable host addresses directly (excluding network and broadcast).
            let hostMask: UInt32 = ~((~UInt32(0)) << (32 - prefixLength))
            let broadcast = network | hostMask
            guard broadcast > network + 1 else { return [] }

            var results: [String] = []
            results.reserveCapacity(Int(broadcast - network - 1))
            for addr in (network + 1)...(broadcast - 1) {
                let lastOctet = addr & 0xFF
                if lastOctet != 0 && lastOctet != 255 {
                    results.append(formatIPv4(addr))
                }
            }
            return results
        }

        // prefixLength <= 24: expand into /24 subnets with random host octet in 1...254.
        let subnetBits = 24 - prefixLength
        if subnetBits <= 16 {
            let subnetCount = 1 << subnetBits
            var results: [String] = []
            results.reserveCapacity(subnetCount)
            for i in 0..<subnetCount {
                let subnetBase = network &+ (UInt32(i) << 8)
                let hostOctet = UInt32.random(in: 1...254, using: &rng)
                results.append(formatIPv4(subnetBase | hostOctet))
            }
            return results
        }

        // Wide prefixes (< /8): sample bounded number of distinct /24 subnets to prevent excessive memory use.
        let maxSubnetIndex = (UInt32(1) << subnetBits) - 1
        var chosenSubnets = Set<UInt32>()
        chosenSubnets.reserveCapacity(maxSubnetsPerWideIPv4CIDR)
        var results: [String] = []
        results.reserveCapacity(maxSubnetsPerWideIPv4CIDR)

        while chosenSubnets.count < maxSubnetsPerWideIPv4CIDR {
            let index = UInt32.random(in: 0...maxSubnetIndex, using: &rng)
            if chosenSubnets.insert(index).inserted {
                let subnetBase = network &+ (index << 8)
                let hostOctet = UInt32.random(in: 1...254, using: &rng)
                results.append(formatIPv4(subnetBase | hostOctet))
            }
        }
        return results
    }

    static func parseIPv4(_ string: String) -> UInt32? {
        let octets = string.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }

        var result: UInt32 = 0
        for octet in octets {
            guard !octet.isEmpty, octet.count <= 3 else { return nil }
            if octet.count > 1 && octet.first == "0" {
                return nil
            }
            guard octet.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            guard let value = UInt32(octet), value <= 255 else { return nil }
            result = (result << 8) | value
        }
        return result
    }

    static func formatIPv4(_ address: UInt32) -> String {
        let a = (address >> 24) & 0xFF
        let b = (address >> 16) & 0xFF
        let c = (address >> 8) & 0xFF
        let d = address & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    // MARK: - IPv6 Helpers

    private static func expandIPv6<G: RandomNumberGenerator>(
        high: UInt64,
        low: UInt64,
        prefixLength: Int,
        using rng: inout G
    ) -> [String] {
        if prefixLength == 128 {
            return [formatIPv6(high: high, low: low)]
        }

        var randHigh = UInt64.random(in: UInt64.min...UInt64.max, using: &rng)
        var randLow = UInt64.random(in: UInt64.min...UInt64.max, using: &rng)

        let outHigh: UInt64
        let outLow: UInt64
        if prefixLength == 0 {
            if randHigh == 0 && randLow == 0 { randLow = 1 }
            outHigh = randHigh
            outLow = randLow
        } else if prefixLength < 64 {
            let hostMask = (~UInt64(0)) >> prefixLength
            randHigh &= hostMask
            if randHigh == 0 && randLow == 0 { randLow = 1 }
            outHigh = high | randHigh
            outLow = randLow
        } else if prefixLength == 64 {
            if randLow == 0 { randLow = 1 }
            outHigh = high
            outLow = randLow
        } else {
            let hostMask = (~UInt64(0)) >> (prefixLength - 64)
            randLow &= hostMask
            if randLow == 0 && prefixLength < 127 { randLow = 1 }
            outHigh = high
            outLow = low | randLow
        }

        return [formatIPv6(high: outHigh, low: outLow)]
    }

    static func parseIPv6(_ string: String) -> (UInt64, UInt64)? {
        guard string.contains(":"), !string.contains("%") else { return nil }
        var addr = in6_addr()
        let ok = string.withCString { cStr in
            inet_pton(AF_INET6, cStr, &addr)
        }
        guard ok == 1 else { return nil }

        return withUnsafeBytes(of: addr) { raw in
            var high: UInt64 = 0
            var low: UInt64 = 0
            for i in 0..<8 {
                high = (high << 8) | UInt64(raw[i])
            }
            for i in 8..<16 {
                low = (low << 8) | UInt64(raw[i])
            }
            return (high, low)
        }
    }

    static func maskIPv6(high: UInt64, low: UInt64, prefixLength: Int) -> (UInt64, UInt64) {
        if prefixLength == 0 {
            return (0, 0)
        } else if prefixLength < 64 {
            let mask = (~UInt64(0)) << (64 - prefixLength)
            return (high & mask, 0)
        } else if prefixLength == 64 {
            return (high, 0)
        } else if prefixLength < 128 {
            let mask = (~UInt64(0)) << (128 - prefixLength)
            return (high, low & mask)
        } else {
            return (high, low)
        }
    }

    static func formatIPv6(high: UInt64, low: UInt64) -> String {
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { raw in
            for i in 0..<8 {
                raw[i] = UInt8((high >> ((7 - i) * 8)) & 0xFF)
            }
            for i in 0..<8 {
                raw[8 + i] = UInt8((low >> ((7 - i) * 8)) & 0xFF)
            }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ptr = inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN))
        guard let ptr else { return "::" }
        return String(cString: ptr)
    }

    // MARK: - Prefix Parsing

    private static func parseStrictPrefix(_ string: String, max: Int) -> Int? {
        guard !string.isEmpty, string.count <= 3 else { return nil }
        guard string.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let value = Int(string), value >= 0, value <= max else { return nil }
        return value
    }
}
