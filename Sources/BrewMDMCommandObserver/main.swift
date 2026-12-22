import BrewMDMBuild
import BrewMDMProtocol
import BrewMDMReportingTransport
import Darwin
import Foundation

/// Package-owned, unprivileged endpoint for the PATH launcher.
///
@main
struct BrewMDMCommandObserver {
    private static let socketPath = BrewCommandObservationV1.socketPath

    static func main() {
        _ = BrewMDMAgentBuild.variant.productIdentifierPrefix
        // Opening the socket comes first: no argv is read or retained if the
        // handoff is unavailable. The launcher backgrounds this whole process,
        // so every failure here remains outside native brew's exec path.
        guard let descriptor = openSocket() else { return }
        defer { close(descriptor) }
        let arguments = readNULDelimitedStandardInput()
        guard let command = arguments.first else { return }
        let subcommand = BrewMDMBrewSubcommand(rawValue: command) ?? .other
        let shape = argumentShape(Array(arguments.dropFirst()))
        let bytes: [UInt8] = [1, UInt8(BrewMDMBrewSubcommand.allCases.firstIndex(of: subcommand)!), UInt8(BrewMDMBrewArgumentShape.allCases.firstIndex(of: shape)!)]
        _ = bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, bytes.count, 0) }
    }

    private static func readNULDelimitedStandardInput() -> [String] {
        // A failed read reports nothing, unlike an empty one.
        guard let data = try? FileHandle.standardInput.readToEnd() ?? Data() else { return [] }
        return Array(data).split(separator: 0, omittingEmptySubsequences: false).map { String(bytes: $0, encoding: .utf8) ?? "" }
    }

    private static func argumentShape(_ arguments: [String]) -> BrewMDMBrewArgumentShape {
        guard !arguments.isEmpty else { return .none }
        let flags = arguments.filter { $0.hasPrefix("-") }.count
        let values = arguments.count - flags
        switch (flags, values) {
        case (_, 0): return .flagsOnly
        case (0, 1): return .singlePackage
        case (0, _): return .multiplePackages
        default: return .mixed
        }
    }

    private static func openSocket() -> Int32? {
        let descriptor = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { close(descriptor); return nil }
        withUnsafeMutablePointer(to: &address.sun_path.0) { firstByte in
            firstByte.withMemoryRebound(to: CChar.self, capacity: path.count) { destination in
                _ = socketPath.withCString { strncpy(destination, $0, path.count) }
            }
        }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + path.count)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, length) }
        }
        guard connected == 0 else { close(descriptor); return nil }
        return descriptor
    }
}
