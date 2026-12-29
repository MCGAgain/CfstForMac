import Foundation
import Testing
@testable import CFSpeedPoolCore

@Suite("AppConfig & IPSourceManager")
struct AppConfigAndSourceTests {
    @Test func appConfigDefaultsAndAtomicRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config.json")

        // Missing file returns default config
        let defaultLoaded = try AppConfig.load(from: configURL)
        #expect(defaultLoaded == AppConfig())
        #expect(defaultLoaded.configVersion == 4)
        #expect(defaultLoaded.benchmarkMode == .directHTTP)
        #expect(defaultLoaded.proxyDownloadDurationSec == 5.0)
        #expect(defaultLoaded.proxyDownloadMaxMB == 15.0)
        #expect(defaultLoaded.maxAutoRounds == 0)
        #expect(defaultLoaded.coloFilterMode == .byRegion)
        #expect(defaultLoaded.selectedCountries == ["US"])
        #expect(defaultLoaded.selectedSubregions == ["us-west"])
        #expect(defaultLoaded.coloFilter == [])
        #expect(defaultLoaded.expectedCountryCode == "CN")
        #expect(defaultLoaded.concurrency == 80)
        #expect(defaultLoaded.maxSamplePerRound == 500)
        #expect(defaultLoaded.downloadDurationSec == 10.0)
        #expect(defaultLoaded.maxLatencyMs == 1000.0)
        #expect(defaultLoaded.maxLossRate == 0.25)
        #expect(defaultLoaded.speedWeight == 0.65)
        #expect(defaultLoaded.speedReferenceMode == .adaptive)
        #expect(defaultLoaded.poolCapacity == 100)
        #expect(defaultLoaded.lanSharePort == 18080)
        #expect(defaultLoaded.lanSyncPeers == [])
        #expect(defaultLoaded.lanAutoSyncAfterRound == false)

        // Mutate and save atomically
        var custom = AppConfig()
        custom.selectedInterfaceName = "en1"
        custom.concurrency = 200
        custom.testMode = .httping
        custom.speedReferenceMode = .manual
        custom.manualSpeedReferenceMBps = 35.0
        custom.coloFilter = ["HKG", "NRT"]
        custom.lanShareEnabled = true
        custom.lanSyncPeers = ["192.168.88.10:18080", "http://192.168.88.11:18080"]
        custom.lanAutoSyncAfterRound = true

        try custom.save(to: configURL)
        let reloaded = try AppConfig.load(from: configURL)
        #expect(reloaded == custom)

        // Ensure no leftover .tmp files in directory
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(files == ["config.json"])
    }

    @Test func appConfigDecodesPartialJSONWithDefaults() throws {
        let json = #"{"poolCapacity": 25, "expectedCountryCode": "US"}"#
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(decoded.configVersion == 4)
        #expect(decoded.poolCapacity == 25)
        #expect(decoded.expectedCountryCode == "US")
        #expect(decoded.port == 443)
        #expect(decoded.speedWeight == 0.65)
        #expect(decoded.maxLatencyMs == 1000.0)
        #expect(decoded.maxLossRate == 0.25)
        #expect(decoded.coloFilterMode == .byRegion)
        #expect(decoded.selectedCountries == ["US"])
        #expect(decoded.selectedSubregions == ["us-west"])
        #expect(decoded.lanSyncPeers == [])
        #expect(decoded.lanAutoSyncAfterRound == false)
    }

    @Test func appConfigMigratesV1DefaultsToV2AndPreservesCustomValues() throws {
        // Legacy v1 JSON (no configVersion) with exact v1 defaults -> migrated to v2 defaults
        let v1DefaultsJSON = """
        {
            "concurrency": 150,
            "maxSamplePerRound": 300,
            "downloadDurationSec": 8.0,
            "maxLatencyMs": 250.0,
            "maxLossRate": 0.0
        }
        """
        let migrated = try JSONDecoder().decode(AppConfig.self, from: Data(v1DefaultsJSON.utf8))
        #expect(migrated.configVersion == 4)
        #expect(migrated.concurrency == 80)
        #expect(migrated.maxSamplePerRound == 500)
        #expect(migrated.downloadDurationSec == 10.0)
        #expect(migrated.maxLatencyMs == 1000.0)
        #expect(migrated.maxLossRate == 0.25)
        #expect(migrated.coloFilterMode == .byRegion)
        #expect(migrated.selectedCountries == ["US"])
        #expect(migrated.selectedSubregions == ["us-west"])

        // Legacy v1 JSON with custom user values -> preserved untouched, version bumped to 3
        let v1CustomJSON = """
        {
            "concurrency": 100,
            "maxSamplePerRound": 400,
            "downloadDurationSec": 6.0,
            "maxLatencyMs": 180.0,
            "maxLossRate": 0.1
        }
        """
        let preserved = try JSONDecoder().decode(AppConfig.self, from: Data(v1CustomJSON.utf8))
        #expect(preserved.configVersion == 4)
        #expect(preserved.concurrency == 100)
        #expect(preserved.maxSamplePerRound == 400)
        #expect(preserved.downloadDurationSec == 6.0)
        #expect(preserved.maxLatencyMs == 180.0)
        #expect(preserved.maxLossRate == 0.1)

        // Explicit v2 JSON with values that happen to match old v1 defaults -> NOT migrated for v1->v2, bumped to v3 for colo
        let v2ExplicitJSON = """
        {
            "configVersion": 2,
            "concurrency": 150,
            "maxSamplePerRound": 300,
            "downloadDurationSec": 8.0,
            "maxLatencyMs": 250.0,
            "maxLossRate": 0.0
        }
        """
        let v2Decoded = try JSONDecoder().decode(AppConfig.self, from: Data(v2ExplicitJSON.utf8))
        #expect(v2Decoded.configVersion == 4)
        #expect(v2Decoded.concurrency == 150)
        #expect(v2Decoded.maxSamplePerRound == 300)
        #expect(v2Decoded.downloadDurationSec == 8.0)
        #expect(v2Decoded.maxLatencyMs == 250.0)
        #expect(v2Decoded.maxLossRate == 0.0)
        #expect(v2Decoded.coloFilterMode == .byRegion)
        #expect(v2Decoded.selectedCountries == ["US"])
        #expect(v2Decoded.selectedSubregions == ["us-west"])
    }

    @Test func ipSourceManagerLoadsBundledDefaultsAndMergesCustomAndFile() throws {
        let defaultText = try IPSourceManager.loadDefaultCIDRText()
        let defaultBlocks = CIDRParser.parseBlocks(from: defaultText)
        #expect(defaultBlocks.count == 25)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolSourceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let importedFile = tempDir.appendingPathComponent("custom.txt")
        try "1.1.1.1\n172.64.229.0/24\n".write(to: importedFile, atomically: true, encoding: .utf8)

        var manager = IPSourceManager(
            useBuiltInDefaults: true,
            customCIDRText: "1.1.1.1/32\n8.8.8.8\n"
        )
        try manager.importFile(at: importedFile)

        // 25 built-in + 1.1.1.1 + 8.8.8.8 (172.64.229.0/24 and 1.1.1.1 deduplicated)
        let active = try manager.activeCIDRStrings()
        #expect(active.count == 27)
        #expect(active.contains("1.1.1.1"))
        #expect(active.contains("8.8.8.8"))

        var rng = SeededRNG(seed: 123)
        let candidates = try manager.generateCandidates(maxSamplePerRound: 100, using: &rng)
        #expect(candidates.count == 100)
        #expect(Set(candidates).count == 100)
    }

    @Test func ipSourceManagerValidationReportsValidAndInvalidLines() {
        let text = """
        # comment
        104.16.0.0/12
        bad-line
        104.16.0.0/12
        1.1.1.1
        999.999.999.999
        """
        let result = IPSourceManager.validate(text)
        #expect(result.valid == ["104.16.0.0/12", "1.1.1.1"])
        #expect(result.invalid == ["bad-line", "999.999.999.999"])
    }
}
