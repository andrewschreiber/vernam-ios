//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Darwin
import Foundation
import Network
import VernamFfi

/// This phone's local links for a pad transfer (SPEC-v0 5.11, 5.12): the same Wi-Fi (`en0`),
/// this iPhone's Personal Hotspot (`bridge*`), or a cable (a USB-C Ethernet adapter, another
/// `en*` interface that `NWPathMonitor` reports as `.wiredEthernet`).
///
/// Pad material never crosses the internet. The core refuses every non-local address
/// (`transferAddressAllowed`), but that check alone is not enough: a VPN can use a private range.
/// So this file also keeps cellular (`pdp_ip*`), VPN (`utun*`, `ipsec*`), AWDL and loopback out
/// of the hints, and the sender checks the interface that each address routes through.
public enum VernamLocalNetwork {

    public enum Kind: Sendable, Equatable {
        /// `en0` on an iPhone, or an interface `NWPathMonitor` reports as `.wifi`.
        case wifi
        /// This iPhone's Personal Hotspot (`bridge*`).
        case hotspot
        /// `NWPathMonitor` reports `.wiredEthernet`: a USB-C Ethernet adapter (a cable).
        case wired
        /// Another `en*` interface that the monitor did not classify. Allowed (it is a local
        /// Ethernet-type link), but never labelled "wired".
        case otherEthernet
    }

    public struct Address: Equatable, Sendable {
        public var interface: String
        /// The interface index (the scope of an IPv6 link-local address).
        public var index: UInt32
        /// The address without a `%zone`.
        public var ip: String
        public var isIPv6: Bool
        public var kind: Kind

        /// `ip:port`, IPv6 in brackets and without a zone (vernam-transfer hints).
        public func hint(port: UInt16) -> String {
            isIPv6 ? "[\(ip)]:\(port)" : "\(ip):\(port)"
        }
    }

    /// The kind of a local link, or nil for an interface a pad must never use.
    static func kind(of name: String, types: [String: NWInterface.InterfaceType]) -> Kind? {
        if name.hasPrefix("bridge") { return .hotspot }
        guard name.hasPrefix("en") else { return nil }
        switch types[name] {
        case .wiredEthernet: return .wired
        case .wifi: return .wifi
        case .cellular, .loopback: return nil
        default: return name == "en0" ? .wifi : .otherEthernet
        }
    }

    // MARK: Listener

    /// The listener's bind address. `[::]:0` takes IPv4 and IPv6 on one socket when the kernel's
    /// `net.inet6.ip6.v6only` is 0 (the Darwin default; Rust's `TcpListener` does not set
    /// `IPV6_V6ONLY`). Otherwise `0.0.0.0:0`, and no IPv6 hint is advertised (research 17 B11:
    /// an IPv6 hint to an IPv4 socket is dead and costs the 3 s connect timeout).
    public static var listenAddress: String {
        dualStack ? "[::]:0" : "0.0.0.0:0"
    }

    public static var dualStack: Bool {
        var value: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("net.inet6.ip6.v6only", &value, &size, nil, 0) == 0 else { return false }
        return value == 0
    }

    // MARK: Addresses

    /// Up addresses on local links, each allowed by the core policy. IPv4 (RFC 1918 and the
    /// `169.254/16` of a cable with no DHCP) on every local link. With `includeIPv6` (a dual-stack
    /// listener) also
    /// IPv6 unique-local addresses, and IPv6 link-local addresses of wired links only (the sender
    /// supplies the scope, SPEC-v0 5.12). Never a global IPv6 address: the core refuses it.
    public static func addresses(includeIPv6: Bool, types: [String: NWInterface.InterfaceType] = VernamLinkMonitor.shared.interfaceTypes()) -> [Address] {
        var out: [Address] = []
        for entry in interfaceAddresses() {
            guard let kind = kind(of: entry.interface, types: types) else { continue }
            guard transferAddressAllowed(ip: entry.ip), let scope = transferAddressScope(ip: entry.ip) else { continue }
            if entry.isIPv6 {
                guard includeIPv6 else { continue }
                switch scope {
                case .uniqueLocal: break
                case .linkLocal where kind == .wired: break
                default: continue
                }
            }
            out.append(Address(interface: entry.interface, index: entry.index, ip: entry.ip, isIPv6: entry.isIPv6, kind: kind))
        }
        return out.sorted { rank($0) < rank($1) }
    }

    /// Wired first (SPEC-v0 5.12: a `169.254` hint first when the link has one), then Wi-Fi,
    /// the hotspot and other Ethernet links; IPv6 last.
    private static func rank(_ a: Address) -> (Int, Int, Int, String) {
        let kindRank: Int
        switch a.kind {
        case .wired: kindRank = 0
        case .wifi: kindRank = 1
        case .hotspot: kindRank = 2
        case .otherEthernet: kindRank = 3
        }
        let familyRank = a.isIPv6 ? (a.ip.lowercased().hasPrefix("fe80") ? 2 : 1) : 0
        let linkLocalV4 = (!a.isIPv6 && a.ip.hasPrefix("169.254.")) ? 0 : 1
        return (familyRank, kindRank, linkLocalV4, a.interface)
    }

    /// Hints for a listener on `port`, at most 8 (the hints field holds 512 bytes). IPv6 only for
    /// a dual-stack listener (`includeIPv6`).
    public static func hints(port: UInt16, includeIPv6: Bool) -> [String] {
        var out: [String] = []
        var used = 0
        for address in addresses(includeIPv6: includeIPv6) {
            let hint = address.hint(port: port)
            guard used + hint.utf8.count + 1 <= 400, out.count < 8 else { break }
            out.append(hint)
            used += hint.utf8.count + 1
        }
        return out
    }

    // MARK: Sender

    /// `TransferOptions.linkLocalScopes`: the wired (and other Ethernet) interfaces that have an
    /// IPv6 link-local address, wired first. An IPv6 link-local hint is tried on these only, so it
    /// can never leave on Wi-Fi to a stranger or on a VPN.
    public static func linkLocalScopes(types: [String: NWInterface.InterfaceType] = VernamLinkMonitor.shared.interfaceTypes()) -> [UInt32] {
        var wired: [UInt32] = []
        var other: [UInt32] = []
        for entry in interfaceAddresses() where entry.isIPv6 && entry.ip.lowercased().hasPrefix("fe80") {
            switch kind(of: entry.interface, types: types) {
            case .wired: if !wired.contains(entry.index) { wired.append(entry.index) }
            case .otherEthernet: if !other.contains(entry.index) { other.append(entry.index) }
            default: break
            }
        }
        return wired + other
    }

    /// Keeps the hints this phone would reach over a local link. An IPv4 or unique-local hint
    /// stays only if the kernel routes it out of a Wi-Fi, hotspot or Ethernet interface (a route
    /// lookup with an unconnected UDP socket: no packet is sent). A hint routed to cellular or a
    /// VPN, or with no route, is dropped. An IPv6 link-local hint stays: the core tries it only on
    /// `linkLocalScopes`. A Wi-Fi hint (`wifi:`) stays: the core skips it for TCP.
    ///
    /// The route can change between this check and the connect (for example a VPN that comes up
    /// in that moment). The receiver's route check after the transfer is the second guard.
    public static func routableHints(_ hints: [String], types: [String: NWInterface.InterfaceType] = VernamLinkMonitor.shared.interfaceTypes()) -> [String] {
        let addresses = interfaceAddresses()
        return hints.filter { hint in
            if hint.hasPrefix("wifi:") { return true }
            guard let (ip, port) = splitHint(hint) else { return false }
            if ip.lowercased().hasPrefix("fe80") { return true }
            guard let local = routeSource(ip: ip, port: port) else { return false }
            guard let interface = interface(of: local, in: addresses) else { return false }
            return kind(of: interface, types: types) != nil
        }
    }

    /// The local link a transfer used, from its `TransferRoute.localAddress`, or nil when that
    /// address is not on a Wi-Fi, hotspot or Ethernet interface (a VPN or cellular one).
    public static func link(ofLocalAddress address: String, types: [String: NWInterface.InterfaceType] = VernamLinkMonitor.shared.interfaceTypes()) -> Kind? {
        guard let interface = interface(of: address, in: interfaceAddresses()) else { return nil }
        return kind(of: interface, types: types)
    }

    // MARK: Typed hints

    /// Parses a typed address list ("192.168.1.20:40123, ..."), keeping only `ip:port` forms. A
    /// `%zone` on an IPv6 address is dropped: the sender supplies the scope.
    public static func parseHints(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .compactMap { hint in
                guard let (ip, port) = splitHint(hint), port > 0 else { return nil }
                return ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
            }
    }

    // MARK: Private

    struct InterfaceAddress {
        var interface: String
        var index: UInt32
        var ip: String
        var isIPv6: Bool
    }

    /// Every up, non-loopback IPv4 and IPv6 address, zone removed.
    static func interfaceAddresses() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [InterfaceAddress] = []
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
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard let ip = numericHost(sa, length: length) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            out.append(InterfaceAddress(interface: name, index: if_nametoindex(entry.pointee.ifa_name), ip: ip, isIPv6: family == AF_INET6))
        }
        return out
    }

    private static func numericHost(_ sa: UnsafePointer<sockaddr>, length: socklen_t) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return normalize(String(cString: host))
    }

    /// Lowercase, no `%zone`, and an IPv4-mapped IPv6 address as its IPv4 part (a dual-stack
    /// listener reports an IPv4 peer as `::ffff:a.b.c.d`).
    static func normalize(_ ip: String) -> String {
        var s = ip.lowercased()
        if let percent = s.firstIndex(of: "%") { s = String(s[..<percent]) }
        if s.hasPrefix("::ffff:"), s.contains(".") { s = String(s.dropFirst(7)) }
        return s
    }

    private static func interface(of address: String, in addresses: [InterfaceAddress]) -> String? {
        let ip = normalize(address)
        return addresses.first { $0.ip == ip }?.interface
    }

    /// `ip:port` or `[ip]:port` (a `%zone` is dropped) -> (ip, port).
    static func splitHint(_ hint: String) -> (String, UInt16)? {
        let host: Substring
        let portText: Substring
        if hint.hasPrefix("[") {
            guard let close = hint.firstIndex(of: "]") else { return nil }
            host = hint[hint.index(after: hint.startIndex)..<close]
            let rest = hint[hint.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            portText = rest.dropFirst()
        } else {
            guard let colon = hint.lastIndex(of: ":") else { return nil }
            host = hint[..<colon]
            portText = hint[hint.index(after: colon)...]
            // A bare IPv6 address needs brackets.
            guard !host.contains(":") else { return nil }
        }
        guard let port = UInt16(portText) else { return nil }
        var ip = String(host)
        if let percent = ip.firstIndex(of: "%") { ip = String(ip[..<percent]) }
        guard !ip.isEmpty else { return nil }
        return (ip.lowercased(), port)
    }

    /// The source address the kernel picks for `ip` (`connect` on a UDP socket sends nothing).
    static func routeSource(ip: String, port: UInt16) -> String? {
        if ip.contains(":") {
            var target = sockaddr_in6()
            target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = port.bigEndian
            guard inet_pton(AF_INET6, ip, &target.sin6_addr) == 1 else { return nil }
            return withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    routeSource(family: AF_INET6, target: $0, length: socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &target.sin_addr) == 1 else { return nil }
        return withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                routeSource(family: AF_INET, target: $0, length: socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func routeSource(family: Int32, target: UnsafePointer<sockaddr>, length: socklen_t) -> String? {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard connect(fd, target, length) == 0 else { return nil }
        var local = sockaddr_storage()
        var localLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &localLength) == 0 }
        }
        guard ok else { return nil }
        return withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { numericHost($0, length: localLength) }
        }
    }
}

/// `NWPathMonitor` for the interface types (`.wifi`, `.wiredEthernet`, `.cellular`) by name, and
/// whether a wired link is up. Started on first use; it runs for the life of the process.
public final class VernamLinkMonitor: @unchecked Sendable {
    public static let shared = VernamLinkMonitor()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "im.vernam.linkmonitor", qos: .utility)
    private var started = false
    private var types: [String: NWInterface.InterfaceType] = [:]
    /// Names the wired monitor reports now (an unplugged adapter leaves this set).
    private var wiredNames: Set<String> = []
    private var wiredUp = false
    private var gotFirst = false
    private let firstUpdate = DispatchSemaphore(value: 0)
    private var observers: [UUID: (Bool) -> Void] = [:]
    private var all: NWPathMonitor?
    private var wired: NWPathMonitor?

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        let all = NWPathMonitor()
        all.pathUpdateHandler = { [weak self] path in self?.update(all: path) }
        let wired = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
        wired.pathUpdateHandler = { [weak self] path in self?.update(wired: path) }
        self.all = all
        self.wired = wired
        all.start(queue: queue)
        wired.start(queue: queue)
    }

    /// Interface types by name. Waits up to 0.5 s for the monitor's first answer (call off the
    /// main thread); without it, names alone decide (`en0` Wi-Fi, never "wired").
    public func interfaceTypes() -> [String: NWInterface.InterfaceType] {
        start()
        lock.lock()
        let ready = gotFirst
        lock.unlock()
        if !ready, !Thread.isMainThread, firstUpdate.wait(timeout: .now() + 0.5) == .success {
            // Wake the next waiter too.
            firstUpdate.signal()
        }
        lock.lock()
        defer { lock.unlock() }
        var merged = types
        for name in wiredNames {
            merged[name] = .wiredEthernet
        }
        return merged
    }

    /// True when `NWPathMonitor(requiredInterfaceType: .wiredEthernet)` is satisfied.
    public var isWiredUp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wiredUp
    }

    /// Calls `handler` on the main queue now and whenever the wired link comes or goes.
    public func observeWired(_ handler: @escaping (Bool) -> Void) -> UUID {
        start()
        let id = UUID()
        lock.lock()
        observers[id] = handler
        let now = wiredUp
        lock.unlock()
        DispatchQueue.main.async { handler(now) }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        observers[id] = nil
        lock.unlock()
    }

    private func update(all path: NWPath) {
        var next: [String: NWInterface.InterfaceType] = [:]
        for interface in path.availableInterfaces {
            next[interface.name] = interface.type
        }
        lock.lock()
        types = next
        let first = !gotFirst
        gotFirst = true
        lock.unlock()
        if first { firstUpdate.signal() }
    }

    private func update(wired path: NWPath) {
        lock.lock()
        let up = path.status == .satisfied
        let changed = up != wiredUp
        wiredUp = up
        wiredNames = Set(path.availableInterfaces.filter { $0.type == .wiredEthernet }.map(\.name))
        let handlers = changed ? Array(observers.values) : []
        lock.unlock()
        for handler in handlers {
            DispatchQueue.main.async { handler(up) }
        }
    }
}
