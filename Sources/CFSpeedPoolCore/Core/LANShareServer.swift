import Foundation
import Network

public enum LANShareError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidPort(UInt16)
    case listenerFailed(String)

    public var description: String {
        switch self {
        case .invalidPort(let p): return "Invalid LAN share port: \(p)"
        case .listenerFailed(let s): return "LAN share listener failed: \(s)"
        }
    }
}

public actor LANShareServer {
    public static let bonjourServiceType = "_cfspeedpool._tcp"

    private let poolStore: IPPoolStore
    private var listener: NWListener?
    private var boundPort: UInt16?
    private let queue = DispatchQueue(label: "CFSpeedPool.LANShareServer")

    public init(poolStore: IPPoolStore) {
        self.poolStore = poolStore
    }

    public func isRunning() -> Bool {
        listener != nil
    }

    public func listeningPort() -> UInt16? {
        boundPort
    }

    public static func localLANIPv4Address(preferredInterfaceName: String? = nil) -> String? {
        InterfaceDetector.localLANIPv4Address(preferredInterfaceName: preferredInterfaceName)
    }

    /// Starts the read-only HTTP server on `port` (`0` picks an ephemeral port) and returns the actual bound port.
    @discardableResult
    public func start(port: UInt16 = 18080) async throws -> UInt16 {
        stop()

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: port) {
            nwPort = explicit
        } else {
            throw LANShareError.invalidPort(port)
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params, on: nwPort)
        } catch {
            throw LANShareError.listenerFailed("\(error)")
        }

        let serviceName = Host.current().localizedName ?? "CFSpeedPool"
        newListener.service = NWListener.Service(name: serviceName, type: Self.bonjourServiceType)

        let store = self.poolStore
        newListener.newConnectionHandler = { connection in
            Self.handleConnection(connection, poolStore: store)
        }

        let actualPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class StartBox: @unchecked Sendable {
                let lock = NSLock()
                var done = false
            }
            let box = StartBox()

            newListener.stateUpdateHandler = { state in
                box.lock.lock()
                defer { box.lock.unlock() }
                guard !box.done else { return }
                switch state {
                case .ready:
                    box.done = true
                    let p = newListener.port?.rawValue ?? port
                    continuation.resume(returning: p)
                case .failed(let error):
                    box.done = true
                    newListener.cancel()
                    continuation.resume(throwing: LANShareError.listenerFailed("\(error)"))
                case .cancelled:
                    box.done = true
                    continuation.resume(throwing: LANShareError.listenerFailed("cancelled"))
                default:
                    break
                }
            }
            newListener.start(queue: queue)
        }

        self.listener = newListener
        self.boundPort = actualPort
        return actualPort
    }

    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = nil
    }

    // MARK: - HTTP Connection Handling

    private static func handleConnection(_ connection: NWConnection, poolStore: IPPoolStore) {
        let connQueue = DispatchQueue(label: "CFSpeedPool.LANShareServer.conn.\(UUID().uuidString)")
        connection.start(queue: connQueue)

        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, error in
            guard error == nil, let data, let requestText = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count >= 1 ? String(parts[0]).uppercased() : ""
            let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
            let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

            Task {
                let responseData = await Self.buildResponse(method: method, path: path, poolStore: poolStore)
                connection.send(content: responseData, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    private static func buildResponse(method: String, path: String, poolStore: IPPoolStore) async -> Data {
        guard method == "GET" || method == "HEAD" else {
            return makeHTTPResponse(
                status: "405 Method Not Allowed",
                contentType: "text/plain; charset=utf-8",
                body: Data("Method Not Allowed\n".utf8),
                includeBody: method != "HEAD"
            )
        }

        switch path {
        case "/pool.json":
            do {
                let json = try await poolStore.exportJSON()
                return makeHTTPResponse(
                    status: "200 OK",
                    contentType: "application/json; charset=utf-8",
                    body: json,
                    includeBody: method != "HEAD"
                )
            } catch {
                return makeHTTPResponse(
                    status: "500 Internal Server Error",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("Internal Server Error\n".utf8),
                    includeBody: method != "HEAD"
                )
            }

        case "/pool.csv":
            let csv = await poolStore.exportCSV()
            return makeHTTPResponse(
                status: "200 OK",
                contentType: "text/csv; charset=utf-8",
                body: Data(csv.utf8),
                includeBody: method != "HEAD"
            )

        case "/best.txt":
            let top = await poolStore.allEntries().first?.ip ?? ""
            let payload = top.isEmpty ? "" : "\(top)\n"
            return makeHTTPResponse(
                status: "200 OK",
                contentType: "text/plain; charset=utf-8",
                body: Data(payload.utf8),
                includeBody: method != "HEAD"
            )

        default:
            return makeHTTPResponse(
                status: "404 Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("Not Found\n".utf8),
                includeBody: method != "HEAD"
            )
        }
    }

    private static func makeHTTPResponse(
        status: String,
        contentType: String,
        body: Data,
        includeBody: Bool
    ) -> Data {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var data = Data(header.utf8)
        if includeBody {
            data.append(body)
        }
        return data
    }
}
