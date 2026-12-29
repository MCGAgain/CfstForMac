import Foundation

public enum VLESSParseError: Error, Sendable, Equatable, CustomStringConvertible {
    case emptyURI
    case invalidScheme(String)
    case missingUUID
    case missingHost
    case invalidPort(Int)
    case unsupportedSecurity(String)
    case unsupportedNetwork(String)
    case malformedURI

    public var description: String {
        switch self {
        case .emptyURI:
            return "请先填写 vless:// 节点分享链接"
        case .invalidScheme(let scheme):
            return "不支持的协议前缀「\(scheme)」，请输入 vless:// 开头的链接"
        case .missingUUID:
            return "VLESS 链接缺少用户 UUID"
        case .missingHost:
            return "VLESS 链接缺少服务器域名或地址"
        case .invalidPort(let port):
            return "VLESS 链接端口无效：\(port)"
        case .unsupportedSecurity(let sec):
            if sec.lowercased() == "reality" {
                return "Cloudflare CDN 不支持 Reality 传输，请使用 VLESS + WS / gRPC / XHTTP + TLS 节点链接"
            }
            return "不支持的传输安全类型：\(sec)"
        case .unsupportedNetwork(let net):
            return "不支持的传输协议：\(net)（支持 ws / grpc / xhttp / httpupgrade / tcp）"
        case .malformedURI:
            return "VLESS 链接格式无法解析，请检查是否复制完整"
        }
    }
}

public struct VLESSConfig: Sendable, Equatable {
    public let uuid: String
    public let address: String
    public let port: Int
    public let encryption: String
    public let flow: String?
    public let network: String
    public let security: String
    public let sni: String
    public let host: String
    public let path: String
    public let serviceName: String
    public let mode: String?
    public let fingerprint: String
    public let alpn: [String]
    public let allowInsecure: Bool
    public let remark: String?

    public init(
        uuid: String,
        address: String,
        port: Int = 443,
        encryption: String = "none",
        flow: String? = nil,
        network: String = "ws",
        security: String = "tls",
        sni: String,
        host: String,
        path: String = "/",
        serviceName: String = "",
        mode: String? = nil,
        fingerprint: String = "chrome",
        alpn: [String] = [],
        allowInsecure: Bool = false,
        remark: String? = nil
    ) {
        self.uuid = uuid
        self.address = address
        self.port = port
        self.encryption = encryption
        self.flow = flow
        self.network = network
        self.security = security
        self.sni = sni
        self.host = host
        self.path = path
        self.serviceName = serviceName
        self.mode = mode
        self.fingerprint = fingerprint
        self.alpn = alpn
        self.allowInsecure = allowInsecure
        self.remark = remark
    }

    /// Parses a standard `vless://uuid@host:port?query#remark` share URI.
    public static func parse(_ rawURI: String) throws -> VLESSConfig {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VLESSParseError.emptyURI
        }

        // Split off `#remark` first so unencoded spaces, brackets, or CJK/emoji in the remark
        // never break `URLComponents(string:)`.
        let uriBody: String
        let rawRemark: String?
        if let hashIdx = trimmed.firstIndex(of: "#") {
            uriBody = String(trimmed[..<hashIdx])
            let rawFrag = String(trimmed[trimmed.index(after: hashIdx)...])
            rawRemark = rawFrag.removingPercentEncoding ?? rawFrag
        } else {
            uriBody = trimmed
            rawRemark = nil
        }

        guard let components = URLComponents(string: uriBody) else {
            throw VLESSParseError.malformedURI
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "vless" else {
            throw VLESSParseError.invalidScheme(components.scheme ?? "")
        }
        guard let uuid = components.user?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uuid.isEmpty else {
            throw VLESSParseError.missingUUID
        }
        guard let address = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty else {
            throw VLESSParseError.missingHost
        }

        let port = components.port ?? 443
        guard port > 0 && port <= 65535 else {
            throw VLESSParseError.invalidPort(port)
        }

        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let key = item.name.lowercased()
            if let value = item.value {
                params[key] = value
            }
        }

        let encryption = nonEmpty(params["encryption"]) ?? "none"
        let flow = nonEmpty(params["flow"])

        let rawNetwork = (nonEmpty(params["type"]) ?? "tcp").lowercased()
        let network: String
        switch rawNetwork {
        case "ws", "websocket":
            network = "ws"
        case "grpc":
            network = "grpc"
        case "xhttp", "splithttp":
            network = "xhttp"
        case "httpupgrade":
            network = "httpupgrade"
        case "tcp", "raw":
            network = "tcp"
        default:
            throw VLESSParseError.unsupportedNetwork(rawNetwork)
        }

        let rawSecurity = (nonEmpty(params["security"]) ?? "none").lowercased()
        switch rawSecurity {
        case "tls", "none", "":
            break
        default:
            throw VLESSParseError.unsupportedSecurity(rawSecurity)
        }
        let security = rawSecurity.isEmpty ? "none" : rawSecurity

        let rawHost = nonEmpty(params["host"])
        let rawSNI = nonEmpty(params["sni"])
        let sni = rawSNI ?? rawHost ?? address
        let host = rawHost ?? rawSNI ?? address

        let rawPath = nonEmpty(params["path"]) ?? "/"
        let path = rawPath.hasPrefix("/") ? rawPath : "/\(rawPath)"
        let serviceName = nonEmpty(params["servicename"]) ?? ""
        let mode = nonEmpty(params["mode"])
        let fingerprint = nonEmpty(params["fp"]) ?? "chrome"

        let alpn: [String]
        if let rawALPN = nonEmpty(params["alpn"]) {
            alpn = rawALPN
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } else {
            alpn = []
        }

        let allowInsecureFlag = (params["allowinsecure"] ?? params["insecure"] ?? "").lowercased()
        let allowInsecure = allowInsecureFlag == "1" || allowInsecureFlag == "true"

        let remark = nonEmpty(rawRemark)

        return VLESSConfig(
            uuid: uuid,
            address: address,
            port: port,
            encryption: encryption,
            flow: flow,
            network: network,
            security: security,
            sni: sni,
            host: host,
            path: path,
            serviceName: serviceName,
            mode: mode,
            fingerprint: fingerprint,
            alpn: alpn,
            allowInsecure: allowInsecure,
            remark: remark
        )
    }

    /// Safe human-readable summary that intentionally omits the UUID.
    public var sanitizedSummary: String {
        var parts: [String] = []
        let protoLabel = "\(network.uppercased()) + \(security.uppercased())"
        parts.append(protoLabel)
        parts.append("SNI: \(sni)")
        parts.append("端口 \(port)")
        if network == "ws" || network == "xhttp" || network == "httpupgrade" {
            parts.append("路径 \(path)")
        } else if network == "grpc", !serviceName.isEmpty {
            parts.append("服务 \(serviceName)")
        }
        if let remark, !remark.isEmpty {
            parts.append("(\(remark))")
        }
        return parts.joined(separator: " · ")
    }

    /// Builds an ephemeral Xray JSON configuration whose local HTTP proxy listens on `localHTTPPort`
    /// and whose VLESS outbound connects to our local physical-interface TCP relay on `relayPort`.
    public func buildXrayConfigJSON(localHTTPPort: UInt16, relayPort: UInt16) throws -> Data {
        var user: [String: Any] = [
            "id": uuid,
            "encryption": encryption
        ]
        if let flow, !flow.isEmpty {
            user["flow"] = flow
        }

        var streamSettings: [String: Any] = [
            "network": network,
            "security": security
        ]

        if security == "tls" {
            var tlsSettings: [String: Any] = [
                "serverName": sni,
                "allowInsecure": allowInsecure
            ]
            if !fingerprint.isEmpty {
                tlsSettings["fingerprint"] = fingerprint
            }
            if !alpn.isEmpty {
                tlsSettings["alpn"] = alpn
            }
            streamSettings["tlsSettings"] = tlsSettings
        }

        switch network {
        case "ws":
            var wsSettings: [String: Any] = [
                "path": path
            ]
            if !host.isEmpty {
                wsSettings["host"] = host
            }
            streamSettings["wsSettings"] = wsSettings

        case "grpc":
            var grpcSettings: [String: Any] = [
                "serviceName": serviceName,
                "multiMode": (mode?.lowercased() == "multi")
            ]
            if !host.isEmpty {
                grpcSettings["authority"] = host
            }
            streamSettings["grpcSettings"] = grpcSettings

        case "xhttp":
            var xhttpSettings: [String: Any] = [
                "path": path
            ]
            if !host.isEmpty {
                xhttpSettings["host"] = host
            }
            if let mode, !mode.isEmpty {
                xhttpSettings["mode"] = mode
            }
            streamSettings["xhttpSettings"] = xhttpSettings

        case "httpupgrade":
            var upgradeSettings: [String: Any] = [
                "path": path
            ]
            if !host.isEmpty {
                upgradeSettings["host"] = host
            }
            streamSettings["httpupgradeSettings"] = upgradeSettings

        default:
            break
        }

        let root: [String: Any] = [
            "log": [
                "loglevel": "error"
            ],
            "inbounds": [
                [
                    "tag": "http-in",
                    "listen": "127.0.0.1",
                    "port": Int(localHTTPPort),
                    "protocol": "http",
                    "settings": [
                        "allowTransparent": false
                    ]
                ]
            ],
            "outbounds": [
                [
                    "tag": "proxy",
                    "protocol": "vless",
                    "settings": [
                        "vnext": [
                            [
                                "address": "127.0.0.1",
                                "port": Int(relayPort),
                                "users": [user]
                            ]
                        ]
                    ],
                    "streamSettings": streamSettings,
                    "mux": [
                        "enabled": false
                    ]
                ]
            ]
        ]

        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
