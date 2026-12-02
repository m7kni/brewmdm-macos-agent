import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@testable import BrewMDMMacOSProcess

/// Real curl, the generated configuration and no network: a Unix socket
/// listener stands where the denied proxy points and records which
/// destinations curl routes there. In production nothing listens there.
@Suite("Homebrew mirror boundary curl routing", .serialized)
struct HomebrewMirrorCurlBoundaryTests {
    private static let curl = "/usr/bin/curl"

    @Test("Homebrew's public API fallback is routed only to the denied proxy")
    func publicAPIFallbackReachesOnlyTheDeniedProxy() throws {
        let scope = try ScopeDirectory()
        defer { scope.remove() }
        let boundary = try MirrorBoundaryFixture.boundary()
        let configuration = try scope.writeConfiguration(for: boundary)
        let probe = try DeniedProxyProbe(path: boundary.deniedEgressSocketPath(scopeDirectory: scope.path))
        defer { probe.close() }
        let destination = probe.recordFirstDestination(timeoutMilliseconds: 10_000)

        // The exact URL Homebrew retries after a failed mirror request
        // (HOMEBREW_API_DEFAULT_DOMAIN + "/" + endpoint).
        let status = try Self.runCurl(configuration, "https://formulae.brew.sh/api/formula.jws.json")

        #expect(status != 0)
        #expect(destination.wait() == "formulae.brew.sh:443")
    }

    @Test("a redirect away from the mirror and plain HTTP never leave the boundary")
    func otherPublicHostsAndPlainHTTPAreDenied() throws {
        let scope = try ScopeDirectory()
        defer { scope.remove() }
        let boundary = try MirrorBoundaryFixture.boundary()
        let configuration = try scope.writeConfiguration(for: boundary)
        let probe = try DeniedProxyProbe(path: boundary.deniedEgressSocketPath(scopeDirectory: scope.path))
        defer { probe.close() }
        let destination = probe.recordFirstDestination(timeoutMilliseconds: 10_000)

        // A cross-origin destination, as a redirect from the mirror would be.
        let status = try Self.runCurl(configuration, "https://ghcr.io/v2/homebrew/core/wget/manifests/1")
        #expect(status != 0)
        #expect(destination.wait() == "ghcr.io:443")
        // curl's own refusal of a disabled protocol is exit 1.
        #expect(try Self.runCurl(configuration, "http://10.20.30.40/homebrew/v2") == 1)
    }

    @Test("the mirror hosts connect directly, never through the denied proxy")
    func mirrorHostsConnectDirectly() throws {
        let scope = try ScopeDirectory()
        defer { scope.remove() }
        // An address on this machine with nothing listening, so the direct
        // connection fails fast and offline.
        let boundary = try MirrorBoundaryFixture.boundary(
            apiBaseURL: "https://127.0.0.1:9/homebrew/api",
            artifactBaseURL: "https://127.0.0.1:9/homebrew/v2"
        )
        let configuration = try scope.writeConfiguration(for: boundary)
        let probe = try DeniedProxyProbe(path: boundary.deniedEgressSocketPath(scopeDirectory: scope.path))
        defer { probe.close() }
        let destination = probe.recordFirstDestination(timeoutMilliseconds: 2_000)

        let status = try Self.runCurl(configuration, "https://127.0.0.1:9/homebrew/api/formula.jws.json")

        #expect(status != 0)
        #expect(destination.wait() == nil)
    }

    @Test("proxy variables never widen the boundary", arguments: [
        ["https_proxy": "http://127.0.0.1:9"], ["all_proxy": "socks5h://127.0.0.1:9"],
        ["HTTPS_PROXY": "http://127.0.0.1:9"], ["ALL_PROXY": "socks5h://127.0.0.1:9"],
        // Alone, this would let curl reach every destination directly.
        ["no_proxy": "*"], ["NO_PROXY": "*"],
    ])
    func proxyVariablesNeverWidenTheBoundary(_ proxyEnvironment: [String: String]) throws {
        let scope = try ScopeDirectory()
        defer { scope.remove() }
        let boundary = try MirrorBoundaryFixture.boundary()
        let configuration = try scope.writeConfiguration(for: boundary)
        let probe = try DeniedProxyProbe(path: boundary.deniedEgressSocketPath(scopeDirectory: scope.path))
        defer { probe.close() }
        let destination = probe.recordFirstDestination(timeoutMilliseconds: 10_000)

        let status = try Self.runCurl(
            configuration, "https://formulae.brew.sh/api/formula.jws.json", environment: proxyEnvironment
        )

        #expect(status != 0)
        #expect(destination.wait() == "formulae.brew.sh:443")
    }

    @Test("the mirror hosts connect directly even when a proxy variable names a proxy", arguments: [
        "https_proxy", "all_proxy", "HTTPS_PROXY", "ALL_PROXY",
    ])
    func mirrorHostsIgnoreProxyVariables(_ name: String) throws {
        let scope = try ScopeDirectory()
        defer { scope.remove() }
        let boundary = try MirrorBoundaryFixture.boundary(
            apiBaseURL: "https://127.0.0.1:9/homebrew/api",
            artifactBaseURL: "https://127.0.0.1:9/homebrew/v2"
        )
        let configuration = try scope.writeConfiguration(for: boundary)
        let socket = boundary.deniedEgressSocketPath(scopeDirectory: scope.path)
        let probe = try DeniedProxyProbe(path: socket)
        defer { probe.close() }
        let destination = probe.recordFirstDestination(timeoutMilliseconds: 2_000)

        let status = try Self.runCurl(
            configuration, "https://127.0.0.1:9/homebrew/api/formula.jws.json",
            environment: [name: "socks5h://localhost" + socket]
        )

        #expect(status != 0)
        #expect(destination.wait() == nil)
    }

    private static func runCurl(
        _ configuration: String, _ url: String, environment: [String: String]? = nil
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: curl)
        if let environment { process.environment = environment }
        // Homebrew's own leading arguments for an absolute HOMEBREW_CURLRC.
        process.arguments = ["--disable", "--config", configuration, "--silent", "--max-time", "15", "--output", "/dev/null", url]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// A short private directory: a Unix socket path must fit sockaddr_un.
private struct ScopeDirectory {
    let path: String

    init() throws {
        path = "/tmp/bmdm-" + String(UUID().uuidString.prefix(8)).lowercased()
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
    }

    func writeConfiguration(for boundary: HomebrewMirrorNetworkBoundary) throws -> String {
        let configuration = try #require(boundary.curlConfiguration(scopeDirectory: path))
        let file = path + "/curlrc"
        try configuration.write(to: URL(fileURLWithPath: file))
        return file
    }

    func remove() { try? FileManager.default.removeItem(atPath: path) }
}

/// Accepts one connection on a Unix socket, answers the SOCKS5 greeting and
/// records the destination of the CONNECT request, then drops it.
private final class DeniedProxyProbe: @unchecked Sendable {
    struct SocketFailure: Error {}

    final class Destination: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private var value: String?
        func finish(_ destination: String?) {
            value = destination
            done.signal()
        }
        func wait() -> String? {
            done.wait()
            return value
        }
    }

    private let listener: Int32
    private let path: String

    init(path: String) throws {
        self.path = path
        #if canImport(Darwin)
        let stream = SOCK_STREAM
        #else
        let stream = Int32(SOCK_STREAM.rawValue)
        #endif
        listener = socket(AF_UNIX, stream, 0)
        guard listener >= 0 else { throw SocketFailure() }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw SocketFailure() }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 4) == 0 else {
            _ = Glue.close(listener)
            throw SocketFailure()
        }
    }

    func recordFirstDestination(timeoutMilliseconds: Int32) -> Destination {
        let destination = Destination()
        let listener = listener
        DispatchQueue.global().async {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, timeoutMilliseconds) == 1 else { return destination.finish(nil) }
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return destination.finish(nil) }
            defer { _ = Glue.close(connection) }
            // Greeting: version 5, method count, methods. Choose "no auth".
            guard let greeting = Self.read(connection, 2), greeting[0] == 5,
                  Self.read(connection, Int(greeting[1])) != nil,
                  Glue.write(connection, [5, 0])
            else { return destination.finish("unparsed") }
            // CONNECT: version, command, reserved, address type 3 (name).
            guard let head = Self.read(connection, 5), head[0] == 5, head[1] == 1, head[3] == 3,
                  let name = Self.read(connection, Int(head[4])),
                  let port = Self.read(connection, 2),
                  let host = String(bytes: name, encoding: .utf8)
            else { return destination.finish("unparsed") }
            destination.finish(host + ":" + String(Int(port[0]) << 8 | Int(port[1])))
        }
        return destination
    }

    func close() {
        _ = Glue.close(listener)
        _ = unlink(path)
    }

    private static func read(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let received = bytes.withUnsafeMutableBytes {
                Glue.read(descriptor, $0.baseAddress!.advanced(by: offset), count - offset)
            }
            guard received > 0 else { return nil }
            offset += received
        }
        return bytes
    }
}

private enum Glue {
    static func close(_ descriptor: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(descriptor)
        #else
        Glibc.close(descriptor)
        #endif
    }

    static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.read(descriptor, buffer, count)
        #else
        Glibc.read(descriptor, buffer, count)
        #endif
    }

    static func write(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            #if canImport(Darwin)
            Darwin.write(descriptor, raw.baseAddress!, raw.count) == raw.count
            #else
            Glibc.write(descriptor, raw.baseAddress!, raw.count) == raw.count
            #endif
        }
    }
}
