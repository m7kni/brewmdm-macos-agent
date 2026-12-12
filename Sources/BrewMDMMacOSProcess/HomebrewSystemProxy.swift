import Darwin
import Foundation
import SystemConfiguration

/// Translates only global, static HTTP forward proxies and the bypass list
/// beside them. A curl environment cannot reproduce PAC, discovery or the
/// system's simple-hostname rule.
enum HomebrewSystemProxy {
    static let names: Set<String> = ["http_proxy", "https_proxy", "ftp_proxy", "all_proxy", "no_proxy"]

    static func readSettings() -> [String: Any] {
        SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
    }

    static func environment(settings: [String: Any]) -> [String: String] {
        let unsupportedFlags = [
            kSCPropNetProxiesProxyAutoConfigEnable as String,
            kSCPropNetProxiesProxyAutoDiscoveryEnable as String,
            kSCPropNetProxiesExcludeSimpleHostnames as String,
            kSCPropNetProxiesSOCKSEnable as String,
        ]
        guard unsupportedFlags.allSatisfy({ key in
            settings[key].map { ($0 as? Int) == 0 } ?? true
        }) else { return [:] }
        // macOS keeps a bypass list (by default `*.local` and `169.254/16`)
        // whether or not a proxy is on. Dropping an entry would send that
        // host through the proxy, so an entry curl cannot express omits both
        // defaults, as before.
        var bypass = ""
        if let exceptions = settings[kSCPropNetProxiesExceptionsList as String] {
            guard let list = exceptions as? [String], let translated = noProxy(exceptions: list) else { return [:] }
            bypass = translated
        }

        let schemes = [
            ("http_proxy", kSCPropNetProxiesHTTPEnable as String,
             kSCPropNetProxiesHTTPProxy as String, kSCPropNetProxiesHTTPPort as String),
            ("https_proxy", kSCPropNetProxiesHTTPSEnable as String,
             kSCPropNetProxiesHTTPSProxy as String, kSCPropNetProxiesHTTPSPort as String),
        ]
        var environment: [String: String] = [:]
        for (name, enableKey, hostKey, portKey) in schemes {
            guard let flag = settings[enableKey] else { continue }
            if (flag as? Int) == 0 { continue }
            guard (flag as? Int) == 1,
                  let host = settings[hostKey] as? String,
                  let authority = authorityHost(host),
                  let port = settings[portKey] as? Int, (1...65_535).contains(port)
            else { return [:] }
            // The keys select the destination scheme, not TLS to the proxy.
            // For HTTPS destinations libcurl uses CONNECT through the proxy.
            environment[name] = "http://\(authority):\(port)"
        }
        if !environment.isEmpty, !bypass.isEmpty { environment["no_proxy"] = bypass }
        return environment
    }

    /// The bypass list as curl's `no_proxy`, or nil when an entry has no curl
    /// equivalent. curl matches a listed name and every name beneath it, so
    /// `*.example.com` becomes `example.com` (which also covers the domain
    /// itself), and it takes IPv6 addresses unbracketed.
    private static func noProxy(exceptions: [String]) -> String? {
        var entries: [String] = []
        for exception in exceptions {
            let trimmed = exception.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let entry = noProxyEntry(trimmed) else { return nil }
            if !entries.contains(entry) { entries.append(entry) }
        }
        return entries.joined(separator: ",")
    }

    private static func noProxyEntry(_ exception: String) -> String? {
        if let slash = exception.firstIndex(of: "/") {
            return networkEntry(address: exception[..<slash], bits: exception[exception.index(after: slash)...])
        }
        if exception.hasPrefix("*.") { return domainName(exception.dropFirst(2)) }
        if exception.hasPrefix(".") { return domainName(exception.dropFirst()) }
        if exception.contains(":") {
            let address = exception.hasPrefix("[") && exception.hasSuffix("]")
                ? String(exception.dropFirst().dropLast()) : exception
            return isIPv6Address(address) ? address : nil
        }
        if exception.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            var ipv4 = in_addr()
            return inet_pton(AF_INET, exception, &ipv4) == 1 ? exception : nil
        }
        return domainName(exception[...])
    }

    /// An address range in macOS's form, where IPv4 may drop trailing zero
    /// octets (`169.254/16`), written out in full as curl's CIDR form needs.
    private static func networkEntry(address: Substring, bits: Substring) -> String? {
        guard (1...3).contains(bits.utf8.count), bits.utf8.allSatisfy({ (48...57).contains($0) }),
              let prefix = Int(bits)
        else { return nil }
        if address.contains(":") {
            guard prefix <= 128, isIPv6Address(address) else { return nil }
            return "\(address)/\(prefix)"
        }
        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        guard prefix <= 32, (1...4).contains(octets.count), octets.allSatisfy({ octet in
            (1...3).contains(octet.utf8.count) && octet.utf8.allSatisfy { (48...57).contains($0) }
                && (Int(octet) ?? 256) <= 255
        }) else { return nil }
        let padded = octets.map { String(Int($0) ?? 0) } + Array(repeating: "0", count: 4 - octets.count)
        return padded.joined(separator: ".") + "/\(prefix)"
    }

    /// A DNS name that is not an address, without a trailing dot.
    private static func domainName(_ name: Substring) -> String? {
        let name = name.hasSuffix(".") ? name.dropLast() : name
        guard isHostName(name), !name.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
        return String(name)
    }

    private static func authorityHost(_ host: String) -> String? {
        guard !host.isEmpty, host.utf8.count <= 254, !host.utf8.contains(0) else { return nil }
        if host.contains(":") {
            let address = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            return isIPv6Address(address) ? "[\(address)]" : nil
        }
        return isHostName(host.hasSuffix(".") ? host.dropLast() : host[...]) ? host : nil
    }

    /// A plain IPv6 address. Darwin's inet_pton also accepts a zone suffix
    /// (`fe80::1%en0`), which neither a proxy URL nor curl's no_proxy takes
    /// as written.
    private static func isIPv6Address(_ address: some StringProtocol) -> Bool {
        var ipv6 = in6_addr()
        return !address.utf8.contains(37) && inet_pton(AF_INET6, String(address), &ipv6) == 1
    }

    private static func isHostName(_ name: Substring) -> Bool {
        guard name.utf8.count <= 253 else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return !labels.isEmpty && labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { byte in
                    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
                }
        }
    }
}
