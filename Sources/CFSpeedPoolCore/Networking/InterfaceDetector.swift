import Foundation
import Network
import SystemConfiguration
import Darwin

public struct PhysicalInterface: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let index: UInt32
    public let ipv4Address: String
    public let isPrimary: Bool

    public init(name: String, index: UInt32, ipv4Address: String, isPrimary: Bool) {
        self.name = name
        self.index = index
        self.ipv4Address = ipv4Address
        self.isPrimary = isPrimary
    }
}

public enum InterfaceDetector: Sendable {
    public static let virtualInterfacePrefixes: [String] = [
        "lo", "utun", "awdl", "llw", "bridge", "ap", "anpi", "gif", "stf",
        "vmnet", "vmenet", "iptap", "pktap"
    ]

    public static func isVirtualInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return virtualInterfacePrefixes.contains { lower.hasPrefix($0) }
    }

    public static func isLinkLocalIPv4(_ ip: String) -> Bool {
        ip.hasPrefix("169.254.")
    }

    public static func isValidPhysicalCandidate(
        name: String,
        ipv4Address: String,
        flags: UInt32
    ) -> Bool {
        let isUp = (flags & UInt32(IFF_UP)) != 0
        let isRunning = (flags & UInt32(IFF_RUNNING)) != 0
        guard isUp && isRunning else { return false }
        guard !isVirtualInterfaceName(name) else { return false }
        guard !ipv4Address.isEmpty, !isLinkLocalIPv4(ipv4Address) else { return false }
        return true
    }

    public static func primaryInterfaceFromSCDynamicStore() -> (name: String?, router: String?) {
        guard let store = SCDynamicStoreCreate(nil, "CFSpeedPool.InterfaceDetector" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else {
            return (nil, nil)
        }
        let name = dict["PrimaryInterface"] as? String
        let router = dict["Router"] as? String
        return (name, router)
    }

    /// Enumerates active (UP & RUNNING) non-virtual physical interfaces with valid non-link-local IPv4 addresses.
    /// Primary interface (per `SCDynamicStore`) is ordered first.
    public static func detectPhysicalInterfaces() -> [PhysicalInterface] {
        let (scPrimary, _) = primaryInterfaceFromSCDynamicStore()

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var byName: [String: PhysicalInterface] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let iface = current.pointee
            let name = String(cString: iface.ifa_name)
            let flags = iface.ifa_flags

            if let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let saLen = socklen_t(addr.pointee.sa_len)
                if getnameinfo(addr, saLen, &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = hostBuffer.withUnsafeBufferPointer { buf in
                        String(cString: buf.baseAddress!)
                    }
                    if isValidPhysicalCandidate(name: name, ipv4Address: ip, flags: flags) {
                        if byName[name] == nil {
                            let idx = if_nametoindex(name)
                            byName[name] = PhysicalInterface(
                                name: name,
                                index: idx,
                                ipv4Address: ip,
                                isPrimary: name == scPrimary
                            )
                        }
                    }
                }
            }
            cursor = iface.ifa_next
        }

        return byName.values.sorted { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary {
                return lhs.isPrimary
            }
            return lhs.name < rhs.name
        }
    }

    public static func primaryPhysicalInterface() -> PhysicalInterface? {
        detectPhysicalInterfaces().first
    }

    public static func localLANIPv4Address(preferredInterfaceName: String? = nil) -> String? {
        let all = detectPhysicalInterfaces()
        if let preferred = preferredInterfaceName, !preferred.isEmpty,
           let matched = all.first(where: { $0.name == preferred }) {
            return matched.ipv4Address
        }
        return all.first?.ipv4Address
    }

    /// Deduplicates `NWInterface` entries by interface name while preserving order.
    public static func deduplicateNWInterfaces(_ interfaces: [NWInterface]) -> [NWInterface] {
        var seen = Set<String>()
        var result: [NWInterface] = []
        result.reserveCapacity(interfaces.count)
        for iface in interfaces {
            if seen.insert(iface.name).inserted {
                result.append(iface)
            }
        }
        return result
    }

    /// Queries `NWPathMonitor` for available non-virtual interfaces, deduplicated by name.
    public static func availableNWInterfaces(timeoutSeconds: Double = 2.0) async -> [NWInterface] {
        let nonOther = await queryPathMonitor(prohibitOther: true, timeoutSeconds: timeoutSeconds)
        if !nonOther.isEmpty {
            return deduplicateNWInterfaces(nonOther)
        }
        let all = await queryPathMonitor(prohibitOther: false, timeoutSeconds: timeoutSeconds)
        return deduplicateNWInterfaces(all.filter { !isVirtualInterfaceName($0.name) })
    }

    /// Resolves a physical `NWInterface` matching `preferredName`, or auto-detects the primary physical interface.
    public static func resolveNWInterface(
        preferredName: String? = nil
    ) async -> (interface: NWInterface, info: PhysicalInterface)? {
        let physicals = detectPhysicalInterfaces()
        guard !physicals.isEmpty else { return nil }

        let chosenInfo: PhysicalInterface
        if let preferred = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           let matched = physicals.first(where: { $0.name == preferred }) {
            chosenInfo = matched
        } else {
            chosenInfo = physicals[0]
        }

        let nwInterfaces = await availableNWInterfaces()
        if let nwMatch = nwInterfaces.first(where: { $0.name == chosenInfo.name }) {
            return (nwMatch, chosenInfo)
        }

        // Fallback: check any physical interface present in NWPathMonitor
        for phys in physicals {
            if let nwMatch = nwInterfaces.first(where: { $0.name == phys.name }) {
                return (nwMatch, phys)
            }
        }
        return nil
    }

    /// Raises the process `RLIMIT_NOFILE` soft limit up to `target` (clamped to `rlim_max`).
    @discardableResult
    public static func raiseFileDescriptorLimit(to target: rlim_t = 4096) -> rlim_t {
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            return 0
        }
        let maxAllowed: rlim_t = min(target, limit.rlim_max)
        if limit.rlim_cur < maxAllowed {
            limit.rlim_cur = maxAllowed
            _ = setrlimit(RLIMIT_NOFILE, &limit)
        }
        var updated = rlimit(rlim_cur: 0, rlim_max: 0)
        if getrlimit(RLIMIT_NOFILE, &updated) == 0 {
            return updated.rlim_cur
        }
        return limit.rlim_cur
    }

    // MARK: - Private

    private static func queryPathMonitor(prohibitOther: Bool, timeoutSeconds: Double) async -> [NWInterface] {
        await withCheckedContinuation { continuation in
            let monitor = prohibitOther
                ? NWPathMonitor(prohibitedInterfaceTypes: [.other])
                : NWPathMonitor()
            let queue = DispatchQueue(label: "CFSpeedPool.InterfaceDetector.\(UUID().uuidString)")

            final class OnceBox: @unchecked Sendable {
                let lock = NSLock()
                var resumed = false
                var timeoutItem: DispatchWorkItem?
            }
            let box = OnceBox()

            let timeoutItem = DispatchWorkItem {
                box.lock.lock()
                defer { box.lock.unlock() }
                guard !box.resumed else { return }
                box.resumed = true
                monitor.cancel()
                continuation.resume(returning: [])
            }
            box.timeoutItem = timeoutItem
            queue.asyncAfter(deadline: .now() + max(0.1, timeoutSeconds), execute: timeoutItem)

            monitor.pathUpdateHandler = { path in
                box.lock.lock()
                defer { box.lock.unlock() }
                guard !box.resumed else { return }
                box.resumed = true
                box.timeoutItem?.cancel()
                monitor.cancel()
                continuation.resume(returning: path.availableInterfaces)
            }
            monitor.start(queue: queue)
        }
    }
}
