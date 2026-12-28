import Foundation
import Testing
@testable import CFSpeedPoolCore

/// Deterministic SplitMix64 PRNG for reproducible tests.
struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@Suite("CIDRParser")
struct CIDRParserTests {
    @Test func expandsSlash24WithValidHostOctetAndDeterministicRNG() {
        var rng1 = SeededRNG(seed: 42)
        var rng2 = SeededRNG(seed: 42)

        let ips1 = CIDRParser.sampleIPs(from: "172.64.229.0/24", using: &rng1)
        let ips2 = CIDRParser.sampleIPs(from: "172.64.229.0/24", using: &rng2)

        #expect(ips1 == ips2)
        #expect(ips1.count == 1)

        let parts = ips1[0].split(separator: ".").compactMap { Int($0) }
        #expect(parts.count == 4)
        #expect(parts[0] == 172 && parts[1] == 64 && parts[2] == 229)
        #expect(parts[3] >= 1 && parts[3] <= 254)
    }

    @Test func neverGeneratesZeroOr255HostOctetAcrossManySamples() {
        var rng = SeededRNG(seed: 12345)
        for _ in 0..<500 {
            let ips = CIDRParser.sampleIPs(from: "104.16.10.0/24", using: &rng)
            let lastOctet = Int(ips[0].split(separator: ".").last!)!
            #expect(lastOctet >= 1 && lastOctet <= 254)
        }
    }

    @Test func expandsSlash12Into4096DistinctSlash24Subnets() {
        var rng = SeededRNG(seed: 99)
        let ips = CIDRParser.sampleIPs(from: "104.16.0.0/12", maxSamplePerRound: nil, using: &rng)

        #expect(ips.count == 4096)

        var seenSubnets = Set<String>()
        for ip in ips {
            let octets = ip.split(separator: ".").compactMap { Int($0) }
            #expect(octets.count == 4)
            #expect(octets[0] == 104)
            #expect(octets[1] >= 16 && octets[1] <= 31)
            #expect(octets[3] >= 1 && octets[3] <= 254)
            seenSubnets.insert("\(octets[0]).\(octets[1]).\(octets[2])")
        }
        #expect(seenSubnets.count == 4096)
    }

    @Test func handlesSlash32AndBareIPv4Directly() {
        var rng = SeededRNG(seed: 1)
        let text = """
        104.16.252.175/32
        1.1.1.1
        104.16.252.175
        """
        let ips = CIDRParser.sampleIPs(from: text, using: &rng)
        #expect(ips == ["104.16.252.175", "1.1.1.1"])
    }

    @Test func handlesSubnetsSmallerThanSlash24Directly() {
        var rng = SeededRNG(seed: 7)

        let lowHalf = CIDRParser.sampleIPs(from: "104.16.1.0/25", using: &rng)
        #expect(lowHalf.count == 126)
        #expect(lowHalf.first == "104.16.1.1")
        #expect(lowHalf.last == "104.16.1.126")

        let highHalf = CIDRParser.sampleIPs(from: "104.16.1.128/25", using: &rng)
        #expect(highHalf.count == 126)
        #expect(highHalf.first == "104.16.1.129")
        #expect(highHalf.last == "104.16.1.254")

        let slash30 = CIDRParser.sampleIPs(from: "104.16.1.0/30", using: &rng)
        #expect(slash30 == ["104.16.1.1", "104.16.1.2"])

        let slash31Mid = CIDRParser.sampleIPs(from: "104.16.1.4/31", using: &rng)
        #expect(slash31Mid == ["104.16.1.4", "104.16.1.5"])

        let slash31Edge = CIDRParser.sampleIPs(from: "104.16.1.0/31", using: &rng)
        #expect(slash31Edge == ["104.16.1.1"])
    }

    @Test func handlesIPv6SingleAndCIDR() {
        var rng = SeededRNG(seed: 2026)
        let text = """
        2606:4700::1
        2606:4700::2/128
        2606:4700:10::/48
        """
        let ips = CIDRParser.sampleIPs(from: text, using: &rng)
        #expect(ips.count == 3)
        #expect(ips[0] == "2606:4700::1")
        #expect(ips[1] == "2606:4700::2")
        #expect(ips[2].hasPrefix("2606:4700:10:"))
    }

    @Test func ignoresCommentsBlankLinesCRLFAndInvalidLines() {
        var rng = SeededRNG(seed: 11)
        let input = "\r\n# Full line comment\r\n   \r\n104.16.1.5/32 # inline comment\r\nnot-an-ip\r\n999.1.1.1/24\r\n104.16.1.1/33\r\n104.16.1.1/-1\r\n01.2.3.4/32\r\n104.16.2.0/24\r\n"
        let ips = CIDRParser.sampleIPs(from: input, using: &rng)
        #expect(ips.count == 2)
        #expect(ips[0] == "104.16.1.5")
        #expect(ips[1].hasPrefix("104.16.2."))
    }

    @Test func respectsMaxSamplePerRoundCapAndUnlimitedModes() {
        var rng1 = SeededRNG(seed: 77)
        let capped = CIDRParser.sampleIPs(from: "104.16.0.0/16", maxSamplePerRound: 50, using: &rng1)
        #expect(capped.count == 50)
        #expect(Set(capped).count == 50)

        var rng2 = SeededRNG(seed: 77)
        let cappedAgain = CIDRParser.sampleIPs(from: "104.16.0.0/16", maxSamplePerRound: 50, using: &rng2)
        #expect(capped == cappedAgain)

        var rng3 = SeededRNG(seed: 77)
        let unlimitedZero = CIDRParser.sampleIPs(from: "104.16.0.0/16", maxSamplePerRound: 0, using: &rng3)
        #expect(unlimitedZero.count == 256)

        var rng4 = SeededRNG(seed: 77)
        let unlimitedNil = CIDRParser.sampleIPs(from: "104.16.0.0/16", maxSamplePerRound: nil, using: &rng4)
        #expect(unlimitedNil.count == 256)
    }
}
