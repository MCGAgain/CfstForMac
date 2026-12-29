import Foundation
import Testing
@testable import CFSpeedPoolCore

@Suite("ColoDirectory & Filtering")
struct ColoDirectoryTests {
    @Test("displayLabel formats known, N/A, empty, and unknown IATA codes")
    func displayLabelFormatting() {
        #expect(ColoDirectory.displayLabel(for: "LAX") == "LAX · 洛杉矶")
        #expect(ColoDirectory.displayLabel(for: "  sjc ") == "SJC · 圣何塞")
        #expect(ColoDirectory.displayLabel(for: "HKG") == "HKG · 香港")
        #expect(ColoDirectory.displayLabel(for: "NRT") == "NRT · 东京成田")
        #expect(ColoDirectory.displayLabel(for: "N/A") == "N/A")
        #expect(ColoDirectory.displayLabel(for: "n/a") == "N/A")
        #expect(ColoDirectory.displayLabel(for: "   ") == "N/A")
        #expect(ColoDirectory.displayLabel(for: "zzz") == "ZZZ")
    }

    @Test("resolveAllowedColos handles .any, subregion selection, whole-country fallback, and custom union")
    func resolveAllowedColosLogic() {
        // .any always returns empty set regardless of selections
        let anySet = ColoDirectory.resolveAllowedColos(
            mode: .any,
            selectedCountries: ["US"],
            selectedSubregions: ["us-west"],
            customColos: ["HKG"]
        )
        #expect(anySet.isEmpty)

        // US West only
        let usWest = ColoDirectory.resolveAllowedColos(
            mode: .byRegion,
            selectedCountries: ["US"],
            selectedSubregions: ["us-west"],
            customColos: []
        )
        #expect(usWest == Set(["LAX", "SJC", "SEA", "PDX", "LAS", "PHX", "SMF", "SAN", "SFO"]))

        // Country selected with NO subregions in selectedSubregions -> includes ALL subregions of that country
        let allJP = ColoDirectory.resolveAllowedColos(
            mode: .byRegion,
            selectedCountries: ["JP"],
            selectedSubregions: ["us-west"],
            customColos: []
        )
        #expect(allJP == Set(["NRT", "HND", "KIX", "ITM", "FUK", "OKA"]))

        // Mixed: US (only us-west) + HK (no subregions specified -> hk-all) + custom " tpe "
        let mixed = ColoDirectory.resolveAllowedColos(
            mode: .byRegion,
            selectedCountries: ["US", "HK"],
            selectedSubregions: ["us-west"],
            customColos: [" tpe ", "", "  "]
        )
        #expect(mixed.contains("LAX"))
        #expect(!mixed.contains("JFK"))
        #expect(mixed.contains("HKG"))
        #expect(mixed.contains("TPE"))
        #expect(mixed.count == 11)
    }

    @Test("summaryText produces concise Chinese summaries")
    func summaryTextFormatting() {
        #expect(
            ColoDirectory.summaryText(
                mode: .any,
                selectedCountries: ["US"],
                selectedSubregions: ["us-west"],
                customColos: []
            ) == "不限"
        )

        #expect(
            ColoDirectory.summaryText(
                mode: .byRegion,
                selectedCountries: ["US"],
                selectedSubregions: ["us-west"],
                customColos: []
            ) == "美国西部"
        )

        #expect(
            ColoDirectory.summaryText(
                mode: .byRegion,
                selectedCountries: ["US", "JP"],
                selectedSubregions: ["us-west", "jp-kanto"],
                customColos: []
            ) == "美国西部 + 日本关东/东京"
        )

        #expect(
            ColoDirectory.summaryText(
                mode: .byRegion,
                selectedCountries: ["HK", "SG"],
                selectedSubregions: [],
                customColos: [" nrt "]
            ) == "香港 + 新加坡 + NRT"
        )

        #expect(
            ColoDirectory.summaryText(
                mode: .byRegion,
                selectedCountries: [],
                selectedSubregions: [],
                customColos: []
            ) == "不限"
        )
    }

    @Test("AppConfig v2 -> v3 migration handles empty and custom coloFilter")
    func appConfigV2ToV3Migration() throws {
        // Case 1: v2 with empty coloFilter -> defaults to US West
        let v2EmptyJSON = """
        {
            "configVersion": 2,
            "coloFilter": []
        }
        """
        let migratedDefault = try JSONDecoder().decode(AppConfig.self, from: Data(v2EmptyJSON.utf8))
        #expect(migratedDefault.configVersion == 4)
        #expect(migratedDefault.coloFilterMode == .byRegion)
        #expect(migratedDefault.selectedCountries == ["US"])
        #expect(migratedDefault.selectedSubregions == ["us-west"])
        #expect(migratedDefault.coloFilter == [])
        #expect(migratedDefault.effectiveAllowedColos.contains("LAX"))
        #expect(migratedDefault.coloFilterSummary == "美国西部")

        // Case 2: v2 with custom coloFilter -> preserves custom codes, clears countries/subregions
        let v2CustomJSON = """
        {
            "configVersion": 2,
            "coloFilter": ["HKG", "NRT"]
        }
        """
        let migratedCustom = try JSONDecoder().decode(AppConfig.self, from: Data(v2CustomJSON.utf8))
        #expect(migratedCustom.configVersion == 4)
        #expect(migratedCustom.coloFilterMode == .byRegion)
        #expect(migratedCustom.selectedCountries == [])
        #expect(migratedCustom.selectedSubregions == [])
        #expect(migratedCustom.coloFilter == ["HKG", "NRT"])
        #expect(migratedCustom.effectiveAllowedColos == Set(["HKG", "NRT"]))
        #expect(migratedCustom.coloFilterSummary == "HKG/NRT")

        // Case 3: v3 with explicit .any -> preserved untouched, bumped to v4
        let v3AnyJSON = """
        {
            "configVersion": 3,
            "coloFilterMode": "any",
            "selectedCountries": [],
            "selectedSubregions": [],
            "coloFilter": []
        }
        """
        let decodedV3Any = try JSONDecoder().decode(AppConfig.self, from: Data(v3AnyJSON.utf8))
        #expect(decodedV3Any.configVersion == 4)
        #expect(decodedV3Any.coloFilterMode == .any)
        #expect(decodedV3Any.effectiveAllowedColos.isEmpty)
        #expect(decodedV3Any.coloFilterSummary == "不限")
    }

    @Test("TestProgressSnapshot.rateLimitWarning defaults to nil and updates cleanly")
    func progressSnapshotRateLimitWarning() {
        var snapshot = TestProgressSnapshot()
        #expect(snapshot.rateLimitWarning == nil)

        let msg = "测速源返回 HTTP 429 限流，建议在设置中更换自建测速 URL 或调大轮次冷却时间"
        snapshot.rateLimitWarning = msg
        #expect(snapshot.rateLimitWarning == msg)

        let copied = TestProgressSnapshot(rateLimitWarning: msg)
        #expect(copied.rateLimitWarning == msg)

        snapshot.rateLimitWarning = nil
        #expect(snapshot.rateLimitWarning == nil)
    }
}

@Suite("Live Stage 1 Colo Pre-Filtering Smoke Test")
struct Stage1ColoPreFilterLiveTests {
    @Test("Stage 1 pre-filtering passes LAX (104.21.0.155) and rejects HKG (104.19.57.38) for us-west")
    func liveStage1USWestPreFilter() async throws {
        let resolved = try #require(await InterfaceDetector.resolveNWInterface())
        let engine = SpeedTestEngine()

        var config = AppConfig()
        config.testMode = .tcping
        config.pingCount = 3
        config.pingTimeoutMs = 3000
        config.maxLatencyMs = 2000.0
        config.maxLossRate = 0.5
        config.downloadCount = 10
        config.coloFilterMode = .byRegion
        config.selectedCountries = ["US"]
        config.selectedSubregions = ["us-west"]
        config.coloFilter = []

        let candidates = await engine.runStage1Probes(
            ips: ["104.21.0.155", "104.19.57.38"],
            config: config,
            interface: resolved.interface
        )

        #expect(candidates.count == 1)
        let passed = try #require(candidates.first)
        #expect(passed.ip == "104.21.0.155")
        #expect(passed.colo == "LAX")
        #expect(passed.sent == 3)
        #expect(!candidates.contains { $0.ip == "104.19.57.38" })
    }

    @Test("Stage 1 colo pre-filtering succeeds on 172.66.44.217 via www.cloudflare.com/cdn-cgi/trace even when testURL is speed.cloudflare.com")
    func liveStage1DecoupledFromSpeedCloudflareURL() async throws {
        let resolved = try #require(await InterfaceDetector.resolveNWInterface())
        let engine = SpeedTestEngine()

        var config = AppConfig()
        config.testURL = "https://speed.cloudflare.com/__down?bytes=50000000"
        config.testMode = .tcping
        config.pingCount = 2
        config.pingTimeoutMs = 3000
        config.maxLatencyMs = 2000.0
        config.maxLossRate = 0.5
        config.downloadCount = 10
        config.coloFilterMode = .byRegion
        config.selectedCountries = ["US"]
        config.selectedSubregions = ["us-west"]
        config.coloFilter = []

        let candidates = await engine.runStage1Probes(
            ips: ["172.66.44.217"],
            config: config,
            interface: resolved.interface
        )

        #expect(candidates.count == 1)
        let passed = try #require(candidates.first)
        #expect(passed.ip == "172.66.44.217")
        let colo = try #require(passed.colo)
        #expect(config.effectiveAllowedColos.contains(colo))
        #expect(passed.sent == 2)
    }
}
