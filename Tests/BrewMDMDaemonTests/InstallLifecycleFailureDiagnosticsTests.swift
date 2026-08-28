import BrewMDMHomebrewOwnership
import XCTest

@testable import BrewMDMDaemon

// BMA-0056 burned several waves on a one-line failure log that named a stage and
// nothing else. On macos26 an install reported
// `command=install stage=service-account-removal`, which reads as an account-system
// fault. It was not: line 1562 of the lifecycle is the ROLLBACK for a failed
// Homebrew ownership migration, and the throwing rollback then destroyed the
// originating error outright, because `throw operationError` sat after the
// `try` that threw.
//
// These pin the two properties that make the next failure diagnosable from one
// log line: the error is recorded, and a failing rollback never replaces the
// failure it was rolling back.

final class InstallLifecycleFailureDiagnosticsTests: XCTestCase {
    private enum StubError: Error { case somethingSpecific }
    private enum StubRollbackError: Error { case removalRefused }

    func testFailureMessageRecordsTheErrorAlongsideTheStage() {
        let message = BrewMDMInstallLifecycleFailureLog.message(
            command: .install,
            stage: .serviceAccountRemoval,
            error: HomebrewOwnershipMigrationError.applyFailed
        )

        XCTAssertTrue(message.contains("command=install"), message)
        XCTAssertTrue(message.contains("stage=service-account-removal"), message)
        // Without this the reader cannot tell an account fault from an ownership
        // fault whose rollback happens to run in the account system.
        XCTAssertTrue(message.contains("error-type=HomebrewOwnershipMigrationError"), message)
        XCTAssertTrue(message.contains("error=applyFailed"), message)
    }

    func testFailureMessageOmitsErrorFieldsWhenNoErrorIsSupplied() {
        let message = BrewMDMInstallLifecycleFailureLog.message(
            command: .uninstall,
            stage: .admission
        )

        XCTAssertEqual(
            message,
            "event=install-lifecycle-failed command=uninstall stage=admission"
        )
    }

    func testFailureMessageReportsBothTheOriginatingAndRollbackErrors() {
        let message = BrewMDMInstallLifecycleFailureLog.message(
            command: .install,
            stage: .serviceAccountRemoval,
            error: HomebrewOwnershipMigrationError.applyFailed,
            rollbackError: StubRollbackError.removalRefused
        )

        // The originating failure stays the headline.
        XCTAssertTrue(message.contains("error=applyFailed"), message)
        // The rollback is reported as well, never instead.
        XCTAssertTrue(message.contains("rollback-error=removalRefused"), message)
        XCTAssertTrue(message.contains("rollback-error-type=StubRollbackError"), message)
    }

    // The wrapper must keep the originating error as its description, so a
    // reader is pointed at the real cause rather than at the rollback.
    func testRollbackFailureDescribesTheOriginatingError() {
        let failure = BrewMDMInstallRollbackFailure(
            originatingError: StubError.somethingSpecific,
            rollbackError: StubRollbackError.removalRefused
        )

        XCTAssertEqual(String(describing: failure), "somethingSpecific")
        XCTAssertTrue(failure.rollbackError is StubRollbackError)
    }

    // A payload-free enum and a POSIX errno are the only error shapes on this
    // path, so recording the error cannot leak caller data into a public log.
    func testRecordedErrorCarriesNoAssociatedValues() {
        let message = BrewMDMInstallLifecycleFailureLog.message(
            command: .install,
            stage: .homebrewOwnershipMigration,
            error: BrewMDMInstallLifecycleError.recordedPrefixIdentityMismatch
        )

        XCTAssertTrue(message.contains("error=recordedPrefixIdentityMismatch"), message)
        XCTAssertFalse(message.contains("("), message)
    }
}
