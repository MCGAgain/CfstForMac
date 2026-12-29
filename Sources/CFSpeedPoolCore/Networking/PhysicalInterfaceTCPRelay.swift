import Foundation
import Network

public enum TCPRelayError: Error, Sendable, CustomStringConvertible {
    case invalidTargetPort(Int)
    case listenerFailed(String)
    case startTimeout

    public var description: String {
        switch self {
        case .invalidTargetPort(let p): return "无效的转发目标端口: \(p)"
        case .listenerFailed(let msg): return "本地中继监听启动失败: \(msg)"
        case .startTimeout: return "本地中继监听启动超时"
        }
    }
}

/// Localhost (`127.0.0.1:<ephemeral>`) raw TCP relay that forwards all connections directly to
/// `(targetIP, targetPort)` over a specific physical `NWInterface`, bypassing macOS TUN (`utun*`)
/// and System Proxy. This allows an external process like `xray` to test any candidate Cloudflare IP
/// through the physical NIC without entering v2rayN's TUN interface.
public final class PhysicalInterfaceTCPRelay: @unchecked Sendable {
    private let targetIP: String
    private let targetPort: NWEndpoint.Port
    private let physicalInterface: NWInterface?
    private let connectTimeoutSeconds: Int
    private let queue: DispatchQueue

    private let lock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [UUID: (client: NWConnection, upstream: NWConnection)] = [:]
    private var stopped = false
    private var boundPort: UInt16 = 0

    public init(
        targetIP: String,
        targetPort: Int,
        interface: NWInterface?,
        connectTimeoutSeconds: Int = 8
    ) throws {
        guard targetPort > 0 && targetPort <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(targetPort)) else {
            throw TCPRelayError.invalidTargetPort(targetPort)
        }
        self.targetIP = targetIP
        self.targetPort = nwPort
        self.physicalInterface = interface
        self.connectTimeoutSeconds = max(1, connectTimeoutSeconds)
        self.queue = DispatchQueue(
            label: "CFSpeedPool.TCPRelay.\(UUID().uuidString)",
            qos: .userInitiated
        )
    }

    deinit {
        stop()
    }

    public var listeningPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    /// Starts listening on `127.0.0.1:0` and returns the assigned ephemeral TCP port.
    @discardableResult
    public func start() async throws -> UInt16 {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.preferNoProxies = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let newListener = try NWListener(using: params)

        let wasStopped: Bool = lock.withLock {
            if stopped { return true }
            self.listener = newListener
            return false
        }
        if wasStopped {
            throw TCPRelayError.listenerFailed("relay already stopped")
        }

        newListener.newConnectionHandler = { [weak self] clientConnection in
            self?.handleIncoming(clientConnection)
        }

        final class StartBox: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            var timeoutItem: DispatchWorkItem?
            var continuation: CheckedContinuation<UInt16, Error>?

            func finish(_ result: Result<UInt16, Error>) {
                lock.lock()
                guard !done else {
                    lock.unlock()
                    return
                }
                done = true
                let cont = continuation
                continuation = nil
                let item = timeoutItem
                timeoutItem = nil
                lock.unlock()

                item?.cancel()
                cont?.resume(with: result)
            }
        }

        let box = StartBox()

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            box.lock.lock()
            box.continuation = continuation
            let timeoutItem = DispatchWorkItem {
                box.finish(.failure(TCPRelayError.startTimeout))
            }
            box.timeoutItem = timeoutItem
            box.lock.unlock()

            queue.asyncAfter(deadline: .now() + 3.0, execute: timeoutItem)

            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assigned = newListener.port?.rawValue, assigned > 0 {
                        self?.lock.lock()
                        self?.boundPort = assigned
                        self?.lock.unlock()
                        box.finish(.success(assigned))
                    } else {
                        box.finish(.failure(TCPRelayError.listenerFailed("missing assigned port")))
                    }
                case .failed(let error):
                    box.finish(.failure(TCPRelayError.listenerFailed("\(error)")))
                case .cancelled:
                    box.finish(.failure(TCPRelayError.listenerFailed("cancelled")))
                default:
                    break
                }
            }

            newListener.start(queue: queue)
        }

        return port
    }

    public func stop() {
        lock.lock()
        stopped = true
        let currentListener = listener
        listener = nil
        let pairs = Array(activeConnections.values)
        activeConnections.removeAll()
        boundPort = 0
        lock.unlock()

        currentListener?.stateUpdateHandler = nil
        currentListener?.newConnectionHandler = nil
        currentListener?.cancel()

        for pair in pairs {
            pair.client.stateUpdateHandler = nil
            pair.upstream.stateUpdateHandler = nil
            pair.client.cancel()
            pair.upstream.cancel()
        }
    }

    // MARK: - Connection Relaying

    private func handleIncoming(_ client: NWConnection) {
        lock.lock()
        if stopped {
            lock.unlock()
            client.cancel()
            return
        }
        lock.unlock()

        let outboundParams: NWParameters
        if let physicalInterface {
            outboundParams = BoundNetworkClient.makeBoundParameters(
                useTLS: false,
                sni: nil,
                interface: physicalInterface,
                timeoutSeconds: connectTimeoutSeconds
            )
            if let tcpOpts = outboundParams.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcpOpts.noDelay = true
            }
        } else {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = connectTimeoutSeconds
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.preferNoProxies = true
            params.prohibitedInterfaceTypes = [.other]
            outboundParams = params
        }

        let upstream = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(targetIP), port: targetPort),
            using: outboundParams
        )

        let id = UUID()
        lock.lock()
        if stopped {
            lock.unlock()
            client.cancel()
            upstream.cancel()
            return
        }
        activeConnections[id] = (client: client, upstream: upstream)
        lock.unlock()

        final class PairState: @unchecked Sendable {
            let lock = NSLock()
            var clientReady = false
            var upstreamReady = false
            var pumpingStarted = false
            var clientToUpstreamEOF = false
            var upstreamToClientEOF = false
            var closed = false
        }
        let pairState = PairState()

        let closePair: @Sendable () -> Void = { [weak self] in
            pairState.lock.lock()
            if pairState.closed {
                pairState.lock.unlock()
                return
            }
            pairState.closed = true
            pairState.lock.unlock()

            client.stateUpdateHandler = nil
            upstream.stateUpdateHandler = nil
            client.cancel()
            upstream.cancel()

            if let self {
                self.lock.lock()
                self.activeConnections.removeValue(forKey: id)
                self.lock.unlock()
            }
        }

        let markDirectionEOF: @Sendable (Bool) -> Void = { isClientToUpstream in
            let bothDone: Bool = pairState.lock.withLock {
                if isClientToUpstream {
                    pairState.clientToUpstreamEOF = true
                } else {
                    pairState.upstreamToClientEOF = true
                }
                return pairState.clientToUpstreamEOF && pairState.upstreamToClientEOF
            }
            if bothDone {
                closePair()
            }
        }

        let maybeStartPumping: @Sendable () -> Void = {
            let shouldStart: Bool = pairState.lock.withLock {
                guard !pairState.closed, !pairState.pumpingStarted,
                      pairState.clientReady, pairState.upstreamReady else {
                    return false
                }
                pairState.pumpingStarted = true
                return true
            }
            guard shouldStart else { return }

            Self.pump(
                from: client,
                to: upstream,
                onEOF: { markDirectionEOF(true) },
                onError: closePair
            )
            Self.pump(
                from: upstream,
                to: client,
                onEOF: { markDirectionEOF(false) },
                onError: closePair
            )
        }

        client.stateUpdateHandler = { state in
            switch state {
            case .ready:
                pairState.lock.lock()
                pairState.clientReady = true
                pairState.lock.unlock()
                maybeStartPumping()
            case .failed, .cancelled:
                closePair()
            default:
                break
            }
        }

        upstream.stateUpdateHandler = { state in
            switch state {
            case .ready:
                pairState.lock.lock()
                pairState.upstreamReady = true
                pairState.lock.unlock()
                maybeStartPumping()
            case .failed, .cancelled:
                closePair()
            default:
                break
            }
        }

        client.start(queue: queue)
        upstream.start(queue: queue)
    }

    private static func pump(
        from source: NWConnection,
        to destination: NWConnection,
        onEOF: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable () -> Void
    ) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil {
                        onError()
                        return
                    }
                    if error != nil {
                        onError()
                    } else if isComplete {
                        destination.send(
                            content: nil,
                            contentContext: .finalMessage,
                            isComplete: true,
                            completion: .contentProcessed { finErr in
                                if finErr != nil {
                                    onError()
                                } else {
                                    onEOF()
                                }
                            }
                        )
                    } else {
                        Self.pump(from: source, to: destination, onEOF: onEOF, onError: onError)
                    }
                })
                return
            }

            if error != nil {
                onError()
                return
            }

            if isComplete {
                destination.send(
                    content: nil,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { finErr in
                        if finErr != nil {
                            onError()
                        } else {
                            onEOF()
                        }
                    }
                )
                return
            }

            Self.pump(from: source, to: destination, onEOF: onEOF, onError: onError)
        }
    }
}
