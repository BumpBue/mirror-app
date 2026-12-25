import Darwin
import Foundation

struct LocalIPAddress: Identifiable, Hashable {
    let interfaceName: String
    let address: String

    var id: String { "\(interfaceName)-\(address)" }
}

struct LogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let message: String

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    init(message: String, date: Date = Date()) {
        self.timestamp = Self.formatter.string(from: date)
        self.message = message
    }
}

enum NetworkUtils {
    static func localIPv4Addresses() -> [LocalIPAddress] {
        var results: [LocalIPAddress] = []
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return results
        }
        defer { freeifaddrs(ifaddrPointer) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = pointer {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUpAndRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUpAndRunning, !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let status = getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if status == 0 {
                        let ip = String(cString: hostname)
                        if !ip.hasPrefix("169.254.") {
                            results.append(LocalIPAddress(interfaceName: name, address: ip))
                        }
                    }
                }
            }

            pointer = interface.ifa_next
        }

        // Prioritize en0 (Wi-Fi) first, then bridge/ap (Hotspot), then other en*
        return results.sorted { lhs, rhs in
            if lhs.interfaceName == "en0" && rhs.interfaceName != "en0" { return true }
            if rhs.interfaceName == "en0" && lhs.interfaceName != "en0" { return false }
            return lhs.interfaceName < rhs.interfaceName
        }
    }
}
