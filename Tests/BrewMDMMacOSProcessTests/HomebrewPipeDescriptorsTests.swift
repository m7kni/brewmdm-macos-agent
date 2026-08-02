import Darwin
import Foundation
import Testing
import XCTest
@testable import BrewMDMMacOSProcess

@Test(
    "all closed standard-IO combinations normalize every pipe endpoint above stderr",
    .serialized,
    arguments: Array(0...7)
)
func closedStandardIOPipeEndpointsAreNormalized(_ closedMask: Int) throws {
    let result = try ClosedStandardIOHelperProcess.run(closedMask: closedMask)

    #expect(result == "OK")
}

final class ClosedStandardIOPipeHelperTests: XCTestCase {
    func testPipeEndpointsAreNormalized() async throws {
        guard let maskText = ProcessInfo.processInfo.environment["BREWMDM_CLOSED_STDIO_MASK"],
              let closedMask = Int(maskText),
              let resultDescriptorText = ProcessInfo.processInfo.environment["BREWMDM_RESULT_FD"],
              let resultDescriptor = Int32(resultDescriptorText)
        else {
            throw XCTSkip("isolated helper only")
        }

        for descriptor in Int32(0)...Int32(2)
        where closedMask & (1 << Int(descriptor)) != 0 {
            _ = close(descriptor)
        }

        var descriptors = try HomebrewPipeDescriptors.open()
        defer { descriptors.closeAll() }
        let allDescriptors = [
            descriptors.stdoutRead,
            descriptors.stdoutWrite,
            descriptors.stderrRead,
            descriptors.stderrWrite,
        ]
        let normalized = allDescriptors.allSatisfy { $0 >= 3 }
        descriptors.closeAll()
        let executor = POSIXHomebrewProcessExecutor(
            spawner: FixtureHomebrewSpawner(mode: .simultaneousPipes)
        )
        let stdout = try await executor.execute(
            specification: HomebrewProcessSpecification(command: .inventory),
            environment: [:]
        )
        let result = normalized && stdout.count == 32 * 1024 ? "OK" : "FAIL"
        _ = result.withCString {
            write(resultDescriptor, $0, result.utf8.count)
        }
    }
}

private enum ClosedStandardIOHelperProcess {
    static func run(closedMask: Int) throws -> String {
        var resultPipe: [Int32] = [0, 0]
        guard pipe(&resultPipe) == 0 else { throw HelperError.setupFailed }
        defer {
            if resultPipe[0] >= 0 { close(resultPipe[0]) }
            if resultPipe[1] >= 0 { close(resultPipe[1]) }
        }

        let resultDescriptor: Int32 = 9
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw HelperError.setupFailed
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addclose(&actions, resultPipe[0]) == 0,
              posix_spawn_file_actions_adddup2(&actions, resultPipe[1], resultDescriptor) == 0,
              posix_spawn_file_actions_addclose(&actions, resultPipe[1]) == 0
        else {
            throw HelperError.setupFailed
        }

        let bundlePath = Bundle(for: ClosedStandardIOPipeHelperTests.self).bundlePath
        let arguments = [
            "/usr/bin/xcrun",
            "xctest",
            "-XCTest",
            "BrewMDMMacOSProcessTests.ClosedStandardIOPipeHelperTests/testPipeEndpointsAreNormalized",
            bundlePath,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["BREWMDM_CLOSED_STDIO_MASK"] = String(closedMask)
        environment["BREWMDM_RESULT_FD"] = String(resultDescriptor)
        let environmentStrings = environment.map { "\($0.key)=\($0.value)" }

        var processIdentifier: pid_t = 0
        let spawnResult = withMutableCStringArray(arguments) { argumentPointers in
            withMutableCStringArray(environmentStrings) { environmentPointers in
                posix_spawn(
                    &processIdentifier,
                    "/usr/bin/xcrun",
                    &actions,
                    nil,
                    argumentPointers,
                    environmentPointers
                )
            }
        }
        guard spawnResult == 0 else { throw HelperError.setupFailed }
        close(resultPipe[1])
        resultPipe[1] = -1

        var bytes = [UInt8](repeating: 0, count: 16)
        let byteCount = bytes.withUnsafeMutableBytes {
            read(resultPipe[0], $0.baseAddress, $0.count)
        }
        var status: Int32 = 0
        var waitResult: pid_t
        repeat {
            waitResult = waitpid(processIdentifier, &status, 0)
        } while waitResult < 0 && errno == EINTR
        guard waitResult == processIdentifier,
              status & 0x7f == 0,
              ((status >> 8) & 0xff) == 0,
              byteCount > 0
        else {
            throw HelperError.helperFailed
        }
        return String(decoding: bytes.prefix(byteCount), as: UTF8.self)
    }

    private static func withMutableCStringArray<Result>(
        _ strings: [String],
        body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
    ) -> Result {
        let pointers = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        var terminated = pointers + [nil]
        return terminated.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }

    private enum HelperError: Error {
        case setupFailed
        case helperFailed
    }
}
