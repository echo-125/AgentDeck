import Darwin
import Foundation

enum DiscoveryService {
    /// Sends `AGENTDECK_DISCOVER_V1` via UDP broadcast (and optional explicit targets)
    /// and collects unique server replies until `timeout`.
    static func scan(
        port: Int = AgentDeckConstants.defaultDiscoveryPort,
        extraTargets: [String] = [],
        timeout: TimeInterval = 1.6,
        completion: @escaping ([DiscoveryResult]) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let results = performScan(port: port, extraTargets: extraTargets, timeout: timeout)
            DispatchQueue.main.async {
                completion(results)
            }
        }
    }

    static func scanSync(
        port: Int = AgentDeckConstants.defaultDiscoveryPort,
        extraTargets: [String] = [],
        timeout: TimeInterval = 1.6
    ) -> [DiscoveryResult] {
        performScan(port: port, extraTargets: extraTargets, timeout: timeout)
    }

    private static func performScan(
        port: Int,
        extraTargets: [String],
        timeout: TimeInterval
    ) -> [DiscoveryResult] {
        let clampedPort = UInt16(max(1, min(65535, port)))
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            DebugLogger.shared.log("UDP socket 创建失败 errno=\(errno)", category: .err)
            return []
        }
        defer { Darwin.close(fd) }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var targets = Set<String>()
        targets.insert("255.255.255.255")
        for bcast in localBroadcastAddresses() {
            targets.insert(bcast)
        }
        for host in extraTargets {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                targets.insert(trimmed)
            }
        }

        guard let magicData = AgentDeckConstants.discoveryMagic.data(using: .ascii) else {
            return []
        }

        for targetIP in targets {
            sendPacket(fd: fd, ip: targetIP, port: clampedPort, data: magicData)
        }

        DebugLogger.shared.log(
            "UDP 发现探测已发出 port=\(clampedPort) targets=\(targets.sorted().joined(separator: ","))",
            category: .net
        )

        var found: [String: DiscoveryResult] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        var recvBuf = [UInt8](repeating: 0, count: 4096)

        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1, min(250, Int(remaining * 1000.0))))
            let ready = Darwin.poll(&pfd, 1, waitMs)
            if ready <= 0 {
                if ready < 0 && errno != EINTR { break }
                continue
            }
            guard (pfd.revents & Int16(POLLIN)) != 0 else { continue }

            var srcAddr = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = recvBuf.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &srcAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &srcLen)
                    }
                }
            }
            if n <= 0 { continue }

            let ip = ipString(from: srcAddr.sin_addr)
            let data = Data(recvBuf[0..<n])
            if let parsed = parseReply(data: data, ip: ip, fallbackPort: Int(clampedPort)) {
                found[parsed.id] = parsed
                DebugLogger.shared.log(
                    "UDP 发现响应: \(parsed.server) @ \(parsed.ip) tcp=\(parsed.port) gw=\(parsed.gatewayPort ?? -1) auth=\(parsed.authRequired)",
                    category: .net
                )
            }
        }

        return found.values.sorted { $0.ip < $1.ip }
    }

    private static func sendPacket(fd: Int32, ip: String, port: UInt16, data: Data) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard Darwin.inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            return
        }
        _ = data.withUnsafeBytes { rawBuf -> ssize_t in
            guard let base = rawBuf.baseAddress else { return -1 }
            return withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.sendto(fd, base, rawBuf.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func parseReply(data: Data, ip: String, fallbackPort: Int) -> DiscoveryResult? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let proto = obj["proto"] as? Int ?? 2
        let protoMinor = obj["proto_minor"] as? Int ?? 0
        let server = obj["server"] as? String ?? "AgentDeck IME"
        let serverVersion = obj["server_version"] as? String ?? ""
        let port = obj["port"] as? Int ?? fallbackPort
        let gatewayPort = obj["gateway_port"] as? Int
        let authRequired = obj["auth_required"] as? Bool ?? false
        let caps = obj["capabilities"] as? [String] ?? []
        return DiscoveryResult(
            ip: ip,
            server: server,
            serverVersion: serverVersion,
            proto: proto,
            protoMinor: protoMinor,
            port: port,
            gatewayPort: gatewayPort,
            authRequired: authRequired,
            capabilities: caps
        )
    }

    private static func ipString(from addr: in_addr) -> String {
        var copy = addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard Darwin.inet_ntop(AF_INET, &copy, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return ""
        }
        return String(cString: buffer)
    }

    private static func localBroadcastAddresses() -> [String] {
        var result: [String] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return result
        }
        defer { Darwin.freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let interface = ptr?.pointee {
            defer { ptr = interface.ifa_next }
            let flags = Int32(interface.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = interface.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            if (flags & IFF_BROADCAST) != 0, let dstAddr = interface.ifa_dstaddr,
               dstAddr.pointee.sa_family == UInt8(AF_INET) {
                let sin = dstAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let bcast = ipString(from: sin.sin_addr)
                if !bcast.isEmpty && bcast != "0.0.0.0" {
                    result.append(bcast)
                }
            } else if let maskAddr = interface.ifa_netmask,
                      maskAddr.pointee.sa_family == UInt8(AF_INET) {
                let ipSin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let maskSin = maskAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let bcastAddr = in_addr(s_addr: ipSin.sin_addr.s_addr | ~maskSin.sin_addr.s_addr)
                let bcast = ipString(from: bcastAddr)
                if !bcast.isEmpty && bcast != "0.0.0.0" {
                    result.append(bcast)
                }
            }
        }
        return result
    }
}
