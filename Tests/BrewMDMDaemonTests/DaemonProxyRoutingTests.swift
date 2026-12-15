import BrewMDMDeviceIdentity
import BrewMDMEndpointUpdate
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport
@testable import BrewMDMReportingTransport

@Suite("Daemon Foundation proxy routing", .serialized)
struct DaemonProxyRoutingTests {
    enum Path: CaseIterable, Sendable {
        case enrolment, agentAPI, operationStream, updateResolve, packageDownload
    }

    enum Settings: CaseIterable, Sendable {
        case fixed, pac
    }

    @Test("every daemon transport opens a tunnel to the configured HTTPS origin",
          .timeLimit(.minutes(1)), arguments: Path.allCases, Settings.allCases)
    func routesViaProxy(path: Path, settings: Settings) async throws {
        let proxy = try ProxyFixtureListener()
        let pac = settings == .pac ? try ProxyFixtureListener() : nil
        let origin = try #require(URL(string: "https://agent.invalid:8443"))
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))

        // Only record CONNECT; never tunnel to an origin or impersonate its TLS server.
        let proxyExchange = Task.detached {
            try proxy.exchange(status: "502 Bad Gateway")
        }
        let pacExchange = pac.map { listener in
            Task.detached {
                try listener.exchange(
                    status: "200 OK", type: "application/x-ns-proxy-autoconfig",
                    body: "function FindProxyForURL(url, host) { return 'PROXY 127.0.0.1:\(proxy.port)'; }"
                )
            }
        }
        // Substitute fixture settings on these sessions only. The shipped transports leave
        // selection to macOS; the test runner never changes a network service or a profile.
        let pacPort = pac?.port
        let proxyPort = proxy.port
        let configure: @Sendable (URLSessionConfiguration) -> Void = { configuration in
            #expect(configuration.connectionProxyDictionary == nil)
            configuration.timeoutIntervalForRequest = 5
            configuration.timeoutIntervalForResource = 8
            if let pacPort {
                configuration.connectionProxyDictionary = [
                    "ProxyAutoConfigEnable": 1,
                    "ProxyAutoConfigURLString": "http://127.0.0.1:\(pacPort)/agent.pac",
                ]
            } else {
                configuration.connectionProxyDictionary = [
                    "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(proxyPort),
                    "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(proxyPort),
                ]
            }
        }

        let succeeded = (try? await requestSucceeded(
            path, origin: origin, credential: credential, configure: configure
        )) ?? false
        let connect = await proxyExchange.result
        let fetch = await pacExchange?.result
        #expect(!succeeded)
        if let fetch {
            #expect(try fetch.get().hasPrefix("GET /agent.pac HTTP/"))
        }
        let headers = try connect.get()
        #expect(headers.hasPrefix("CONNECT agent.invalid:8443 HTTP/"))
        #expect(!headers.lowercased().contains("\r\nauthorization:"))
        #expect(!headers.lowercased().contains("\r\nproxy-authorization:"))
    }

    private func requestSucceeded(
        _ path: Path,
        origin: URL,
        credential: DeviceSessionCredential,
        configure: @escaping @Sendable (URLSessionConfiguration) -> Void
    ) async throws -> Bool {
        switch path {
        case .enrolment:
            let transport = try URLSessionEnrollmentHTTPTransport(baseOrigin: origin, configureSession: configure)
            let response = try await transport.createClaim(body: Data("{}".utf8))
            return (200..<300).contains(response.statusCode)
        case .agentAPI:
            let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin, configureSession: configure)
            let response = try await transport.challenge(body: Data("{}".utf8))
            return (200..<300).contains(response.statusCode)
        case .operationStream:
            let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin, configureSession: configure)
            _ = try await transport.webSocketOperationOffer(credential: credential)
            return true
        case .updateResolve:
            let transport = try BrewMDMDaemonEndpointUpdateTransport(
                baseOrigin: origin, credential: credential, configureSession: configure
            )
            _ = try await EndpointUpdateDeliveryClient(transport: transport).resolve()
            return true
        case .packageDownload:
            let transport = try BrewMDMDaemonEndpointUpdateTransport(
                baseOrigin: origin, credential: credential, configureSession: configure
            )
            let manifestID = "40000000-0000-4000-8000-000000000001"
            let response = try await transport.get(path: "/agent/v1/endpoint-update/packages/\(manifestID)")
            return (200..<300).contains(response.head.status)
        }
    }
}

/// A bounded single HTTP exchange, on an ephemeral loopback port. No forwarding or TLS.
private final class ProxyFixtureListener: Sendable {
    let port: UInt16
    private let descriptor: Int32

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw Self.failure() }
        var owned = false
        defer { if !owned { _ = Darwin.close(fd) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else { throw Self.failure() }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard named == 0 else { throw Self.failure() }
        port = UInt16(bigEndian: address.sin_port)
        descriptor = fd
        owned = true
    }

    deinit { _ = Darwin.close(descriptor) }

    func exchange(status: String, type: String = "text/plain", body: String = "") throws -> String {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&event, 1, 8_000) == 1 else { throw URLError(.timedOut) }
        let peer = Darwin.accept(descriptor, nil, nil)
        guard peer >= 0 else { throw Self.failure() }
        defer { _ = Darwin.close(peer) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var enable: Int32 = 1
        guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &enable, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw Self.failure() }

        let request = try readHeaders(peer: peer)
        let response = Data(("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\n"
                             + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)").utf8)
        try response.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.send(peer, raw.baseAddress?.advanced(by: offset), raw.count - offset, 0)
                guard count > 0 else { throw Self.failure() }
                offset += count
            }
        }
        return request
    }

    private func readHeaders(peer: Int32) throws -> String {
        let terminator = Data("\r\n\r\n".utf8)
        var buffer = [UInt8](repeating: 0, count: 1_024)
        var request = Data()
        while request.range(of: terminator) == nil {
            guard request.count < 4_096 else { throw URLError(.badServerResponse) }
            let count = Darwin.recv(peer, &buffer, buffer.count, 0)
            guard count > 0 else { throw URLError(.badServerResponse) }
            request.append(contentsOf: buffer.prefix(count))
        }
        return String(decoding: request, as: UTF8.self)
    }

    private static func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
