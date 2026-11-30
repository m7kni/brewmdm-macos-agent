import Darwin
import Foundation
import SystemConfiguration

/// Translates only global, static HTTP forward proxies. A curl environment
/// cannot reproduce PAC, discovery or the system's proxy bypass rules.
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
        if let exceptions = settings[kSCPropNetProxiesExceptionsList as String],
           (exceptions as? [String])?.isEmpty != true {
            return [:]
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
        return environment
    }

    private static func authorityHost(_ host: String) -> String? {
        guard !host.isEmpty, host.utf8.count <= 254, !host.utf8.contains(0) else { return nil }
        if host.contains(":") {
            let address = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            var ipv6 = in6_addr()
            return inet_pton(AF_INET6, address, &ipv6) == 1 ? "[\(address)]" : nil
        }
        let labels = (host.hasSuffix(".") ? host.dropLast() : host[...])
            .split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty, labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { byte in
                    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
                }
        }) else { return nil }
        return host
    }
}
