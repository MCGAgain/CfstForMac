import Foundation

public enum IPSourceError: Error, Sendable, Equatable {
    case missingDefaultResource
}

public struct IPSourceManager: Sendable, Equatable {
    public var useBuiltInDefaults: Bool
    public var customCIDRText: String
    public var importedCIDRTexts: [String]

    public init(
        useBuiltInDefaults: Bool = true,
        customCIDRText: String = "",
        importedCIDRTexts: [String] = []
    ) {
        self.useBuiltInDefaults = useBuiltInDefaults
        self.customCIDRText = customCIDRText
        self.importedCIDRTexts = importedCIDRTexts
    }

    /// Loads the raw text of the bundled `default_ips.txt` resource.
    public static func loadDefaultCIDRText() throws -> String {
        guard let url = Bundle.module.url(forResource: "default_ips", withExtension: "txt") else {
            throw IPSourceError.missingDefaultResource
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Loads CIDR/IP text from a local file.
    public static func loadCIDRText(from fileURL: URL) throws -> String {
        try String(contentsOf: fileURL, encoding: .utf8)
    }

    /// Imports a local file and appends its text to `importedCIDRTexts`.
    public mutating func importFile(at fileURL: URL) throws {
        let text = try Self.loadCIDRText(from: fileURL)
        importedCIDRTexts.append(text)
    }

    /// Validates raw CIDR/IP text and partitions non-empty, non-comment lines into valid canonical strings and invalid raw lines.
    public static func validate(_ text: String) -> (valid: [String], invalid: [String]) {
        var valid: [String] = []
        var invalid: [String] = []
        var seen = Set<CIDRBlock>()

        text.enumerateLines { line, _ in
            let withoutComment: Substring
            if let hashIndex = line.firstIndex(of: "#") {
                withoutComment = line[..<hashIndex]
            } else {
                withoutComment = line[...]
            }
            let trimmed = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            if let block = CIDRParser.parseLine(trimmed) {
                if seen.insert(block).inserted {
                    valid.append(block.canonicalString)
                }
            } else {
                invalid.append(trimmed)
            }
        }

        return (valid, invalid)
    }

    /// Returns all deduplicated `CIDRBlock`s across enabled sources.
    public func activeBlocks() throws -> [CIDRBlock] {
        var combinedChunks: [String] = []
        if useBuiltInDefaults {
            combinedChunks.append(try Self.loadDefaultCIDRText())
        }
        if !customCIDRText.isEmpty {
            combinedChunks.append(customCIDRText)
        }
        combinedChunks.append(contentsOf: importedCIDRTexts)

        var seen = Set<CIDRBlock>()
        var blocks: [CIDRBlock] = []
        for chunk in combinedChunks {
            for block in CIDRParser.parseBlocks(from: chunk) {
                if seen.insert(block).inserted {
                    blocks.append(block)
                }
            }
        }
        return blocks
    }

    /// Returns canonical deduplicated CIDR/IP lines for display or export.
    public func activeCIDRStrings() throws -> [String] {
        try activeBlocks().map(\.canonicalString)
    }

    /// Generates deduplicated candidate IPs for a test round using an injectable RNG.
    public func generateCandidates<G: RandomNumberGenerator>(
        maxSamplePerRound: Int? = nil,
        using rng: inout G
    ) throws -> [String] {
        let blocks = try activeBlocks()
        return CIDRParser.sampleIPs(
            from: blocks,
            maxSamplePerRound: maxSamplePerRound,
            using: &rng
        )
    }

    /// Generates deduplicated candidate IPs for a test round using `SystemRandomNumberGenerator`.
    public func generateCandidates(maxSamplePerRound: Int? = nil) throws -> [String] {
        var rng = SystemRandomNumberGenerator()
        return try generateCandidates(maxSamplePerRound: maxSamplePerRound, using: &rng)
    }
}
