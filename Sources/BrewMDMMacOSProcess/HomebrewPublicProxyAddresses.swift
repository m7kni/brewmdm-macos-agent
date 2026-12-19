import BrewMDMProtocol
import Darwin

/// The wire schema checks syntax. The Mac's managed proxy policy additionally
/// permits only public IP literals, without consulting DNS or the network.
enum HomebrewPublicProxyAddresses {
    static func permits(_ proxy: BrewConfigurationProxyV3) -> Bool {
        for url in [proxy.httpsProxy, proxy.httpProxy, proxy.allProxy].compactMap({ $0 }) {
            // The protocol decoder has already checked the scheme, host syntax
            // and port. Do not normalise the authority before checking it.
            guard let schemeEnd = url.firstIndex(of: "/"), let portStart = url.lastIndex(of: ":") else {
                return false
            }
            let authorityStart = url.index(schemeEnd, offsetBy: 2)
            guard authorityStart < portStart else { return false }
            let host = url[authorityStart..<portStart]
            let address = host.hasPrefix("[") ? host.dropFirst().dropLast() : host
            guard isPublicLiteral(String(address)) else { return false }
        }
        guard let bypass = proxy.noProxy, !bypass.isEmpty else { return true }
        return bypass.split(separator: ",", omittingEmptySubsequences: false).allSatisfy {
            isPublicLiteral(String($0))
        }
    }

    private static func isPublicLiteral(_ address: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            return withUnsafeBytes(of: ipv4) { publicIPv4($0[0], $0[1], $0[2]) }
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, address, &ipv6) == 1 else { return false }
        return withUnsafeBytes(of: ipv6) { publicIPv6($0) }
    }

    // IANA IPv4 special-purpose registry, including globally reachable entries.
    // Also exclude multicast and reserved space.
    private static func publicIPv4(_ first: UInt8, _ second: UInt8, _ third: UInt8) -> Bool {
        switch (first, second, third) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _), (172, 16...31, _),
             (192, 0, 0), (192, 0, 2), (192, 31, 196), (192, 52, 193), (192, 88, 99), (192, 168, _),
             (192, 175, 48), (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224...255, _, _): false
        default: true
        }
    }

    // Limit IPv6 to global unicast (2000::/3), excluding special-purpose
    // assignments, transition ranges and documentation. Mapped IPv4 and NAT64
    // are outside 2000::/3 and are never treated as native addresses.
    private static func publicIPv6(_ address: UnsafeRawBufferPointer) -> Bool {
        switch (address[0], address[1], address[2], address[3]) {
        case (0x20, 0x01, 0...1, _), (0x20, 0x01, 0x0d, 0xb8), (0x20, 0x02, _, _),
             (0x3f, 0xfe, _, _), (0x3f, 0xff, 0...15, _): false
        case (0x26, 0x20, 0x00, 0x4f) where address[4] == 0x80 && address[5] == 0x00: false // AS112 /48
        case (0x20...0x3f, _, _, _): true
        default: false
        }
    }
}
