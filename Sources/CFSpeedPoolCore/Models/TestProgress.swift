import Foundation

public enum DirectCheckStatus: Sendable, Equatable {
    case unchecked
    case checking
    case direct(interfaceName: String, exitIP: String, countryCode: String, colo: String)
    case proxySuspected(
        interfaceName: String,
        exitIP: String,
        countryCode: String,
        expectedCountryCode: String,
        colo: String
    )
    case failed(message: String)
}

public enum LoopPhase: Sendable, Equatable {
    case idle
    case checkingDirect
    case sampling
    case probing(completed: Int, total: Int)
    case downloading(currentIP: String, completed: Int, total: Int)
    case reverifying(currentIP: String, completed: Int, total: Int)
    case coolingDown(remainingSeconds: Int)
    case paused
    case error(message: String)
}

public struct TestProgressSnapshot: Sendable, Equatable {
    public var roundNumber: Int
    public var sessionRoundsCompleted: Int
    public var phase: LoopPhase
    public var directStatus: DirectCheckStatus
    public var isReverifyRound: Bool
    public var isManualReverify: Bool
    public var reverifyRemainingCount: Int
    public var lastRoundCompletedAt: Date?
    public var rateLimitWarning: String?
    public var statusNote: String?
    public var updatedAt: Date

    public init(
        roundNumber: Int = 0,
        sessionRoundsCompleted: Int = 0,
        phase: LoopPhase = .idle,
        directStatus: DirectCheckStatus = .unchecked,
        isReverifyRound: Bool = false,
        isManualReverify: Bool = false,
        reverifyRemainingCount: Int = 0,
        lastRoundCompletedAt: Date? = nil,
        rateLimitWarning: String? = nil,
        statusNote: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.roundNumber = roundNumber
        self.sessionRoundsCompleted = sessionRoundsCompleted
        self.phase = phase
        self.directStatus = directStatus
        self.isReverifyRound = isReverifyRound
        self.isManualReverify = isManualReverify
        self.reverifyRemainingCount = reverifyRemainingCount
        self.lastRoundCompletedAt = lastRoundCompletedAt
        self.rateLimitWarning = rateLimitWarning
        self.statusNote = statusNote
        self.updatedAt = updatedAt
    }
}

public struct ProbeResult: Codable, Sendable, Hashable {
    public let ip: String
    public let port: Int
    public let sent: Int
    public let received: Int
    public let avgLatencyMs: Double
    public let colo: String?

    public init(
        ip: String,
        port: Int = 443,
        sent: Int,
        received: Int,
        avgLatencyMs: Double,
        colo: String? = nil
    ) {
        self.ip = ip
        self.port = port
        self.sent = max(0, sent)
        self.received = max(0, min(received, max(0, sent)))
        self.avgLatencyMs = avgLatencyMs
        self.colo = colo
    }

    public var lossRate: Double {
        guard sent > 0 else { return 1.0 }
        let ratio = Double(sent - received) / Double(sent)
        return max(0.0, min(1.0, ratio))
    }

    public var isSuccess: Bool {
        received > 0
    }
}

public struct DownloadResult: Codable, Sendable, Hashable {
    public let ip: String
    public let port: Int
    public let avgLatencyMs: Double
    public let lossRate: Double
    public let downloadSpeedMBps: Double
    public let colo: String
    public let bytesReceived: Int64
    public let elapsedSeconds: Double
    public let testedAt: Date

    public init(
        ip: String,
        port: Int = 443,
        avgLatencyMs: Double,
        lossRate: Double = 0.0,
        downloadSpeedMBps: Double,
        colo: String = "N/A",
        bytesReceived: Int64 = 0,
        elapsedSeconds: Double = 0.0,
        testedAt: Date = Date()
    ) {
        self.ip = ip
        self.port = port
        self.avgLatencyMs = avgLatencyMs
        self.lossRate = max(0.0, min(1.0, lossRate))
        self.downloadSpeedMBps = max(0.0, downloadSpeedMBps)
        self.colo = colo
        self.bytesReceived = max(0, bytesReceived)
        self.elapsedSeconds = max(0.0, elapsedSeconds)
        self.testedAt = testedAt
    }
}
