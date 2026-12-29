import Foundation

public struct ColoInfo: Codable, Sendable, Hashable, Identifiable {
    public let code: String
    public let chineseName: String

    public var id: String { code }

    public init(code: String, chineseName: String) {
        self.code = code
        self.chineseName = chineseName
    }
}

public struct ColoSubregion: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let countryCode: String
    public let name: String
    public let colos: [ColoInfo]

    public init(id: String, countryCode: String, name: String, colos: [ColoInfo]) {
        self.id = id
        self.countryCode = countryCode
        self.name = name
        self.colos = colos
    }
}

public struct ColoCountry: Codable, Sendable, Hashable, Identifiable {
    public let code: String
    public let name: String
    public let subregions: [ColoSubregion]

    public var id: String { code }

    public var hasMultipleSubregions: Bool {
        subregions.count > 1
    }

    public var allColos: [ColoInfo] {
        subregions.flatMap(\.colos)
    }

    public init(code: String, name: String, subregions: [ColoSubregion]) {
        self.code = code
        self.name = name
        self.subregions = subregions
    }
}

public enum ColoDirectory: Sendable {
    public static let countries: [ColoCountry] = [
        ColoCountry(
            code: "US",
            name: "美国",
            subregions: [
                ColoSubregion(
                    id: "us-west",
                    countryCode: "US",
                    name: "美国西部",
                    colos: [
                        ColoInfo(code: "LAX", chineseName: "洛杉矶"),
                        ColoInfo(code: "SJC", chineseName: "圣何塞"),
                        ColoInfo(code: "SEA", chineseName: "西雅图"),
                        ColoInfo(code: "PDX", chineseName: "波特兰"),
                        ColoInfo(code: "LAS", chineseName: "拉斯维加斯"),
                        ColoInfo(code: "PHX", chineseName: "菲尼克斯"),
                        ColoInfo(code: "SMF", chineseName: "萨克拉门托"),
                        ColoInfo(code: "SAN", chineseName: "圣迭戈"),
                        ColoInfo(code: "SFO", chineseName: "旧金山")
                    ]
                ),
                ColoSubregion(
                    id: "us-central",
                    countryCode: "US",
                    name: "美国中部",
                    colos: [
                        ColoInfo(code: "DFW", chineseName: "达拉斯"),
                        ColoInfo(code: "ORD", chineseName: "芝加哥"),
                        ColoInfo(code: "DEN", chineseName: "丹佛"),
                        ColoInfo(code: "IAH", chineseName: "休斯顿"),
                        ColoInfo(code: "SLC", chineseName: "盐湖城"),
                        ColoInfo(code: "MSP", chineseName: "明尼阿波利斯"),
                        ColoInfo(code: "MCI", chineseName: "堪萨斯城"),
                        ColoInfo(code: "AUS", chineseName: "奥斯汀"),
                        ColoInfo(code: "STL", chineseName: "圣路易斯")
                    ]
                ),
                ColoSubregion(
                    id: "us-east",
                    countryCode: "US",
                    name: "美国东部",
                    colos: [
                        ColoInfo(code: "IAD", chineseName: "阿什本"),
                        ColoInfo(code: "EWR", chineseName: "纽瓦克"),
                        ColoInfo(code: "JFK", chineseName: "纽约"),
                        ColoInfo(code: "MIA", chineseName: "迈阿密"),
                        ColoInfo(code: "ATL", chineseName: "亚特兰大"),
                        ColoInfo(code: "BOS", chineseName: "波士顿"),
                        ColoInfo(code: "CLT", chineseName: "夏洛特"),
                        ColoInfo(code: "PHL", chineseName: "费城"),
                        ColoInfo(code: "TPA", chineseName: "坦帕")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "JP",
            name: "日本",
            subregions: [
                ColoSubregion(
                    id: "jp-kanto",
                    countryCode: "JP",
                    name: "关东/东京",
                    colos: [
                        ColoInfo(code: "NRT", chineseName: "东京成田"),
                        ColoInfo(code: "HND", chineseName: "东京羽田")
                    ]
                ),
                ColoSubregion(
                    id: "jp-kansai",
                    countryCode: "JP",
                    name: "关西/大阪",
                    colos: [
                        ColoInfo(code: "KIX", chineseName: "大阪关西"),
                        ColoInfo(code: "ITM", chineseName: "大阪伊丹")
                    ]
                ),
                ColoSubregion(
                    id: "jp-other",
                    countryCode: "JP",
                    name: "其他",
                    colos: [
                        ColoInfo(code: "FUK", chineseName: "福冈"),
                        ColoInfo(code: "OKA", chineseName: "冲绳")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "HK",
            name: "香港",
            subregions: [
                ColoSubregion(
                    id: "hk-all",
                    countryCode: "HK",
                    name: "香港",
                    colos: [
                        ColoInfo(code: "HKG", chineseName: "香港")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "SG",
            name: "新加坡",
            subregions: [
                ColoSubregion(
                    id: "sg-all",
                    countryCode: "SG",
                    name: "新加坡",
                    colos: [
                        ColoInfo(code: "SIN", chineseName: "新加坡")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "TW",
            name: "台湾",
            subregions: [
                ColoSubregion(
                    id: "tw-all",
                    countryCode: "TW",
                    name: "台湾",
                    colos: [
                        ColoInfo(code: "TPE", chineseName: "台北"),
                        ColoInfo(code: "KHH", chineseName: "高雄")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "KR",
            name: "韩国",
            subregions: [
                ColoSubregion(
                    id: "kr-all",
                    countryCode: "KR",
                    name: "韩国",
                    colos: [
                        ColoInfo(code: "ICN", chineseName: "首尔仁川"),
                        ColoInfo(code: "GMP", chineseName: "首尔金浦")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "DE",
            name: "德国",
            subregions: [
                ColoSubregion(
                    id: "de-all",
                    countryCode: "DE",
                    name: "德国",
                    colos: [
                        ColoInfo(code: "FRA", chineseName: "法兰克福"),
                        ColoInfo(code: "MUC", chineseName: "慕尼黑"),
                        ColoInfo(code: "DUS", chineseName: "杜塞尔多夫"),
                        ColoInfo(code: "HAM", chineseName: "汉堡"),
                        ColoInfo(code: "BER", chineseName: "柏林"),
                        ColoInfo(code: "TXL", chineseName: "柏林")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "GB",
            name: "英国",
            subregions: [
                ColoSubregion(
                    id: "gb-all",
                    countryCode: "GB",
                    name: "英国",
                    colos: [
                        ColoInfo(code: "LHR", chineseName: "伦敦"),
                        ColoInfo(code: "MAN", chineseName: "曼彻斯特"),
                        ColoInfo(code: "EDI", chineseName: "爱丁堡")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "NL",
            name: "荷兰",
            subregions: [
                ColoSubregion(
                    id: "nl-all",
                    countryCode: "NL",
                    name: "荷兰",
                    colos: [
                        ColoInfo(code: "AMS", chineseName: "阿姆斯特丹")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "FR",
            name: "法国",
            subregions: [
                ColoSubregion(
                    id: "fr-all",
                    countryCode: "FR",
                    name: "法国",
                    colos: [
                        ColoInfo(code: "CDG", chineseName: "巴黎"),
                        ColoInfo(code: "MRS", chineseName: "马赛"),
                        ColoInfo(code: "LYS", chineseName: "里昂")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "CA",
            name: "加拿大",
            subregions: [
                ColoSubregion(
                    id: "ca-west",
                    countryCode: "CA",
                    name: "加拿大西部",
                    colos: [
                        ColoInfo(code: "YVR", chineseName: "温哥华"),
                        ColoInfo(code: "YYC", chineseName: "卡尔加里")
                    ]
                ),
                ColoSubregion(
                    id: "ca-east",
                    countryCode: "CA",
                    name: "加拿大东部",
                    colos: [
                        ColoInfo(code: "YYZ", chineseName: "多伦多"),
                        ColoInfo(code: "YUL", chineseName: "蒙特利尔")
                    ]
                )
            ]
        ),
        ColoCountry(
            code: "AU",
            name: "澳大利亚",
            subregions: [
                ColoSubregion(
                    id: "au-all",
                    countryCode: "AU",
                    name: "澳大利亚",
                    colos: [
                        ColoInfo(code: "SYD", chineseName: "悉尼"),
                        ColoInfo(code: "MEL", chineseName: "墨尔本"),
                        ColoInfo(code: "BNE", chineseName: "布里斯班"),
                        ColoInfo(code: "PER", chineseName: "珀斯")
                    ]
                )
            ]
        )
    ]

    public static let coloByCode: [String: ColoInfo] = {
        var map: [String: ColoInfo] = [:]
        for country in countries {
            for subregion in country.subregions {
                for colo in subregion.colos {
                    map[colo.code.uppercased()] = colo
                }
            }
        }
        return map
    }()

    public static let countryByCode: [String: ColoCountry] = {
        var map: [String: ColoCountry] = [:]
        for country in countries {
            map[country.code.uppercased()] = country
        }
        return map
    }()

    public static let subregionByID: [String: ColoSubregion] = {
        var map: [String: ColoSubregion] = [:]
        for country in countries {
            for subregion in country.subregions {
                map[subregion.id.lowercased()] = subregion
            }
        }
        return map
    }()

    public static func info(for code: String) -> ColoInfo? {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalized.isEmpty else { return nil }
        return coloByCode[normalized]
    }

    public static func country(for code: String) -> ColoCountry? {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalized.isEmpty else { return nil }
        return countryByCode[normalized]
    }

    public static func subregion(for id: String) -> ColoSubregion? {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return subregionByID[normalized]
    }

    /// Formats a Cloudflare IATA code with its Chinese name when known (e.g. `"LAX"` -> `"LAX · 洛杉矶"`).
    public static func displayLabel(for code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "N/A" }
        let normalized = trimmed.uppercased()
        if normalized == "N/A" {
            return "N/A"
        }
        if let info = coloByCode[normalized] {
            return "\(info.code) · \(info.chineseName)"
        }
        return normalized
    }

    /// Resolves the effective allowed IATA colo set for Stage 1 and Stage 2 filtering.
    /// Returns an empty set when `mode == .any` (no filtering).
    public static func resolveAllowedColos(
        mode: ColoFilterMode,
        selectedCountries: [String],
        selectedSubregions: [String],
        customColos: [String]
    ) -> Set<String> {
        switch mode {
        case .any:
            return []
        case .byRegion:
            var allowed: Set<String> = []

            let subregionSet = Set(
                selectedSubregions
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )

            for rawCountry in selectedCountries {
                let countryCode = rawCountry.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard let country = countryByCode[countryCode] else { continue }

                let matchingSubregions = country.subregions.filter {
                    subregionSet.contains($0.id.lowercased())
                }
                let targetSubregions = matchingSubregions.isEmpty ? country.subregions : matchingSubregions
                for subregion in targetSubregions {
                    for colo in subregion.colos {
                        allowed.insert(colo.code.uppercased())
                    }
                }
            }

            for rawCustom in customColos {
                let normalized = rawCustom.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if !normalized.isEmpty {
                    allowed.insert(normalized)
                }
            }

            return allowed
        }
    }

    /// Returns a concise human-readable summary of the active colo filter (e.g. `"不限"`, `"美国西部"`, `"美国西部 + 日本关东/东京"`).
    public static func summaryText(
        mode: ColoFilterMode,
        selectedCountries: [String],
        selectedSubregions: [String],
        customColos: [String]
    ) -> String {
        switch mode {
        case .any:
            return "不限"
        case .byRegion:
            let countrySet = Set(
                selectedCountries
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
                    .filter { !$0.isEmpty }
            )
            let subregionSet = Set(
                selectedSubregions
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )

            var parts: [String] = []
            for country in countries where countrySet.contains(country.code) {
                let matchingSubregions = country.subregions.filter {
                    subregionSet.contains($0.id.lowercased())
                }
                if matchingSubregions.isEmpty || matchingSubregions.count == country.subregions.count {
                    parts.append(country.name)
                } else {
                    for subregion in matchingSubregions {
                        if subregion.name.hasPrefix(country.name) {
                            parts.append(subregion.name)
                        } else {
                            parts.append("\(country.name)\(subregion.name)")
                        }
                    }
                }
            }

            var seenCustom: Set<String> = []
            var normalizedCustom: [String] = []
            for raw in customColos {
                let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if !code.isEmpty && seenCustom.insert(code).inserted {
                    normalizedCustom.append(code)
                }
            }

            if !normalizedCustom.isEmpty {
                parts.append(normalizedCustom.joined(separator: "/"))
            }

            return parts.isEmpty ? "不限" : parts.joined(separator: " + ")
        }
    }
}
