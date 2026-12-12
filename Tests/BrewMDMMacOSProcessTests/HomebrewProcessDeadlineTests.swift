import Testing
@testable import BrewMDMMacOSProcess

@Test("version deadline expires exactly after fifteen seconds")
func versionDeadlineExpiresAtFixedTimeout() throws {
    let deadline = try HomebrewProcessDeadline(
        startNanoseconds: 100,
        timeout: .seconds(15)
    )

    #expect(!deadline.hasExpired(nowNanoseconds: 15_000_000_099))
    #expect(deadline.hasExpired(nowNanoseconds: 15_000_000_100))
}

@Test("inventory deadline expires exactly after one hundred twenty seconds")
func inventoryDeadlineExpiresAtFixedTimeout() throws {
    let deadline = try HomebrewProcessDeadline(
        startNanoseconds: 7,
        timeout: .seconds(120)
    )

    #expect(!deadline.hasExpired(nowNanoseconds: 120_000_000_006))
    #expect(deadline.hasExpired(nowNanoseconds: 120_000_000_007))
}

@Test("a timeout below one second counts its milliseconds")
func deadlineCountsSubSecondTimeout() throws {
    let deadline = try HomebrewProcessDeadline(
        startNanoseconds: 100,
        timeout: .milliseconds(1500)
    )

    #expect(!deadline.hasExpired(nowNanoseconds: 1_500_000_099))
    #expect(deadline.hasExpired(nowNanoseconds: 1_500_000_100))
}

@Test("a negative timeout is refused")
func deadlineRefusesNegativeTimeout() {
    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        try HomebrewProcessDeadline(startNanoseconds: 100, timeout: .milliseconds(-1))
    }
}
