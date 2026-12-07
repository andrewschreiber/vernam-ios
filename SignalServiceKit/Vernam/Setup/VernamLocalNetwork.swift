//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Darwin
import Foundation

/// This phone's addresses on local networks, for the `ip:port` hints of a pad transfer
/// (SPEC-v0 5): the same Wi-Fi (`en0`), this iPhone's own Personal Hotspot (`bridge100`, where a
/// peer joined it), or a USB/hotspot link to an Android phone. Cellular (`pdp_ip*`), VPN
/// (`utun*`, `ipsec*`) and loopback are left out: a peer cannot reach those directly.
public enum VernamLocalNetwork {

    public struct Address: Equatable, Sendable {
        public var interface: String
        public var ip: String
        public var isIPv6: Bool

        /// A friendly name for the screen.
        public var kind: String {
            if interface.hasPrefix("bridge") { return "this iPhone's hotspot" }
            if interface == "en0" { return "Wi-Fi" }
            return interface
        }

        /// `ip:port`, IPv6 in brackets (vernam-transfer hints).
        public func hint(port: UInt16) -> String {
            isIPv6 ? "[\(ip)]:\(port)" : "\(ip):\(port)"
        }
    }

    static func isUsable(interface name: String) -> Bool {
        name == "en0" || name.hasPrefix("en") || name.hasPrefix("bridge")
    }

    /// Up, non-loopback addresses on usable interfaces. IPv4 first; IPv6 only global or
    /// unique-local (a link-local address needs a zone id that the hints cannot carry).
    public static func addresses() -> [Address] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var v4: [Address] = []
        var v6: [Address] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard
                flags & IFF_UP != 0,
                flags & IFF_LOOPBACK == 0,
                let sa = entry.pointee.ifa_addr
            else {
                continue
            }
            let name = String(cString: entry.pointee.ifa_name)
            guard isUsable(interface: name) else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if family == AF_INET {
                if ip.hasPrefix("169.254.") { continue }
                v4.append(Address(interface: name, ip: ip, isIPv6: false))
            } else {
                let lower = ip.lowercased()
                if lower.hasPrefix("fe80") || lower.contains("%") { continue }
                v6.append(Address(interface: name, ip: ip, isIPv6: true))
            }
        }
        let order: (Address, Address) -> Bool = { a, b in
            (a.interface == "en0" ? 0 : 1, a.interface) < (b.interface == "en0" ? 0 : 1, b.interface)
        }
        return v4.sorted(by: order) + v6.sorted(by: order)
    }

    /// Hints for a listener on `port`, at most 8 (the hints field holds 512 bytes).
    public static func hints(port: UInt16) -> [String] {
        var out: [String] = []
        var used = 0
        for address in addresses() {
            let hint = address.hint(port: port)
            guard used + hint.utf8.count + 1 <= 400, out.count < 8 else { break }
            out.append(hint)
            used += hint.utf8.count + 1
        }
        return out
    }

    /// Parses a typed address list ("192.168.1.20:40123, ..."), keeping only `ip:port` forms.
    public static func parseHints(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { hint in
                guard let colon = hint.lastIndex(of: ":"), let port = UInt16(hint[hint.index(after: colon)...]) else {
                    return false
                }
                return port > 0
            }
    }
}
