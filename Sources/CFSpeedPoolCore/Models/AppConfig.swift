import Foundation

public enum ProbeMode: String, Codable, Sendable, CaseIterable, Hashable {
    case tcping
    case httping
}

public enum SpeedReferenceMode: String, Codable, Sendable, CaseIterable, Hashable {
    case adaptive
    case manual
}

public enum ColoFilterMode: String, Codable, Sendable, CaseIterable, Hashable {
    case any
    case byRegion
}

public enum BenchmarkMode: String, Codable, Sendable, CaseIterable, Hashable {
    case directHTTP
    case vlessProxy
}

public struct AppConfig: Codable, Sendable, Equatable {
    public var configVersion: Int
    public var selectedInterfaceName: String?
    public var expectedCountryCode: String
    public var checkDirectBeforeTest: Bool
    public var benchmarkMode: BenchmarkMode
    public var vlessShareURI: String
    public var xrayBinaryPath: String
    public var proxyDelayURL: String
    public var proxyDownloadURL: String
    public var proxyDownloadDurationSec: Double
    public var proxyDownloadMaxMB: Double
    public var maxAutoRounds: Int
    public var testURL: String
    public var port: Int
    public var testMode: ProbeMode
    public var concurrency: Int
    public var pingCount: Int
    public var pingTimeoutMs: Int
    public var maxSamplePerRound: Int
    public var downloadCount: Int
    public var downloadDurationSec: Double
    public var minSpeedMBps: Double
    public var maxLatencyMs: Double
    public var minLatencyMs: Double
    public var maxLossRate: Double
    public var speedWeight: Double
    public var speedReferenceMode: SpeedReferenceMode
    public var manualSpeedReferenceMBps: Double
    public var poolCapacity: Int
    public var reverifyEveryNRounds: Int
    public var staleHours: Double
    public var reverifyBatchSize: Int
    public var roundCooldownSec: Int
    public var coloFilterMode: ColoFilterMode
    public var selectedCountries: [String]
    public var selectedSubregions: [String]
    public var coloFilter: [String]
    public var lanShareEnabled: Bool
    public var lanSharePort: UInt16
    public var lanSyncPeers: [String]
    public var lanAutoSyncAfterRound: Bool

    public init(
        configVersion: Int = 4,
        selectedInterfaceName: String? = nil,
        expectedCountryCode: String = "CN",
        checkDirectBeforeTest: Bool = true,
        benchmarkMode: BenchmarkMode = .directHTTP,
        vlessShareURI: String = "",
        xrayBinaryPath: String = "",
        proxyDelayURL: String = "https://www.google.com/generate_204",
        proxyDownloadURL: String = "https://cachefly.cachefly.net/50mb.test",
        proxyDownloadDurationSec: Double = 5.0,
        proxyDownloadMaxMB: Double = 15.0,
        maxAutoRounds: Int = 0,
        testURL: String = "https://speed.cloudflare.com/__down?bytes=50000000",
        port: Int = 443,
        testMode: ProbeMode = .tcping,
        concurrency: Int = 80,
        pingCount: Int = 4,
        pingTimeoutMs: Int = 1500,
        maxSamplePerRound: Int = 500,
        downloadCount: Int = 10,
        downloadDurationSec: Double = 10.0,
        minSpeedMBps: Double = 0.0,
        maxLatencyMs: Double = 1000.0,
        minLatencyMs: Double = 0.0,
        maxLossRate: Double = 0.25,
        speedWeight: Double = 0.65,
        speedReferenceMode: SpeedReferenceMode = .adaptive,
        manualSpeedReferenceMBps: Double = 20.0,
        poolCapacity: Int = 100,
        reverifyEveryNRounds: Int = 3,
        staleHours: Double = 2.0,
        reverifyBatchSize: Int = 10,
        roundCooldownSec: Int = 120,
        coloFilterMode: ColoFilterMode = .byRegion,
        selectedCountries: [String] = ["US"],
        selectedSubregions: [String] = ["us-west"],
        coloFilter: [String] = [],
        lanShareEnabled: Bool = false,
        lanSharePort: UInt16 = 18080,
        lanSyncPeers: [String] = [],
        lanAutoSyncAfterRound: Bool = false
    ) {
        self.configVersion = configVersion
        self.selectedInterfaceName = selectedInterfaceName
        self.expectedCountryCode = expectedCountryCode
        self.checkDirectBeforeTest = checkDirectBeforeTest
        self.benchmarkMode = benchmarkMode
        self.vlessShareURI = vlessShareURI
        self.xrayBinaryPath = xrayBinaryPath
        self.proxyDelayURL = proxyDelayURL
        self.proxyDownloadURL = proxyDownloadURL
        self.proxyDownloadDurationSec = proxyDownloadDurationSec
        self.proxyDownloadMaxMB = proxyDownloadMaxMB
        self.maxAutoRounds = maxAutoRounds
        self.testURL = testURL
        self.port = port
        self.testMode = testMode
        self.concurrency = concurrency
        self.pingCount = pingCount
        self.pingTimeoutMs = pingTimeoutMs
        self.maxSamplePerRound = maxSamplePerRound
        self.downloadCount = downloadCount
        self.downloadDurationSec = downloadDurationSec
        self.minSpeedMBps = minSpeedMBps
        self.maxLatencyMs = maxLatencyMs
        self.minLatencyMs = minLatencyMs
        self.maxLossRate = maxLossRate
        self.speedWeight = speedWeight
        self.speedReferenceMode = speedReferenceMode
        self.manualSpeedReferenceMBps = manualSpeedReferenceMBps
        self.poolCapacity = poolCapacity
        self.reverifyEveryNRounds = reverifyEveryNRounds
        self.staleHours = staleHours
        self.reverifyBatchSize = reverifyBatchSize
        self.roundCooldownSec = roundCooldownSec
        self.coloFilterMode = coloFilterMode
        self.selectedCountries = selectedCountries
        self.selectedSubregions = selectedSubregions
        self.coloFilter = coloFilter
        self.lanShareEnabled = lanShareEnabled
        self.lanSharePort = lanSharePort
        self.lanSyncPeers = lanSyncPeers
        self.lanAutoSyncAfterRound = lanAutoSyncAfterRound
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppConfig()
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .configVersion) ?? 1

        self.configVersion = decodedVersion
        self.selectedInterfaceName = try container.decodeIfPresent(String.self, forKey: .selectedInterfaceName) ?? defaults.selectedInterfaceName
        self.expectedCountryCode = try container.decodeIfPresent(String.self, forKey: .expectedCountryCode) ?? defaults.expectedCountryCode
        self.checkDirectBeforeTest = try container.decodeIfPresent(Bool.self, forKey: .checkDirectBeforeTest) ?? defaults.checkDirectBeforeTest
        self.benchmarkMode = try container.decodeIfPresent(BenchmarkMode.self, forKey: .benchmarkMode) ?? defaults.benchmarkMode
        self.vlessShareURI = try container.decodeIfPresent(String.self, forKey: .vlessShareURI) ?? defaults.vlessShareURI
        self.xrayBinaryPath = try container.decodeIfPresent(String.self, forKey: .xrayBinaryPath) ?? defaults.xrayBinaryPath
        self.proxyDelayURL = try container.decodeIfPresent(String.self, forKey: .proxyDelayURL) ?? defaults.proxyDelayURL
        self.proxyDownloadURL = try container.decodeIfPresent(String.self, forKey: .proxyDownloadURL) ?? defaults.proxyDownloadURL
        self.proxyDownloadDurationSec = try container.decodeIfPresent(Double.self, forKey: .proxyDownloadDurationSec) ?? defaults.proxyDownloadDurationSec
        self.proxyDownloadMaxMB = try container.decodeIfPresent(Double.self, forKey: .proxyDownloadMaxMB) ?? defaults.proxyDownloadMaxMB
        self.maxAutoRounds = try container.decodeIfPresent(Int.self, forKey: .maxAutoRounds) ?? defaults.maxAutoRounds
        self.testURL = try container.decodeIfPresent(String.self, forKey: .testURL) ?? defaults.testURL
        self.port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        self.testMode = try container.decodeIfPresent(ProbeMode.self, forKey: .testMode) ?? defaults.testMode
        self.concurrency = try container.decodeIfPresent(Int.self, forKey: .concurrency) ?? defaults.concurrency
        self.pingCount = try container.decodeIfPresent(Int.self, forKey: .pingCount) ?? defaults.pingCount
        self.pingTimeoutMs = try container.decodeIfPresent(Int.self, forKey: .pingTimeoutMs) ?? defaults.pingTimeoutMs
        self.maxSamplePerRound = try container.decodeIfPresent(Int.self, forKey: .maxSamplePerRound) ?? defaults.maxSamplePerRound
        self.downloadCount = try container.decodeIfPresent(Int.self, forKey: .downloadCount) ?? defaults.downloadCount
        self.downloadDurationSec = try container.decodeIfPresent(Double.self, forKey: .downloadDurationSec) ?? defaults.downloadDurationSec
        self.minSpeedMBps = try container.decodeIfPresent(Double.self, forKey: .minSpeedMBps) ?? defaults.minSpeedMBps
        self.maxLatencyMs = try container.decodeIfPresent(Double.self, forKey: .maxLatencyMs) ?? defaults.maxLatencyMs
        self.minLatencyMs = try container.decodeIfPresent(Double.self, forKey: .minLatencyMs) ?? defaults.minLatencyMs
        self.maxLossRate = try container.decodeIfPresent(Double.self, forKey: .maxLossRate) ?? defaults.maxLossRate
        self.speedWeight = try container.decodeIfPresent(Double.self, forKey: .speedWeight) ?? defaults.speedWeight
        self.speedReferenceMode = try container.decodeIfPresent(SpeedReferenceMode.self, forKey: .speedReferenceMode) ?? defaults.speedReferenceMode
        self.manualSpeedReferenceMBps = try container.decodeIfPresent(Double.self, forKey: .manualSpeedReferenceMBps) ?? defaults.manualSpeedReferenceMBps
        self.poolCapacity = try container.decodeIfPresent(Int.self, forKey: .poolCapacity) ?? defaults.poolCapacity
        self.reverifyEveryNRounds = try container.decodeIfPresent(Int.self, forKey: .reverifyEveryNRounds) ?? defaults.reverifyEveryNRounds
        self.staleHours = try container.decodeIfPresent(Double.self, forKey: .staleHours) ?? defaults.staleHours
        self.reverifyBatchSize = try container.decodeIfPresent(Int.self, forKey: .reverifyBatchSize) ?? defaults.reverifyBatchSize
        self.roundCooldownSec = try container.decodeIfPresent(Int.self, forKey: .roundCooldownSec) ?? defaults.roundCooldownSec
        self.coloFilterMode = try container.decodeIfPresent(ColoFilterMode.self, forKey: .coloFilterMode) ?? defaults.coloFilterMode
        self.selectedCountries = try container.decodeIfPresent([String].self, forKey: .selectedCountries) ?? defaults.selectedCountries
        self.selectedSubregions = try container.decodeIfPresent([String].self, forKey: .selectedSubregions) ?? defaults.selectedSubregions
        self.coloFilter = try container.decodeIfPresent([String].self, forKey: .coloFilter) ?? defaults.coloFilter
        self.lanShareEnabled = try container.decodeIfPresent(Bool.self, forKey: .lanShareEnabled) ?? defaults.lanShareEnabled
        self.lanSharePort = try container.decodeIfPresent(UInt16.self, forKey: .lanSharePort) ?? defaults.lanSharePort
        self.lanSyncPeers = try container.decodeIfPresent([String].self, forKey: .lanSyncPeers) ?? defaults.lanSyncPeers
        self.lanAutoSyncAfterRound = try container.decodeIfPresent(Bool.self, forKey: .lanAutoSyncAfterRound) ?? defaults.lanAutoSyncAfterRound

        if decodedVersion < 2 {
            if self.maxLatencyMs == 250.0 {
                self.maxLatencyMs = 1000.0
            }
            if self.maxLossRate == 0.0 {
                self.maxLossRate = 0.25
            }
            if self.concurrency == 150 {
                self.concurrency = 80
            }
            if self.maxSamplePerRound == 300 {
                self.maxSamplePerRound = 500
            }
            if self.downloadDurationSec == 8.0 {
                self.downloadDurationSec = 10.0
            }
            self.configVersion = 2
        }

        if decodedVersion < 3 {
            let hasCustomColos = self.coloFilter.contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if hasCustomColos {
                self.coloFilterMode = .byRegion
                self.selectedCountries = []
                self.selectedSubregions = []
            } else {
                self.coloFilterMode = .byRegion
                self.selectedCountries = ["US"]
                self.selectedSubregions = ["us-west"]
            }
            self.configVersion = 3
        }

        if decodedVersion < 4 {
            self.configVersion = 4
        }
    }

    public var effectiveAllowedColos: Set<String> {
        ColoDirectory.resolveAllowedColos(
            mode: coloFilterMode,
            selectedCountries: selectedCountries,
            selectedSubregions: selectedSubregions,
            customColos: coloFilter
        )
    }

    public var coloFilterSummary: String {
        ColoDirectory.summaryText(
            mode: coloFilterMode,
            selectedCountries: selectedCountries,
            selectedSubregions: selectedSubregions,
            customColos: coloFilter
        )
    }

    public static var defaultDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("CFSpeedPool", isDirectory: true)
    }

    public static var defaultFileURL: URL {
        defaultDirectoryURL.appendingPathComponent("config.json", isDirectory: false)
    }

    /// Loads config from the given URL. Returns default `AppConfig()` if the file does not exist.
    public static func load(from url: URL = AppConfig.defaultFileURL) throws -> AppConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AppConfig()
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(AppConfig.self, from: data)
    }

    /// Atomically saves the config to the given URL using a temporary file in the same directory and `replaceItemAt`.
    /// Restricts file permissions to owner-only (`0600`) because `vlessShareURI` may contain sensitive credentials.
    public func save(to url: URL = AppConfig.defaultFileURL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try AtomicFileWriter.write(data, to: url, posixPermissions: 0o600)
    }
}

/// Shared atomic file writer: writes to a temp file in the destination directory, then atomically swaps via `replaceItemAt`.
public enum AtomicFileWriter {
    public static func write(
        _ data: Data,
        to destinationURL: URL,
        posixPermissions: Int? = nil
    ) throws {
        let fileManager = FileManager.default
        let directoryURL = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let tempURL = directoryURL.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .withoutOverwriting)
            if let posixPermissions {
                try fileManager.setAttributes([.posixPermissions: posixPermissions], ofItemAtPath: tempURL.path)
            }
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: tempURL)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
    }
}
