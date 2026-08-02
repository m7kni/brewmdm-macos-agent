import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("stdout capture rejects the first byte beyond its bound")
func stdoutCaptureRejectsOverflow() throws {
    var capture = BoundedOutputCapture(limit: 4, stream: .stdout)

    try capture.append(Data([0, 1]))
    try capture.append(Data([2, 3]))

    #expect(capture.data == Data([0, 1, 2, 3]))
    #expect(throws: MacOSHomebrewProcessError.stdoutLimitExceeded) {
        try capture.append(Data([4]))
    }
    #expect(capture.data == Data([0, 1, 2, 3]))
}

@Test("stderr capture uses the fixed non-leaking overflow error")
func stderrCaptureRejectsOverflow() {
    var capture = BoundedOutputCapture(limit: 0, stream: .stderr)

    #expect(throws: MacOSHomebrewProcessError.stderrLimitExceeded) {
        try capture.append(Data([0]))
    }
}
