import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

/// The operation network boundary at the process runner, the one place every
/// package brew child is built (owner decision P6).
@Suite("Homebrew mirror boundary at the process runner")
struct HomebrewMirrorBoundaryRunnerTests {
    @Test("production runners read the daemon's durable mirror assignment state")
    func productionRunnerUsesTheStoredBoundary() {
        #expect(MacOSHomebrewProcessRunner().networkBoundary is StoredHomebrewNetworkBoundary)
    }

    @Test("inventory, metadata, outdated, dependency and prediction runs all carry the mirror boundary")
    func everyReadRunCarriesTheBoundary() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let boundary = try #require(HomebrewMirrorNetworkBoundary(assignment: raw))
        let executor = BoundaryRecordingExecutor()
        let runner = root.runner(executor: executor, store: MirrorBoundaryMemoryStore(assignment: raw))

        _ = try await runner.run(.inventory)
        _ = try await runner.run(.formulaMetadata(["homebrew/core/wget"]))
        _ = try await runner.run(.outdated)
        _ = try await runner.collectGreedyOutdated()
        _ = try await runner.dependencies(for: "homebrew/core/wget", observation: .installed)
        _ = try await runner.dependencies(forEach: ["homebrew/core/git", "homebrew/core/wget"], observation: .declared)
        _ = try await runner.dependencies(forEach: ["homebrew/core/git", "homebrew/core/wget"], observation: .installed)
        // Prediction and launch-time re-prediction are the same fixed query.
        _ = try? await MacOSHomebrewDependencyPlanPredictor(runner: runner).predict(
            operation: .install, target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        )

        let scope = root.path + "/" + boundary.scope
        let environments = await executor.environments
        #expect(await executor.arguments.count == 8)
        #expect(environments.count == 8)
        let options = ["deps", "--for-each", "--direct", "--full-name", "--formula"]
        let names = ["homebrew/core/git", "homebrew/core/wget"]
        #expect(await executor.arguments.contains(options + names))
        #expect(await executor.arguments.contains(options + ["--installed"] + names))
        for environment in environments {
            #expect(environment["HOMEBREW_API_DOMAIN"] == MirrorBoundaryFixture.apiBaseURL)
            #expect(environment["HOMEBREW_ARTIFACT_DOMAIN"] == MirrorBoundaryFixture.artifactBaseURL)
            #expect(environment["HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK"] == "1")
            #expect(environment["HOMEBREW_CACHE"] == scope + "/cache")
            #expect(environment["HOMEBREW_CURLRC"] == scope + "/curlrc")
            #expect(environment["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: scope + "/curlrc"))
            == boundary.curlConfiguration(scopeDirectory: scope))
        var status = stat()
        let scopeStatus = lstat(scope, &status)
        #expect(scopeStatus == 0)
        #expect(status.st_mode & 0o777 == 0o700)
        let socketStatus = lstat(boundary.deniedEgressSocketPath(scopeDirectory: scope), &status)
        #expect(socketStatus != 0)
    }

    @Test("a grouped dependency run with no name or an invalid name launches nothing", arguments: [
        [], ["homebrew/core/wget", "--eval-all"], ["homebrew/core/wget", "wget"],
    ])
    func groupedDependencyRunValidatesEveryName(formulae: [String]) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let executor = BoundaryRecordingExecutor()
        let runner = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(assignment: try MirrorBoundaryFixture.assignment())
        )

        await #expect(throws: HomebrewMutationProcessError.invalidTarget) {
            _ = try await runner.dependencies(forEach: formulae, observation: .installed)
        }
        #expect(await executor.arguments.isEmpty)
    }

    @Test("without a retained assignment the runner adds nothing")
    func publicDefaultAddsNothing() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let executor = BoundaryRecordingExecutor()
        _ = try await root.runner(executor: executor, store: MirrorBoundaryMemoryStore()).run(.inventory)
        let environment = try #require(await executor.environments.first)
        #expect(environment["HOMEBREW_API_DOMAIN"] == nil)
        #expect(environment["HOMEBREW_CURLRC"] == nil)
        #expect(environment["HOMEBREW_CACHE"]?.hasSuffix("/Library/Caches/Homebrew") == true)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("public Homebrew uses enabled static system proxies unless brew.env configures its own")
    func publicDefaultUsesSystemProxyOnlyAsFallback() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let spawner = EnvironmentRecordingSpawner()
        let runner = root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: MirrorBoundaryMemoryStore(),
            readSystemProxies: Self.staticProxySettings
        )
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let packages = MacOSHomebrewFixedOperationExecutor(runner: runner)

        _ = try await runner.run(.inventory)
        let defaulted = try #require(spawner.environments.last)
        #expect(defaulted["http_proxy"] == "http://proxy.example:3128")
        #expect(defaulted["https_proxy"] == "http://[2001:db8::1]:8080")
        #expect(defaulted["all_proxy"] == nil)

        let unconfigured = await packages.executeCapturing(operation: .install, target: target)
        #expect(unconfigured.succeeded)
        #expect(spawner.environments.last?["https_proxy"] == "http://[2001:db8::1]:8080")

        // An empty assignment is explicit as well. Homebrew loads this after spawn.
        try root.write("  no_proxy=\n", to: root.locations.systemFile)
        _ = try await runner.run(.inventory)
        let fileManaged = try #require(spawner.environments.last)
        #expect(fileManaged["http_proxy"] == nil)
        #expect(fileManaged["https_proxy"] == nil)
    }

    @Test("verified V3 binds all four keys in public inventory, read-only and package launches")
    func verifiedPublicProxyReachesEligibleChildren() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let configuration = try await root.verifiedProxyConfiguration()
        let spawner = EnvironmentRecordingSpawner()
        let runner = root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: MirrorBoundaryMemoryStore(),
            readSystemProxies: Self.staticProxySettings, configuration: configuration
        )
        _ = try await runner.run(.inventory)
        let command = try HomebrewReadOnlyCommand(offer: unverifiedCommandOffer(subcommand: "config", target: nil))
        let readOnly = MacOSHomebrewReadOnlyCommandExecutor(runner: runner, homeDirectory: root.home)
        #expect(await readOnly.executeCapturing(command).exitStatus == 0)
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let packages = MacOSHomebrewFixedOperationExecutor(runner: runner)
        #expect(await packages.executeCapturing(operation: .install, target: target).succeeded)
        #expect(spawner.environments.count == 3)
        for environment in spawner.environments {
            #expect(environment["https_proxy"] == "https://[2fff::1]:443")
            #expect(environment["http_proxy"] == "http://[2fff::1]:8080")
            #expect(environment["all_proxy"] == "socks5h://[2fff::1]:1080")
            #expect(environment["no_proxy"] == "2fff::2")
        }
    }

    @Test("a partial public proxy block suppresses all defaults and a brew.env assignment refuses launch", arguments: [
        (#"{"no_proxy":""}"#, nil as String?, "" as String?),
        (#"{"http_proxy":"http://[2fff::1]:8080"}"#, "http://[2fff::1]:8080", nil),
    ])
    func managedPublicProxyIsWholeBlock(proxy: String, expectedHTTP: String?, expectedBypass: String?) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let configuration = try await root.verifiedProxyConfiguration(PublicProxyConfigurationFixture.bytes(proxy: proxy))
        let executor = BoundaryRecordingExecutor()
        let runner = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(), readSystemProxies: Self.staticProxySettings,
            configuration: configuration
        )
        _ = try await runner.run(.inventory)
        let managed = try #require(await executor.environments.last)
        #expect(managed["http_proxy"] == expectedHTTP)
        #expect(managed["https_proxy"] == nil)
        #expect(managed["all_proxy"] == nil)
        #expect(managed["no_proxy"] == expectedBypass)

        try root.write("https_proxy=http://shadow.example:3128\n", to: root.locations.systemFile)
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
        #expect(await executor.environments.count == 1)

        // A later document without a proxy block keeps the original file priority.
        let legacy = BrewConfigurationV1(
            hashRevision: BrewConfigurationV1Constants.hashRevision, revision: 13,
            issuedAt: "2026-12-15T00:00:00Z", settings: []
        )
        try configuration.apply(HomebrewConfigurationCodec.encode(legacy))
        _ = try await runner.run(.inventory)
        let fileWins = try #require(await executor.environments.last)
        #expect(HomebrewSystemProxy.names.isDisjoint(with: fileWins.keys))
    }

    @Test("a file that starts shadowing managed proxy during spawn setup prevents launch")
    func managedProxyRechecksFilesAtSpawn() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let configuration = try await root.verifiedProxyConfiguration()
        let spawner = EnvironmentRecordingSpawner {
            do { try root.write("no_proxy=shadow.example\n", to: root.locations.systemFile) }
            catch { Issue.record("could not set up the file-shadow fixture") }
        }
        let runner = root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: MirrorBoundaryMemoryStore(),
            configuration: configuration
        )
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
        #expect(spawner.environments.isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.locations.systemFile))
    }

    @Test("verified V3 never changes direct mirror or unavailable launch behaviour")
    func managedPublicProxyDoesNotLeavePublicBoundary() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let configuration = try await root.verifiedProxyConfiguration()
        let executor = BoundaryRecordingExecutor()
        let mirror = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(assignment: try MirrorBoundaryFixture.assignment()),
            readSystemProxies: Self.staticProxySettings, configuration: configuration
        )
        _ = try await mirror.run(.inventory)
        let environment = try #require(await executor.environments.last)
        #expect(environment["HOMEBREW_CURLRC"] != nil)
        #expect(HomebrewSystemProxy.names.isDisjoint(with: environment.keys))

        let unknown = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(unreadable: true), configuration: configuration
        )
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await unknown.run(.inventory) }
        #expect(await executor.environments.count == 1)
    }

    @Test("the install child receives static proxy defaults unless brew.env exports a proxy", arguments: [
        "", "HTTPS_PROXY=http://ignored.example:3128\n", "https_proxy=http://configured.example:3128\n",
    ])
    func installChildReceivesStaticProxyEnvironment(brewEnv: String) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        if !brewEnv.isEmpty { try root.write(brewEnv, to: root.locations.systemFile) }
        // Homebrew's file loader exports lower-case proxy names only. The
        // child should get neither default when Homebrew will load a proxy.
        let staticDefault = !brewEnv.hasPrefix("https_proxy=")
        let expectedHTTP = staticDefault ? "http://proxy.example:3128" : "unset"
        let expectedHTTPS = staticDefault ? "http://[2001:db8::1]:8080" : "unset"
        let brew = root.path + "-brewenv/brew"
        // No downloads, host proxy reads or environment dumps. The fixture
        // exits unsuccessfully if the install process did not get the proxy.
        try root.write("""
            #!/bin/sh
            test "$1" = install &&
              test "${http_proxy-unset}" = '\(expectedHTTP)' &&
              test "${https_proxy-unset}" = '\(expectedHTTPS)' &&
              test -z "${all_proxy+x}"
            """ + "\n", to: brew)
        try #require(chmod(brew, 0o700) == 0)
        let runner = root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: brew)),
            store: MirrorBoundaryMemoryStore(), readSystemProxies: Self.staticProxySettings
        )
        let result = await MacOSHomebrewFixedOperationExecutor(runner: runner).executeCapturing(
            operation: .install, target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        )
        #expect(result.succeeded)
    }

    @Test("a read-only launch adds defaults only when the user proxy file can be ruled out")
    func readOnlyProxyDefaultRespectsUserFile() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let spawner = EnvironmentRecordingSpawner()
        let executor = MacOSHomebrewReadOnlyCommandExecutor(
            runner: root.runner(
                executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: MirrorBoundaryMemoryStore(),
                readSystemProxies: Self.staticProxySettings
            ),
            homeDirectory: root.home
        )
        let command = try HomebrewReadOnlyCommand(offer: unverifiedCommandOffer(subcommand: "config", target: nil))
        let unconfigured = await executor.executeCapturing(command)
        #expect(unconfigured.exitStatus == 0)
        #expect(spawner.environments.last?["https_proxy"] == "http://[2001:db8::1]:8080")

        try root.write("no_proxy=direct.example\n", to: root.userFile)
        let explicit = await executor.executeCapturing(command)
        #expect(explicit.exitStatus == 0)
        #expect(spawner.environments.last?["http_proxy"] == nil)
        #expect(spawner.environments.last?["https_proxy"] == nil)

        try root.write("# no proxy here\n", to: root.userFile)
        let redirectedHome = root.home + "/config"
        try root.write("no_proxy=direct.example\n", to: redirectedHome + "/homebrew/brew.env")
        try root.write("HOMEBREW_XDG_CONFIG_HOME=\(redirectedHome)\n", to: root.locations.prefixFile)
        let redirected = await executor.executeCapturing(command)
        #expect(redirected.exitStatus == 0)
        #expect(spawner.environments.last?["http_proxy"] == nil)
        #expect(spawner.environments.last?["https_proxy"] == nil)
    }

    @Test("no system proxy changes the mirror environment")
    func mirrorNeverUsesSystemProxy() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let executor = BoundaryRecordingExecutor()
        let raw = try MirrorBoundaryFixture.assignment()
        let runner = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(assignment: raw),
            readSystemProxies: Self.staticProxySettings
        )
        _ = try await runner.run(.inventory)
        let environment = try #require(await executor.environments.last)
        #expect(environment["HOMEBREW_CURLRC"] != nil)
        #expect(environment["http_proxy"] == nil)
        #expect(environment["https_proxy"] == nil)
    }

    @Test("unsupported or unsafe system proxy settings are not given to Homebrew", arguments: [
        "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable", "SOCKSEnable", "ExcludeSimpleHostnames",
        "ExceptionsList", "HTTPProxy", "HTTPPort", "HTTPSProxy",
    ])
    func unsupportedSystemProxySettings(_ key: String) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let executor = BoundaryRecordingExecutor()
        let runner = root.runner(executor: executor, store: MirrorBoundaryMemoryStore(), readSystemProxies: {
            var settings = Self.staticProxySettings()
            switch key {
            // One entry curl cannot express spoils the whole bypass list.
            case "ExceptionsList": settings[key] = ["*.local", "proxy.example:8080"]
            case "HTTPProxy": settings[key] = "http://synthetic@proxy.example"
            case "HTTPPort": settings[key] = 65_536
            // A zone suffix would need percent-encoding in the proxy URL.
            case "HTTPSProxy": settings[key] = "fe80::1%en0"
            default: settings[key] = 1
            }
            return settings
        })
        _ = try await runner.run(.inventory)
        let environment = try #require(await executor.environments.last)
        #expect(environment["http_proxy"] == nil)
        #expect(environment["https_proxy"] == nil)
        #expect(environment["no_proxy"] == nil)
    }

    @Test("an enabled static proxy does not apply to the other destination scheme", arguments: [true, false])
    func staticProxyAppliesOnlyToItsScheme(httpEnabled: Bool) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let executor = BoundaryRecordingExecutor()
        let runner = root.runner(executor: executor, store: MirrorBoundaryMemoryStore(), readSystemProxies: {
            var settings = Self.staticProxySettings()
            settings[httpEnabled ? "HTTPSEnable" : "HTTPEnable"] = 0
            return settings
        })
        _ = try await runner.run(.inventory)
        let environment = try #require(await executor.environments.last)
        #expect(environment["http_proxy"] == (httpEnabled ? "http://proxy.example:3128" : nil))
        #expect(environment["https_proxy"] == (httpEnabled ? nil : "http://[2001:db8::1]:8080"))
        #expect(environment["all_proxy"] == nil)
    }

    @Test("the stock macOS bypass list reaches public Homebrew as no_proxy beside the static proxies")
    func stockBypassListBecomesNoProxy() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let executor = BoundaryRecordingExecutor()
        // System Settings and networksetup keep these two entries whether or
        // not a proxy is switched on.
        let runner = root.runner(executor: executor, store: MirrorBoundaryMemoryStore(), readSystemProxies: {
            var settings = Self.staticProxySettings()
            settings["ExceptionsList"] = ["*.local", "169.254/16"]
            return settings
        })
        _ = try await runner.run(.inventory)
        let environment = try #require(await executor.environments.last)
        #expect(environment["http_proxy"] == "http://proxy.example:3128")
        #expect(environment["https_proxy"] == "http://[2001:db8::1]:8080")
        #expect(environment["no_proxy"] == "local,169.254.0.0/16")
        #expect(environment["all_proxy"] == nil)
    }

    @Test("macOS bypass entries become the curl no_proxy entries that match the same hosts", arguments: [
        (["*.example.com", ".corp.example", "host.example.", "Host-1.Example"],
         "example.com,corp.example,host.example,Host-1.Example"),
        (["10/8", "172.16/12", "192.168.1.0/24", "192.0.2.7", "fd00::/8", "[2001:db8::2]", "2001:db8::3"],
         "10.0.0.0/8,172.16.0.0/12,192.168.1.0/24,192.0.2.7,fd00::/8,2001:db8::2,2001:db8::3"),
        (["  *.local ", "", "local", ".local"], "local"),
    ])
    func bypassEntriesTranslate(exceptions: [String], noProxy: String) {
        var settings = Self.staticProxySettings()
        settings["ExceptionsList"] = exceptions
        let environment = HomebrewSystemProxy.environment(settings: settings)
        #expect(environment["https_proxy"] == "http://[2001:db8::1]:8080")
        #expect(environment["no_proxy"] == noProxy)
    }

    @Test("a bypass entry curl cannot express keeps both defaults off", arguments: [
        "*", "*example.com", "example.*", "10.1", "10.0.0.0/33", "300.1/8", "fd00::/129", "10/+8",
        "fe80::1%en0", "host.example:8080", "<local>", "under_score.example", "1.2.3.4.5",
    ])
    func untranslatableBypassEntry(_ entry: String) {
        var settings = Self.staticProxySettings()
        settings["ExceptionsList"] = ["*.local", entry]
        #expect(HomebrewSystemProxy.environment(settings: settings).isEmpty)
    }

    @Test("a bypass list without an enabled proxy adds nothing")
    func bypassListAloneAddsNothing() {
        let settings: [String: Any] = ["HTTPEnable": 0, "HTTPSEnable": 0, "ExceptionsList": ["*.local", "169.254/16"]]
        #expect(HomebrewSystemProxy.environment(settings: settings).isEmpty)
    }

    private static func staticProxySettings() -> [String: Any] {
        [
            "HTTPEnable": 1, "HTTPProxy": "proxy.example", "HTTPPort": 3128,
            "HTTPSEnable": 1, "HTTPSProxy": "2001:db8::1", "HTTPSPort": 8080,
        ]
    }

    @Test("an unusable boundary spawns no brew child")
    func unavailableBoundarySpawnsNothing() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        for store in [
            MirrorBoundaryMemoryStore(unreadable: true),
            MirrorBoundaryMemoryStore(assignment: Data("retained-assignment".utf8)),
        ] {
            let executor = BoundaryRecordingExecutor()
            let runner = root.runner(executor: executor, store: store, readSystemProxies: Self.staticProxySettings)
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
            await #expect(throws: (any Error).self) {
                try await MacOSHomebrewDependencyPlanPredictor(runner: runner).predict(
                    operation: .install,
                    target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
                )
            }
            #expect(await executor.arguments.isEmpty)
        }
    }

    @Test("a brew.env that would replace the boundary spawns no brew child, whichever file holds it")
    func brewEnvironmentThatLeavesTheBoundaryRefusesEveryRun() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let store = MirrorGrantFixtureStore()
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let grant = try await verifiedInstall(assignment: raw, target: target, store: store)
        let (system, prefix) = (root.locations.systemFile, root.locations.prefixFile)
        for (path, text) in [
            // Homebrew would load this curl configuration after the boundary's.
            (system, "HOMEBREW_CURLRC=/dev/null\n"),
            (prefix, "HOMEBREW_NO_AUTO_UPDATE=\n"),
            (system, "HOMEBREW_NO_INSTALL_FROM_API=1\n"),
        ] {
            try root.write(text, to: path)
            let executor = BoundaryRecordingExecutor()
            let refusals = RecordingBrewEnvironmentRefusals()
            let runner = root.runner(executor: executor, store: store, refusals: refusals)
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.collectGreedyOutdated() }
            await #expect(throws: (any Error).self) {
                try await MacOSHomebrewDependencyPlanPredictor(runner: runner).predict(operation: .install, target: target)
            }
            let launched = await MacOSHomebrewFixedOperationExecutor(runner: runner).executeCapturing(
                operation: .install, target: target, caskUpgradePolicy: nil,
                secretContext: try HomebrewEndpointSecretContext.empty.addingMirrorAdmission(grant)
            )
            #expect(!launched.succeeded)
            #expect(await executor.arguments.isEmpty)
            // Every refused run is reported, by file and reason only.
            #expect(refusals.refusals.count == 4)
            #expect(refusals.refusals.allSatisfy {
                $0 == .init(file: path == system ? .system : .prefix, reason: .unpermittedLine)
            })
            try FileManager.default.removeItem(atPath: path)
        }
    }

    @Test("a /usr/local/bin/brew link into the agent's Homebrew spawns no brew child")
    func usrLocalPrefixSwitchRefusesEveryRun() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let store = MirrorBoundaryMemoryStore(assignment: raw)
        let executor = BoundaryRecordingExecutor()
        let refusals = RecordingBrewEnvironmentRefusals()
        let runner = root.runner(executor: executor, store: store, refusals: refusals)
        try root.write("#!/bin/bash\n", to: root.locations.prefix + "/bin/brew")
        _ = try await runner.run(.inventory)
        #expect(await executor.arguments.count == 1)

        // bin/brew would load usr-local/etc/homebrew/brew.env from here on.
        let link = root.locations.usrLocalBrew
        try FileManager.default.createDirectory(
            atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: root.locations.prefix + "/bin/brew"
        )
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
        #expect(await executor.arguments.count == 1)
        #expect(refusals.refusals == [.init(file: .usrLocalBrew, reason: .prefixSwitch)])
    }

    @Test("a harmless brew.env runs, and without a mirror the files are not read")
    func harmlessOrIrrelevantBrewEnvironmentRuns() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        // The last line repeats the baseline's own value.
        try root.write(
            "# managed elsewhere\nHOMEBREW_AUTO_UPDATE_SECS=300\nHOMEBREW_NO_ASK=1\n", to: root.locations.systemFile
        )
        let allowed = BoundaryRecordingExecutor()
        _ = try await root.runner(executor: allowed, store: MirrorBoundaryMemoryStore(assignment: raw)).run(.inventory)
        #expect(await allowed.arguments.count == 1)

        try root.write("HOMEBREW_CURLRC=/dev/null\n", to: root.locations.prefixFile)
        let publicRun = BoundaryRecordingExecutor()
        _ = try await root.runner(executor: publicRun, store: MirrorBoundaryMemoryStore()).run(.inventory)
        #expect(await publicRun.arguments.count == 1)
    }

    @Test("a listener at the denied proxy path, or a shared boundary directory, refuses the run")
    func compromisedBoundaryDirectoryRefuses() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let boundary = try #require(HomebrewMirrorNetworkBoundary(assignment: raw))
        let executor = BoundaryRecordingExecutor()
        let runner = root.runner(executor: executor, store: MirrorBoundaryMemoryStore(assignment: raw))
        _ = try await runner.run(.inventory)

        let socket = boundary.deniedEgressSocketPath(scopeDirectory: root.path + "/" + boundary.scope)
        #expect(FileManager.default.createFile(atPath: socket, contents: Data()))
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
        #expect(unlink(socket) == 0)

        #expect(chmod(root.path, 0o770) == 0)
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.run(.inventory) }
        #expect(await executor.arguments.count == 1)
    }

    @Test("a launch runs under the boundary and refuses an admission for any other mirror")
    func launchRunsUnderTheBoundaryAndRefusesAnotherMirror() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let boundary = try #require(HomebrewMirrorNetworkBoundary(assignment: raw))
        let store = MirrorGrantFixtureStore()
        let spawner = EnvironmentRecordingSpawner()
        let runner = root.runner(executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: store)
        let executor = MacOSHomebrewFixedOperationExecutor(runner: runner)
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let grant = try await verifiedInstall(assignment: raw, target: target, store: store)

        // The stored boundary by itself cannot authorise an install.
        let bare = await executor.executeCapturing(operation: .install, target: target)
        #expect(!bare.succeeded)
        #expect(spawner.environments.isEmpty)

        let admitted = try HomebrewEndpointSecretContext.empty.addingMirrorAdmission(grant)
        let launched = await executor.executeCapturing(
            operation: .install, target: target, caskUpgradePolicy: nil, secretContext: admitted
        )
        #expect(launched.succeeded)
        let environment = try #require(spawner.environments.first)
        #expect(environment["HOMEBREW_CURLRC"] == root.path + "/" + boundary.scope + "/curlrc")
        #expect(environment["HOMEBREW_CACHE"] == root.path + "/" + boundary.scope + "/cache")

        let wrongTarget = await executor.executeCapturing(
            operation: .install, target: .init(kind: .formula, identity: "homebrew/core/curl"), secretContext: admitted
        )
        #expect(wrongTarget.mirrorRefusal == .refused)

        let other = try MirrorBoundaryFixture.assignment(apiBaseURL: "https://other.internal.example/homebrew/api")
        let superseded = try MirrorBoundaryFixture.assignment(revision: 41)
        for mismatched in [other, superseded] {
            let mismatchedGrant = try await verifiedInstall(assignment: mismatched, target: target, store: MirrorGrantFixtureStore())
            let context = try HomebrewEndpointSecretContext.empty.addingMirrorAdmission(mismatchedGrant)
            let refused = await executor.executeCapturing(
                operation: .install, target: target, caskUpgradePolicy: nil, secretContext: context
            )
            #expect(!refused.succeeded)
        }

        // Admitted under a mirror the device no longer retains: refused too.
        let unassigned = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: MirrorBoundaryMemoryStore()
        ))
        let orphaned = await unassigned.executeCapturing(
            operation: .install, target: target, caskUpgradePolicy: nil, secretContext: admitted
        )
        #expect(!orphaned.succeeded)
        #expect(spawner.environments.count == 1)
    }

    @Test("expiry or assignment replacement after spawn setup leaves no launch")
    func mirrorGrantMustStillVerifyAtSpawn() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let newer = try MirrorBoundaryFixture.assignment(revision: 43)
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        for expire in [true, false] {
            let store = MirrorGrantFixtureStore()
            let clock = MirrorGrantFixtureClock()
            let grant = try await verifiedInstall(assignment: raw, target: target, store: store, clock: clock)
            let spawner = EnvironmentRecordingSpawner(beforeSpawnSetupCompletes: {
                if expire {
                    clock.set(MirrorGrantFixture.expiresAt)
                } else {
                    store.save(HomebrewMirrorAssignmentRecord(assignment: newer))
                }
            })
            let executor = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
                executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: store
            ))
            let refused = await executor.executeCapturing(
                operation: .install, target: target,
                secretContext: try HomebrewEndpointSecretContext.empty.addingMirrorAdmission(grant)
            )
            #expect(refused.mirrorRefusal == .refused)
            #expect(spawner.environments.isEmpty)
            if expire {
                #expect(clock.now().timeIntervalSince1970 == Double(MirrorGrantFixture.expiresAt))
            } else {
                #expect(store.load()?.assignment == newer)
            }
        }
    }

    @Test("the bottle metadata read runs brew info under the offered boundary and refuses any other")
    func formulaMetadataReadRunsOnlyUnderTheOfferedBoundary() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let boundary = try #require(HomebrewMirrorNetworkBoundary(assignment: raw))
        let executor = BoundaryRecordingExecutor()
        let reader = MacOSHomebrewMirrorFormulaMetadataReader(
            runner: root.runner(executor: executor, store: MirrorBoundaryMemoryStore(assignment: raw))
        )
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")

        _ = try await reader.formulaMetadata(for: target, under: boundary)
        #expect(await executor.arguments == [["info", "--json=v2", "--formula", "homebrew/core/wget"]])
        let environment = try #require(await executor.environments.first)
        #expect(environment["HOMEBREW_API_DOMAIN"] == MirrorBoundaryFixture.apiBaseURL)
        #expect(environment["HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK"] == "1")
        // The same assignment-scoped cache the install reads, which Homebrew
        // does not refresh while HOMEBREW_NO_AUTO_UPDATE is set.
        #expect(environment["HOMEBREW_CACHE"] == root.path + "/" + boundary.scope + "/cache")
        #expect(environment["HOMEBREW_NO_AUTO_UPDATE"] == "1")

        for other in [
            try MirrorBoundaryFixture.boundary(apiBaseURL: "https://other.internal.example/homebrew/api"),
            try MirrorBoundaryFixture.boundary(revision: 41),
        ] {
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
                _ = try await reader.formulaMetadata(for: target, under: other)
            }
        }
        let unassigned = MacOSHomebrewMirrorFormulaMetadataReader(
            runner: root.runner(executor: executor, store: MirrorBoundaryMemoryStore())
        )
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            _ = try await unassigned.formulaMetadata(for: target, under: boundary)
        }
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            _ = try await reader.formulaMetadata(
                for: HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox"), under: boundary
            )
        }
        #expect(await executor.arguments.count == 1)
    }

    @Test("a formula capture cannot use a retained mirror without a matching admission")
    func formulaCaptureWithoutMirrorAdmissionSpawnsNothing() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let spawner = EnvironmentRecordingSpawner()
        let runner = root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner),
            store: MirrorBoundaryMemoryStore(assignment: try MirrorBoundaryFixture.assignment())
        )
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let result = await MacOSHomebrewFixedOperationExecutor(runner: runner).executeCapturing(operation: .install, target: target)
        #expect(result.mirrorRefusal == .unavailable)
        #expect(!result.succeeded)
        #expect(spawner.environments.isEmpty)

        let publicRunner = root.runner(executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: MirrorBoundaryMemoryStore())
        let unmirrored = await MacOSHomebrewFixedOperationExecutor(runner: publicRunner).executeCapturing(operation: .install, target: target)
        #expect(unmirrored.succeeded)
        #expect(spawner.environments.count == 1)
        #expect(spawner.environments.first?["HOMEBREW_ARTIFACT_DOMAIN"] == nil)
    }

    @Test("a plain formula mutation cannot inherit a mirror without admission", arguments: [
        HomebrewPolicyOperationV1.install, .upgrade,
    ])
    func plainFormulaMutationWithoutMirrorAdmissionSpawnsNothing(_ operation: HomebrewPolicyOperationV1) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let spawner = EnvironmentRecordingSpawner()
        let processExecutor = POSIXHomebrewProcessExecutor(spawner: spawner)
        let unassigned = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
            executor: processExecutor, store: MirrorBoundaryMemoryStore()
        ))
        let assigned = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
            executor: processExecutor, store: MirrorBoundaryMemoryStore(assignment: try MirrorBoundaryFixture.assignment())
        ))
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")

        try await unassigned.execute(operation: operation, target: target)
        try #require(spawner.environments.count == 1)
        #expect(spawner.environments.first?["HOMEBREW_ARTIFACT_DOMAIN"] == nil)

        // A retained assignment can appear after the caller's earlier check.
        // The plain process path has no remote admission to pass down.
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            try await assigned.execute(operation: operation, target: target)
        }
        #expect(spawner.environments.count == 1)

        try await assigned.execute(operation: .uninstall, target: target)
        #expect(spawner.environments.count == 2)
        #expect(spawner.environments.last?["HOMEBREW_ARTIFACT_DOMAIN"] == MirrorBoundaryFixture.artifactBaseURL)

        let lateAssignment = try MirrorBoundaryFixture.assignment()
        let store = MirrorGrantFixtureStore()
        let lateSpawner = EnvironmentRecordingSpawner(beforeSpawnSetupCompletes: {
            store.save(HomebrewMirrorAssignmentRecord(assignment: lateAssignment))
        })
        let late = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: lateSpawner), store: store
        ))
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            try await late.execute(operation: operation, target: target)
        }
        #expect(store.load()?.assignment == lateAssignment)
        #expect(lateSpawner.environments.isEmpty)
    }

    @Test("a launch whose secret binding names another Homebrew setting never spawns under a mirror")
    func wideningSecretBindingNeverSpawns() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let store = MirrorGrantFixtureStore()
        let spawner = EnvironmentRecordingSpawner()
        let executor = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner), store: store
        ))
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let grant = try await verifiedInstall(assignment: raw, target: target, store: store)

        // Homebrew 7.0.17: either name makes brew clone homebrew/core over Git.
        for name in ["HOMEBREW_NO_INSTALL_FROM_API", "HOMEBREW_CORE_GIT_REMOTE"] {
            let secrets = try MirrorSecretFixture.context(binding: name).addingMirrorAdmission(grant)
            let refused = await executor.executeCapturing(
                operation: .install, target: target, caskUpgradePolicy: nil, secretContext: secrets
            )
            #expect(!refused.succeeded)
        }
        #expect(spawner.environments.isEmpty)

        // A Homebrew credential is permitted and reaches the child.
        let credential = try MirrorSecretFixture.context(binding: "HOMEBREW_GITHUB_API_TOKEN")
            .addingMirrorAdmission(grant)
        let launched = await executor.executeCapturing(
            operation: .install, target: target, caskUpgradePolicy: nil, secretContext: credential
        )
        #expect(launched.succeeded)
        #expect(spawner.environments.first?["HOMEBREW_GITHUB_API_TOKEN"] == MirrorSecretFixture.value)
    }

    @Test("a proxy secret cannot replace system, managed or mirror routing at launch", arguments: [
        "http_proxy", "https_proxy", "all_proxy", "no_proxy", "ftp_proxy", "HTTPS_PROXY",
    ])
    func proxySecretBindingRefusesTheChild(_ name: String) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let secrets = try MirrorSecretFixture.context(binding: name)
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let spawner = EnvironmentRecordingSpawner()
        let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
        let unmanaged = DarwinHomebrewConfigurationStore(testDirectory: root.home + "/unmanaged")
        let system = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(), readSystemProxies: Self.staticProxySettings,
            configuration: unmanaged
        )
        let configuration = try await root.verifiedProxyConfiguration()
        let managed = root.runner(
            executor: executor, store: MirrorBoundaryMemoryStore(), configuration: configuration
        )
        for runner in [system, managed] {
            let result = await MacOSHomebrewFixedOperationExecutor(runner: runner).executeCapturing(
                operation: .install, target: target, caskUpgradePolicy: nil, secretContext: secrets
            )
            #expect(!result.succeeded)
            #expect(spawner.environments.isEmpty)
        }

        let store = MirrorGrantFixtureStore()
        let raw = try MirrorBoundaryFixture.assignment()
        let grant = try await verifiedInstall(assignment: raw, target: target, store: store)
        let mirror = MacOSHomebrewFixedOperationExecutor(runner: root.runner(
            executor: executor, store: store, configuration: unmanaged
        ))
        let refused = await mirror.executeCapturing(
            operation: .install, target: target, caskUpgradePolicy: nil,
            secretContext: try secrets.addingMirrorAdmission(grant)
        )
        #expect(!refused.succeeded)
        #expect(spawner.environments.isEmpty)

        let admitted = await mirror.executeCapturing(
            operation: .install, target: target, caskUpgradePolicy: nil,
            secretContext: try HomebrewEndpointSecretContext.empty.addingMirrorAdmission(grant)
        )
        #expect(admitted.succeeded)
        let boundary = try #require(HomebrewMirrorNetworkBoundary(assignment: raw))
        #expect(spawner.environments.last?["HOMEBREW_CURLRC"] == root.path + "/" + boundary.scope + "/curlrc")
    }

    @Test("a read-only remote command runs under the boundary")
    func readOnlyCommandRunsUnderTheBoundary() async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let raw = try MirrorBoundaryFixture.assignment()
        let boundary = try #require(HomebrewMirrorNetworkBoundary(assignment: raw))
        let spawner = EnvironmentRecordingSpawner()
        let refusals = RecordingBrewEnvironmentRefusals()
        let executor = MacOSHomebrewReadOnlyCommandExecutor(
            runner: root.runner(
                executor: POSIXHomebrewProcessExecutor(spawner: spawner),
                store: MirrorBoundaryMemoryStore(assignment: raw),
                refusals: refusals
            ),
            homeDirectory: root.home
        )
        let command = try HomebrewReadOnlyCommand(offer: unverifiedCommandOffer(subcommand: "config", target: nil))

        // The user file bin/brew loads for a read-only run is under its home.
        try root.write("HOMEBREW_CURLRC=/dev/null\n", to: root.userFile)
        let refused = await executor.executeCapturing(command)
        #expect(refused.exitStatus == nil)
        #expect(spawner.environments.isEmpty)
        #expect(refusals.refusals == [.init(file: .userHome, reason: .unpermittedLine)])

        try root.write("HOMEBREW_NO_ANALYTICS=1\n", to: root.userFile)
        let execution = await executor.executeCapturing(command)

        #expect(execution.exitStatus == 0)
        let environment = try #require(spawner.environments.first)
        #expect(environment["HOME"] == root.home)
        #expect(environment["HOMEBREW_API_DOMAIN"] == boundary.apiBaseURL)
        #expect(environment["HOMEBREW_CURLRC"] == root.path + "/" + boundary.scope + "/curlrc")
    }
}

extension HomebrewMirrorBoundaryRunnerTests {
    enum ForwardedProxyCase: CaseIterable, Equatable, Sendable {
        case allKeys, bypassOnly, lateFile, lateMirror, lateUnknown
    }

    @Test("forwarded update projects verified V3 and refuses a late boundary change", arguments: ForwardedProxyCase.allCases)
    func forwardedUpdateUsesVerifiedPublicProxy(scenario: ForwardedProxyCase) async throws {
        let root = try BoundaryRoot()
        defer { root.remove() }
        let bytes = scenario == .bypassOnly
            ? PublicProxyConfigurationFixture.bytes(proxy: #"{"no_proxy":""}"#)
            : PublicProxyConfigurationFixture.bytes()
        let configuration = try await root.verifiedProxyConfiguration(bytes)
        let mirrorStore = MirrorGrantFixtureStore()
        let assignment = try MirrorBoundaryFixture.assignment()
        let invalidAssignment = Data("unreadable-assignment".utf8)
        let spawner = EnvironmentRecordingSpawner {
            switch scenario {
            case .allKeys, .bypassOnly: break
            case .lateFile:
                do { try root.write("http_proxy=http://shadow.example:3128\n", to: root.locations.systemFile) }
                catch { Issue.record("could not create the late proxy file") }
            case .lateMirror: mirrorStore.save(HomebrewMirrorAssignmentRecord(assignment: assignment))
            case .lateUnknown: mirrorStore.save(HomebrewMirrorAssignmentRecord(assignment: invalidAssignment))
            }
        }
        let runner = MacOSHomebrewProcessRunner(
            executor: POSIXHomebrewProcessExecutor(spawner: spawner),
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: root.home + "/package-homes") },
            networkBoundary: StoredHomebrewNetworkBoundary(store: mirrorStore),
            tapManagedConfiguration: configuration, launchConfigurationStore: configuration,
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root.home) },
            readSystemProxies: Self.staticProxySettings,
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: root.locations, reporter: RecordingBrewEnvironmentRefusals()
            )
        )
        let deny = try #require(HomebrewLocalUpdateDenyProjection(
            prohibitedFormulae: ["homebrew/core/fixture-tool"], prohibitedCasks: ["homebrew/cask/fixture-app"]
        ))
        switch scenario {
        case .allKeys, .bypassOnly:
            try await runner.runLocalUpdate(deny: deny)
            try #require(spawner.environments.count == 1)
            let environment = try #require(spawner.environments.first)
            let expected = scenario == .bypassOnly ? ["no_proxy": ""] : [
                "http_proxy": "http://[2fff::1]:8080", "https_proxy": "https://[2fff::1]:443",
                "all_proxy": "socks5h://[2fff::1]:1080", "no_proxy": "2fff::2",
            ]
            let proxyNames: Set<String> = ["http_proxy", "https_proxy", "all_proxy", "no_proxy", "ftp_proxy"]
            #expect(environment.filter { proxyNames.contains($0.key.lowercased()) } == expected)
            #expect(environment["HOMEBREW_FORBIDDEN_FORMULAE"] == "fixture-tool")
            #expect(environment["HOMEBREW_FORBIDDEN_CASKS"] == "fixture-app")
            #expect(environment["HOMEBREW_NO_SUDO"] == "1")
            try root.write("no_proxy=shadow.example\n", to: root.locations.systemFile)
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.runLocalUpdate(deny: deny) }
            #expect(spawner.environments.count == 1)
        case .lateFile, .lateMirror, .lateUnknown:
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) { try await runner.runLocalUpdate(deny: deny) }
            #expect(spawner.environments.isEmpty)
            if scenario == .lateFile {
                #expect(FileManager.default.fileExists(atPath: root.locations.systemFile))
            } else {
                #expect(mirrorStore.load()?.assignment == (scenario == .lateMirror ? assignment : invalidAssignment))
            }
        }
    }
}

private func verifiedInstall(
    assignment: Data, target: HomebrewPackageReferenceV1, store: MirrorGrantFixtureStore,
    clock: MirrorGrantFixtureClock = MirrorGrantFixtureClock()
) async throws -> HomebrewVerifiedMirrorAdmission {
    try await MirrorGrantFixture.verified(
        assignment: assignment,
        request: .init(
            operationID: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptID: "20000000-0000-4000-8000-000000000001",
            offerDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x42, count: 32)),
            operation: .install, target: target
        ),
        store: store, clock: clock
    )
}

/// An endpoint secret context holding one synthetic binding.
enum MirrorSecretFixture {
    static let value = "__BREWMDM_SYNTHETIC_MIRROR_SECRET__"

    static func context(binding name: String) throws -> HomebrewEndpointSecretContext {
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x42, count: Int(CommandLimitsV1.digestBytes))
        )
        return try HomebrewEndpointSecretContext(
            delivery: EndpointSecretDeliveryV1(
                operationId: "10000000-0000-4000-8000-000000000001",
                deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
                offerDigest: digest,
                deliveryId: "30000000-0000-4000-8000-000000000001",
                bindings: [
                    .init(
                        secretId: "40000000-0000-4000-8000-000000000001",
                        revisionId: "50000000-0000-4000-8000-000000000001",
                        environmentVariableName: name,
                        wrappedValue: value
                    ),
                ]
            ),
            acceptedAt: 10
        )
    }
}

/// A short boundary root: the denied proxy socket path must fit sockaddr_un.
private struct BoundaryRoot: Sendable {
    let path = "/tmp/bmdm-" + String(UUID().uuidString.prefix(8)).lowercased()

    init() throws {}

    func runner(
        executor: any HomebrewProcessExecuting,
        store: any HomebrewMirrorAssignmentPersisting,
        refusals: RecordingBrewEnvironmentRefusals = RecordingBrewEnvironmentRefusals(),
        readSystemProxies: @escaping @Sendable () -> [String: Any] = { [:] },
        configuration: DarwinHomebrewConfigurationStore = DarwinHomebrewConfigurationStore()
    ) -> MacOSHomebrewProcessRunner {
        // The host's own Homebrew and brew.env files are not part of these tests.
        MacOSHomebrewProcessRunner(
            executor: executor,
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: NSTemporaryDirectory()) },
            networkBoundary: StoredHomebrewNetworkBoundary(store: store),
            mirrorBoundaryRoot: path,
            launchConfigurationStore: configuration,
            readSystemProxies: readSystemProxies,
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(locations: locations, reporter: refusals)
        )
    }

    func verifiedProxyConfiguration(
        _ bytes: Data = PublicProxyConfigurationFixture.bytes()
    ) async throws -> DarwinHomebrewConfigurationStore {
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let writer = DarwinHomebrewConfigurationStore(testDirectory: home)
        try await HomebrewConfigurationSynchronizer(store: writer).synchronize(
            fetch: { bytes }, acknowledge: { _, _ in },
            reportEffective: { _ in Issue.record("poll must not report V3 effective") }
        )
        return DarwinHomebrewConfigurationStore(testDirectory: home)
    }

    /// A synthetic Homebrew and the system brew.env file for these tests.
    var locations: HomebrewMirrorBrewEnvironment.Locations {
        .init(
            systemFile: path + "-brewenv/etc.env", prefix: path + "-brewenv/prefix",
            usrLocalBrew: path + "-brewenv/usr-local/bin/brew"
        )
    }

    /// The read-only runs' home for these tests.
    var home: String { path + "-brewenv/home" }
    var userFile: String { home + "/.homebrew/brew.env" }

    func write(_ text: String, to file: String) throws {
        let url = URL(fileURLWithPath: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove() {
        _ = chmod(path, 0o700)
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + "-brewenv")
    }
}

private actor BoundaryRecordingExecutor: HomebrewProcessExecuting {
    private(set) var arguments: [[String]] = []
    private(set) var environments: [[String: String]] = []

    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) async throws -> Data {
        arguments.append(specification.arguments)
        environments.append(environment)
        return Data()
    }
}

/// Records each child's environment, then launches `/usr/bin/true` in place
/// of Homebrew through the production spawner.
private final class EnvironmentRecordingSpawner: HomebrewProcessSpawning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String: String]] = []
    private let spawner: FixedHomebrewProcessSpawner

    init(beforeSpawnSetupCompletes: @escaping @Sendable () -> Void = {}) {
        spawner = FixedHomebrewProcessSpawner(executablePath: "/usr/bin/true", beforeLaunchObservation: beforeSpawnSetupCompletes)
    }

    var environments: [[String: String]] { lock.withLock { recorded } }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) throws -> HomebrewSpawnedProcess {
        lock.withLock { recorded.append(environment) }
        return try spawner.spawnHomebrew(specification: specification, environment: environment)
    }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?,
        beforeSpawn: (@Sendable () throws -> Void)?
    ) throws -> HomebrewSpawnedProcess {
        let child = try spawner.spawnHomebrew(
            specification: specification, environment: environment,
            launchObservation: launchObservation, beforeSpawn: beforeSpawn
        )
        lock.withLock { recorded.append(environment) }
        return child
    }
}
