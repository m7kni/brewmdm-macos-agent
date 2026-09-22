import Testing
@testable import BrewMDMMacOSProcess

@Test("root execution is rejected")
func rootExecutionIsRejected() {
    #expect(throws: MacOSHomebrewProcessError.unsupportedPlatform) {
        try MacOSHostSupport.validate(
            effectiveUserID: 0,
            architecture: "arm64",
            operatingSystemMajor: 26
        )
    }
}

@Test("non-arm64 execution is rejected")
func nonArm64ExecutionIsRejected() {
    #expect(throws: MacOSHomebrewProcessError.unsupportedPlatform) {
        try MacOSHostSupport.validate(
            effectiveUserID: 501,
            architecture: "x86_64",
            operatingSystemMajor: 26
        )
    }
}

@Test(arguments: [25, 26])
func unverifiedOperatingSystemIsRejected(_ majorVersion: Int) {
    #expect(throws: MacOSHomebrewProcessError.unsupportedPlatform) {
        try MacOSHostSupport.validate(
            effectiveUserID: 501,
            architecture: "arm64",
            operatingSystemMajor: majorVersion
        )
    }
}

@Test(arguments: [27, 28, 99])
func supportedOperatingSystemIsAccepted(_ majorVersion: Int) throws {
    try MacOSHostSupport.validate(
        effectiveUserID: 501,
        architecture: "arm64",
        operatingSystemMajor: majorVersion
    )
}
