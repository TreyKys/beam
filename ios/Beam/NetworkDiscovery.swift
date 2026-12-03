import Foundation
import Darwin
import SystemConfiguration

/// Discovers active local IPv4 addresses on the iPhone — both Wi‑Fi (`en0`)
/// and Personal Hotspot / USB tethering (`bridge100`, `en1`, `en2`, `ap1`),
/// so Beam works 100% offline with zero router or internet connection.
public struct LocalEndpoint: Equatable, Identifiable {
    public enum Kind: String, Equatable {
        case wifi = "Wi‑Fi"
        case hotspot = "Hotspot / USB"
        case other = "Local LAN"
    }

    public var id: String { "\(interface):\(ip)" }
    public let interface: String
    public let ip: String
    public let kind: Kind
}

public enum NetworkDiscovery {
    public static func activeEndpoints() -> [LocalEndpoint] {
        var results: [LocalEndpoint] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(first) }

        var seen = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor?.pointee {
            defer { cursor = ifa.ifa_next }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: ifa.ifa_name)
            // Skip cellular PDP interfaces (`pdp_ip0` etc.) and VPN tunnels (`utun*`, `ipsec*`).
            if name.hasPrefix("pdp_ip") || name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("awdl") || name.hasPrefix("llw") {
                continue
            }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard rc == 0 else { continue }
            let ip = String(cString: host)
            guard isPrivateIPv4(ip), !seen.contains(ip) else { continue }
            seen.insert(ip)

            let kind: LocalEndpoint.Kind
            if name == "en0" {
                kind = .wifi
            } else if name.hasPrefix("bridge") || name == "ap1" || name == "en1" || name == "en2" {
                kind = .hotspot
            } else {
                kind = .other
            }
            results.append(LocalEndpoint(interface: name, ip: ip, kind: kind))
        }

        // Prefer Wi‑Fi (`en0`), then Personal Hotspot (`bridge100`), then others.
        return results.sorted { a, b in
            func rank(_ k: LocalEndpoint.Kind) -> Int {
                switch k {
                case .wifi: return 0
                case .hotspot: return 1
                case .other: return 2
                }
            }
            return rank(a.kind) < rank(b.kind)
        }
    }

    private static func isPrivateIPv4(_ ip: String) -> Bool {
        guard let o = DERCertificate.parseIPv4(ip) else { return false }
        if o[0] == 10 { return true }
        if o[0] == 172 && (16...31).contains(o[1]) { return true }
        if o[0] == 192 && o[1] == 168 { return true }
        if o[0] == 169 && o[1] == 254 { return true } // link-local USB/Ad-hoc
        return false
    }
}

// Import DERCertificate helper from BeamCore
import BeamCore
