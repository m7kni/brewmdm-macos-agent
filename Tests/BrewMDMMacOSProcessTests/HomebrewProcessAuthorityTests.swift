import Testing
@testable import BrewMDMMacOSProcess

@Test("inventory invocation has fixed executable arguments bounds and timeout")
func inventoryInvocationIsFixed() {
    let specification = HomebrewProcessSpecification(command: .inventory)

    #expect(HomebrewProcessSpecification.executablePath == "/opt/homebrew/bin/brew")
    #expect(specification.arguments == ["info", "--json=v2", "--installed"])
    #expect(specification.stdoutLimit == 64 * 1024 * 1024)
    #expect(specification.stderrLimit == 64 * 1024)
    #expect(specification.timeout == .seconds(120))
}

@Test("formula metadata invocation is formula-only and reuses inventory bounds")
func formulaMetadataInvocationIsBounded() {
    let inventory = HomebrewProcessSpecification(command: .inventory)
    let specification = HomebrewProcessSpecification(
        command: .formulaMetadata(["homebrew/core/hello"])
    )

    #expect(HomebrewProcessSpecification.executablePath == "/opt/homebrew/bin/brew")
    #expect(
        specification.arguments
            == ["info", "--json=v2", "--formula", "homebrew/core/hello"]
    )
    #expect(specification.stdoutLimit == inventory.stdoutLimit)
    #expect(specification.stderrLimit == inventory.stderrLimit)
    #expect(specification.timeout == inventory.timeout)
}

@Test("version invocation has fixed executable arguments bounds and timeout")
func versionInvocationIsFixed() {
    let specification = HomebrewProcessSpecification(command: .version)

    #expect(HomebrewProcessSpecification.executablePath == "/opt/homebrew/bin/brew")
    #expect(specification.arguments == ["--version"])
    #expect(specification.stdoutLimit == 64 * 1024)
    #expect(specification.stderrLimit == 64 * 1024)
    #expect(specification.timeout == .seconds(15))
}

@Test("outdated invocation is a fixed native Homebrew registration")
func outdatedInvocationIsFixed() {
    let inventory = HomebrewProcessSpecification(command: .inventory)
    let specification = HomebrewProcessSpecification(command: .outdated)

    #expect(HomebrewProcessSpecification.executablePath == "/opt/homebrew/bin/brew")
    #expect(specification.arguments == ["outdated", "--json=v2"])
    #expect(specification.stdoutLimit == inventory.stdoutLimit)
    #expect(specification.stderrLimit == inventory.stderrLimit)
    #expect(specification.timeout == inventory.timeout)
}

@Test("greedy outdated invocation is a second fixed native Homebrew registration")
func greedyOutdatedInvocationIsFixed() {
    let inventory = HomebrewProcessSpecification(command: .inventory)
    let specification = HomebrewProcessSpecification(greedyOutdated: ())

    #expect(HomebrewProcessSpecification.executablePath == "/opt/homebrew/bin/brew")
    #expect(specification.arguments == ["outdated", "--json=v2", "--greedy"])
    #expect(specification.stdoutLimit == inventory.stdoutLimit)
    #expect(specification.stderrLimit == inventory.stderrLimit)
    #expect(specification.timeout == inventory.timeout)
}

@Test("process environment contains only fixed and account-local values")
func processEnvironmentIsSanitized() {
    let environment = HomebrewProcessEnvironment.make(
        accountName: "agent-user",
        homeDirectory: "/Users/agent-user",
        temporaryDirectory: "/private/tmp/agent-user/"
    )

    #expect(environment == [
        "HOME": "/Users/agent-user",
        "HOMEBREW_NO_ANALYTICS": "1",
        "HOMEBREW_NO_ASK": "1",
        "HOMEBREW_NO_AUTO_UPDATE": "1",
        "HOMEBREW_NO_ENV_HINTS": "1",
        "HOMEBREW_NO_INSTALL_CLEANUP": "1",
        "LANG": "en_US.UTF-8",
        "LC_ALL": "en_US.UTF-8",
        "LOGNAME": "agent-user",
        "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "TMPDIR": "/private/tmp/agent-user/",
        "USER": "agent-user",
    ])
}
