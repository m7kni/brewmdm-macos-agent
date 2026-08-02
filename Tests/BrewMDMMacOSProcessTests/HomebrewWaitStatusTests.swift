import Darwin
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("zero exit returns captured stdout")
func zeroExitReturnsStdout() throws {
    let stdout = Data("ok".utf8)

    #expect(try HomebrewWaitStatus.result(stdout: stdout, status: 0) == stdout)
}

@Test("non-zero exit returns a fixed error")
func nonZeroExitReturnsFixedError() {
    #expect(throws: MacOSHomebrewProcessError.exitedNonZero) {
        try HomebrewWaitStatus.result(stdout: Data("secret".utf8), status: 3 << 8)
    }
}

@Test("signal exit returns a fixed error")
func signalExitReturnsFixedError() {
    #expect(throws: MacOSHomebrewProcessError.terminatedBySignal) {
        try HomebrewWaitStatus.result(stdout: Data("secret".utf8), status: SIGTERM)
    }
}
