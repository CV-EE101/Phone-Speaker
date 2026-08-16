import Darwin
import Foundation

struct DiscoveredServer: Identifiable, Hashable {
    let address: String
    let name: String
    var id: String { address }
}

/// Shouts on the local subnet and collects replies from any running server.
/// iOS will ask for local network permission the first time this runs.
enum Discovery {

    static func scan(timeout: TimeInterval = 2.5,
                     completion: @escaping ([DiscoveredServer]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let results = blockingScan(timeout: timeout)
            DispatchQueue.main.async { completion(results) }
        }
    }

    private static func blockingScan(timeout: TimeInterval) -> [DiscoveredServer] {
        let handle = socket(AF_INET, SOCK_DGRAM, 0)
        guard handle >= 0 else { return [] }
        defer { close(handle) }

        var enable: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_BROADCAST,
                   &enable, socklen_t(MemoryLayout<Int32>.size))
        var window = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO,
                   &window, socklen_t(MemoryLayout<timeval>.size))

        let targets = broadcastTargets()
        let probe = Array("PSPCDISC".utf8)
        var found: [String: DiscoveredServer] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        var nextProbe = Date.distantPast

        var inbox = [UInt8](repeating: 0, count: 2048)
        let inboxCapacity = inbox.count

        while Date() < deadline {
            if Date() >= nextProbe {
                for destination in targets {
                    var target = sockaddr_in()
                    target.sin_family = sa_family_t(AF_INET)
                    target.sin_port = StreamClient.port.bigEndian
                    target.sin_addr.s_addr = destination
                    withUnsafePointer(to: &target) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                            _ = sendto(handle, probe, probe.count, 0,
                                       address, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                nextProbe = Date().addingTimeInterval(0.4)
            }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    recvfrom(handle, &inbox, inboxCapacity, 0, address, &senderLength)
                }
            }
            guard received > 8 else { continue }

            let reply = Data(inbox[0..<received])
            guard reply.prefix(8) == Data("PSPCINFO".utf8),
                  let info = try? JSONDecoder().decode(
                      ServerInfo.self, from: reply.subdata(in: 8..<reply.count)
                  ) else { continue }

            let address = ipString(from: sender.sin_addr)
            guard !address.isEmpty else { continue }
            found[address] = DiscoveredServer(address: address, name: info.name)
        }

        return found.values.sorted { $0.name < $1.name }
    }

    /// 255.255.255.255 is unreliable on iOS, so also aim at the directed
    /// broadcast address of every active IPv4 interface (e.g. 192.168.4.255).
    private static func broadcastTargets() -> [in_addr_t] {
        var targets: [in_addr_t] = [in_addr_t(0xFFFF_FFFF)]

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return targets }
        defer { freeifaddrs(head) }

        var cursor = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }

            let flags = entry.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0,
                  let rawAddress = entry.pointee.ifa_addr,
                  let rawMask = entry.pointee.ifa_netmask,
                  rawAddress.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }

            let address = rawAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            }
            let mask = rawMask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            }

            // Bitwise maths is byte-order agnostic as long as both sides match.
            let broadcast = (address & mask) | ~mask
            if !targets.contains(broadcast) {
                targets.append(broadcast)
            }
        }
        return targets
    }

    private static func ipString(from address: in_addr) -> String {
        var source = address
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &source, &text, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return ""
        }
        return String(cString: text)
    }
}
