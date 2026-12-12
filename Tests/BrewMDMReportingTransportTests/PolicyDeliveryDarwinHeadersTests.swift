import Darwin
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Darwin policy delivery field")
struct PolicyDeliveryDarwinHeadersTests {
  @Test func darwinPreservesObservablePolicyDeliveryMultiplicity() async throws {
    let name = "BrewMDM-Policy-Delivery-ID"
    let lower = "brewmdm-policy-delivery-id"
    // UUID syntax only; do not impose the version nibble of the issuer.
    let first = "a0000000-0000-1000-8000-000000000001"
    let second = "b0000000-0000-4000-8000-000000000002"
    let present = try await observe(rawLines: ["\(lower): \t\(first)\t "])
    #expect(present.values == [first])
    let expected = try #require(PolicyDeliveryID(wireValue: first))
    #expect(present.metadata == .valid(expected))
    #expect(try await observe(rawLines: []).metadata == .absent)

    let duplicates = [
      ["\(name): \(first)", "\(name): \(first)"],
      ["\(name): \(first)", "\(name): \(second)"],
      ["\(name): \(first)", "\(lower): \(first)"],
      ["\(lower): \(first)", "\(name): \(second)"],
      ["\(name): \(first)", "\(name):"],
      ["\(name):", "\(name): \(first)"],
      ["\(name): \(first), \(first)"],
    ]
    for (index, lines) in duplicates.enumerated() {
      let observed = try await observe(rawLines: lines)
      // Stop landing if Darwin collapses multiplicity to one usable value or
      // to absence. This assertion is independent of our parser's verdict.
      #expect(observed.values.count > 1 || observed.values.first?.contains(",") == true,
              "Darwin erased repeated HTTP field lines in fixture case \(index)")
      #expect(observed.metadata == .invalid)
    }

    for value in ["", first.uppercased(), "00000000-0000-0000-0000-000000000000", "\"\(first)\"",
                  "\(first) extra", "%61\(first.dropFirst())"] {
      #expect(try await observe(rawLines: ["\(name): \(value)"]).metadata == .invalid)
    }
    let trailer = try await observe(rawLines: ["Trailer: \(name)"], trailer: "\(name): \(first)")
    #expect(trailer.metadata == .absent)
  }

  private struct Observation {
    let values: [String]
    let metadata: PolicyDeliveryMetadata
  }

  private func observe(rawLines: [String], trailer: String? = nil) async throws -> Observation {
    let response = ["HTTP/1.1 200 OK", "Content-Type: application/json", "Cache-Control: no-store", "Connection: close"]
      + (trailer == nil ? ["Content-Length: 2"] : ["Transfer-Encoding: chunked"]) + rawLines
    var wire = response.joined(separator: "\r\n") + "\r\n\r\n"
    if let trailer {
      wire += "2\r\n{}\r\n0\r\n\(trailer)\r\n\r\n"
    } else {
      wire += "{}"
    }

    let socket = try FixtureHTTPListener()
    let server = Task.detached { [wire] in try socket.serve(Data(wire.utf8)) }
    let configuration = URLSessionAgentHTTPTransport.makeConfiguration(
      requestTimeoutInterval: 5, resourceTimeoutInterval: 8
    )
    configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "ProxyAutoConfigEnable": 0, "SOCKSEnable": 0]
    let session = URLSession(configuration: configuration, delegate: AgentHTTPRedirectDenyingDelegate(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    do {
      let url = try #require(URL(string: "http://127.0.0.1:\(socket.port)/agent/v1/policy/effective"))
      let (bytes, rawResponse) = try await session.bytes(for: URLRequest(url: url))
      let headers = try #require(rawResponse as? HTTPURLResponse)
      #expect(headers.statusCode == 200)
      let observation = Observation(
        values: headers.allHeaderFields.compactMap { key, value in
          guard (key as? String)?.caseInsensitiveCompare("BrewMDM-Policy-Delivery-ID") == .orderedSame else { return nil }
          return value as? String
        }, metadata: .readInitialHeaders(headers)
      )
      var body = Data()
      for try await byte in bytes { body.append(byte) }
      #expect(body == Data("{}".utf8))
      try await server.value
      return observation
    } catch {
      session.invalidateAndCancel()
      _ = try? await server.value
      throw error
    }
  }
}

/// One bounded raw TCP exchange. A high-level server API could merge the very
/// lines the fixture must put on the wire. The production HTTPS gate is untouched.
private final class FixtureHTTPListener: Sendable {
  let port: UInt16
  private let listener: Int32

  init() throws {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard descriptor >= 0 else { throw Self.failure() }
    var owned = false
    defer { if !owned { _ = Darwin.close(descriptor) } }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, size) }
    }
    guard bound == 0, Darwin.listen(descriptor, 1) == 0 else { throw Self.failure() }
    let named = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) }
    }
    guard named == 0 else { throw Self.failure() }
    port = UInt16(bigEndian: address.sin_port)
    listener = descriptor
    owned = true
  }

  deinit { _ = Darwin.close(listener) }

  func serve(_ wire: Data) throws {
    var event = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    guard Darwin.poll(&event, 1, 5_000) == 1 else { throw URLError(.timedOut) }
    let peer = Darwin.accept(listener, nil, nil)
    guard peer >= 0 else { throw Self.failure() }
    defer { _ = Darwin.close(peer) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    var enable: Int32 = 1
    guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &enable, socklen_t(MemoryLayout<Int32>.size)) == 0,
      setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
      setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    else { throw Self.failure() }

    var request = Data()
    var buffer = [UInt8](repeating: 0, count: 1_024)
    let terminator = Data("\r\n\r\n".utf8)
    while request.range(of: terminator) == nil {
      guard request.count < 4_096 else { throw URLError(.badServerResponse) }
      let bytes = Darwin.recv(peer, &buffer, buffer.count, 0)
      guard bytes > 0 else { throw URLError(.badServerResponse) }
      request.append(contentsOf: buffer.prefix(bytes))
    }
    try wire.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        let count = Darwin.send(peer, raw.baseAddress?.advanced(by: offset), raw.count - offset, 0)
        guard count > 0 else { throw Self.failure() }
        offset += count
      }
    }
  }

  private static func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
