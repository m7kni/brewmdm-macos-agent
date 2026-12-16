import BrewMDMDeviceIdentity
import BrewMDMEndpointUpdate
import Darwin
import Dispatch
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
        async let connect = proxy.exchange(status: "502 Bad Gateway")
        // PROXY is a plain HTTP proxy, including for HTTPS origins reached by CONNECT.
        async let fetch = pac?.exchange(
            status: "200 OK", type: "application/x-ns-proxy-autoconfig",
            body: "function FindProxyForURL(url, host) { return 'PROXY 127.0.0.1:\(proxy.port)'; }",
            retryAfterTLSProbe: true
        )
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
        #expect(!succeeded)
        if let pacRequest = await fetch {
            switch pacRequest {
            case let .success(headers):
                #expect(headers.hasPrefix("GET /agent.pac HTTP/"))
            case let .failure(error):
                Issue.record("PAC listener did not serve /agent.pac: \(error)")
            }
        }
        let connectRequest = await connect
        guard case let .success(headers) = connectRequest else {
            Issue.record("Proxy listener did not complete a CONNECT exchange: \(connectRequest)")
            return
        }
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

/// Records one complete HTTP exchange on an ephemeral loopback port. No forwarding or TLS.
private final class ProxyFixtureListener: Sendable {
    private enum ReadError: Error {
        case oversizedHeaders
        case incompleteHeaders(bytes: Int, errno: Int32)
        case invalidUTF8
        case tlsClientHello
        case noRequest(emptyConnections: Int, tlsClientHellos: Int)
    }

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
        guard bound == 0, Darwin.listen(fd, SOMAXCONN) == 0 else { throw Self.failure() }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard named == 0 else { throw Self.failure() }
        port = UInt16(bigEndian: address.sin_port)
        descriptor = fd
        owned = true
    }

    deinit { _ = Darwin.close(descriptor) }

    func exchange(
        status: String, type: String = "text/plain", body: String = "", retryAfterTLSProbe: Bool = false
    ) async -> Result<String, any Error> {
        let response = Data(("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\n"
                             + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)").utf8)
        // The proxy accept must not block the Swift executor while Foundation fetches the PAC.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { try self.serve(response, retryAfterTLSProbe: retryAfterTLSProbe) })
            }
        }
    }

    private func serve(_ response: Data, retryAfterTLSProbe: Bool) throws -> String {
        let deadline = DispatchTime.now() + .seconds(8)
        var emptyConnections = 0
        var tlsClientHellos = 0
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { break }
            let remaining = deadline.uptimeNanoseconds - now
            let milliseconds = Int32((remaining + 999_999) / 1_000_000)
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&event, 1, milliseconds)
            if ready == 0 { break }
            if ready < 0, errno == EINTR { continue }
            guard ready == 1 else { throw Self.failure() }
            do {
                if let request = try serveConnection(response) { return request }
                // A peer that closes before sending any HTTP bytes is not the PAC GET or CONNECT.
                emptyConnections += 1
            } catch ReadError.tlsClientHello where retryAfterTLSProbe {
                // The cleartext PAC server has closed the TLS peer. Keep accepting until
                // an actual HTTP GET arrives, without serving the script over that peer.
                tlsClientHellos += 1
            }
        }
        throw ReadError.noRequest(emptyConnections: emptyConnections, tlsClientHellos: tlsClientHellos)
    }

    private func serveConnection(_ response: Data) throws -> String? {
        let peer = Darwin.accept(descriptor, nil, nil)
        guard peer >= 0 else { throw Self.failure() }
        defer { _ = Darwin.close(peer) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var enable: Int32 = 1
        guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &enable, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw Self.failure() }

        guard let request = try readHeaders(peer: peer) else { return nil }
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

    private func readHeaders(peer: Int32) throws -> String? {
        let terminator = Data("\r\n\r\n".utf8)
        var buffer = [UInt8](repeating: 0, count: 1_024)
        var request = Data()
        while request.range(of: terminator) == nil {
            guard request.count < 4_096 else { throw ReadError.oversizedHeaders }
            let count = Darwin.recv(peer, &buffer, buffer.count, 0)
            let error = count < 0 ? errno : 0
            if count < 0, error == EINTR { continue }
            if request.isEmpty, count == 0 || error == ECONNRESET { return nil }
            guard count > 0 else { throw ReadError.incompleteHeaders(bytes: request.count, errno: error) }
            request.append(contentsOf: buffer.prefix(count))
            // TLS handshake record (0x16, legacy version 0x03xx), then ClientHello (0x01).
            // A TLS peer waits for a server handshake, not an HTTP header terminator.
            if request.count >= 6, request[0] == 0x16, request[1] == 0x03, request[5] == 0x01 {
                throw ReadError.tlsClientHello
            }
        }
        guard let headers = String(bytes: request, encoding: .utf8) else { throw ReadError.invalidUTF8 }
        return headers
    }

    private static func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
