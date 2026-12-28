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
        #expect(defaultLoaded.expectedCountryCode == "CN")
        #expect(defaultLoaded.speedWeight == 0.65)
        #expect(defaultLoaded.speedReferenceMode == .adaptive)
        #expect(defaultLoaded.poolCapacity == 100)
        #expect(defaultLoaded.lanSharePort == 18080)

        // Mutate and save atomically
        var custom = AppConfig()
        custom.selectedInterfaceName = "en1"
        custom.concurrency = 200
        custom.testMode = .httping
        custom.speedReferenceMode = .manual
        custom.manualSpeedReferenceMBps = 35.0
        custom.coloFilter = ["HKG", "NRT"]
        custom.lanShareEnabled = true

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
        #expect(decoded.poolCapacity == 25)
        #expect(decoded.expectedCountryCode == "US")
        #expect(decoded.port == 443)
        #expect(decoded.speedWeight == 0.65)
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
