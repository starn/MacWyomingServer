import Darwin
import Foundation

/// Local IPv4 addresses to enter in Home Assistant.
enum LocalAddresses {
    struct Entry: Identifiable, Hashable {
        var id: String { "\(interface)-\(address)" }
        let interface: String
        let address: String
    }

    static func current() -> [Entry] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var entries: [Entry] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = pointer.pointee
            let flags = Int32(item.ifa_flags)
            guard let addr = item.ifa_addr,
                addr.pointee.sa_family == UInt8(AF_INET),
                flags & IFF_UP != 0,
                flags & IFF_LOOPBACK == 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let address = host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            let name = String(cString: item.ifa_name)
            entries.append(Entry(interface: name, address: address))
        }
        // Wi-Fi / Ethernet (enX) first.
        return entries.sorted { ($0.interface.hasPrefix("en") ? 0 : 1, $0.interface) < ($1.interface.hasPrefix("en") ? 0 : 1, $1.interface) }
    }
}
