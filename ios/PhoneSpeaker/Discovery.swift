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

    static func scan(timeout: TimeInterval = 2.0,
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

        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = StreamClient.port.bigEndian
        target.sin_addr.s_addr = in_addr_t(0xFFFF_FFFF)   // 255.255.255.255

        let probe = Array("PSPCDISC".utf8)
        var found: [String: DiscoveredServer] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        var nextProbe = Date.distantPast

        var inbox = [UInt8](repeating: 0, count: 2048)
        let inboxCapacity = inbox.count

        while Date() < deadline {
            if Date() >= nextProbe {
                withUnsafePointer(to: &target) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        _ = sendto(handle, probe, probe.count, 0,
                                   address, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                nextProbe = Date().addingTimeInterval(0.5)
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

    private static func ipString(from address: in_addr) -> String {
        var source = address
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &source, &text, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return ""
        }
        return String(cString: text)
    }
}
