import BrewMDMBuild
import BrewMDMProtocol
import BrewMDMXPC
import CoreFoundation
import Darwin
import Foundation

/// The fixed names this job uses. None comes from an argument, the environment or signed work.
enum ScriptRunnerPaths {
    static let stateDirectory = "/private/var/db/brewmdm-scripts"
    static let workFile = "/private/var/db/brewmdm/script-work.v1.json"
    static let pinFile = "/private/etc/brewmdm/policy-trust.v1.json"
    static let enrollmentFile = "/private/etc/brewmdm/enrollment.v1.json"
    static let daemonInformation = "/Library/Application Support/BrewMDM/BrewMDMDaemon.app/Contents/Info.plist"

    static let lockFileName = ".script-runner.v1.lock"
    static let trustFileName = "trust.v1.json"
    static let trustTemporaryFileName = ".trust.v1.json.tmp"
    static let historyFileName = "history.v1.json"
    static let historyTemporaryFileName = ".history.v1.json.tmp"
    static let statusFileName = "status.v1.json"
    static let statusTemporaryFileName = ".status.v1.json.tmp"
    static let resultTemporaryFileName = ".result.v1.json.tmp"
    /// Beside the results, where the daemon can see it. It is there for as long as a pass runs.
    static let passFileName = "pass.v1"

    static let trust = ScriptRunnerFileName(name: trustFileName, temporaryName: trustTemporaryFileName)
    static let history = ScriptRunnerFileName(name: historyFileName, temporaryName: historyTemporaryFileName)
    static let status = ScriptRunnerFileName(name: statusFileName, temporaryName: statusTemporaryFileName)

    static let recordsDirectory = "records"
    static let resultsDirectory = "results"
    static let runsDirectory = "runs"
}

/// Everything a pass takes from outside. Production has one value of it, `system()`.
struct ScriptRunnerConfiguration: Sendable {
    var stateDirectory: String
    var workFile: String
    var pinFile: String
    var enrollmentFile: String
    /// Owns this job's state and the files an administrator places: root.
    var root: ScriptRunnerOwner
    /// Owns the work file, and may read the results.
    var serviceAccount: ScriptRunnerOwner
    var runnerVersion: String
    var managedPin: @Sendable () -> ScriptRunnerPinReading
    var managedAddress: @Sendable () -> String?
    /// Asks the server at an address for its policy key, over TLS.
    var fetchPolicyRoot: @Sendable (String) async throws -> Data
    /// This Mac's public key in X9.63 form, from the root helper.
    var devicePublicKey: @Sendable () async throws -> Data
    var nowMilliseconds: @Sendable () -> UInt64
    var shellStartupFile: String
    /// Where Python looks for packages. Nil when that cannot be told.
    var pythonSites: @Sendable () -> [String]?
    /// The person at the screen, or nil when nobody is.
    var signedInUser: @Sendable () -> ScriptRunnerUser?
    /// Starts the second half of a run as this user. Nothing but these two values is on it.
    var userCommand: @Sendable (uid_t, String) -> [String]
    /// Changes with every start of the Mac, so an old process id is not mistaken for a new one.
    var bootSession: String
    /// True once launchd asked this job to stop.
    var shouldStop: @Sendable () -> Bool

    /// Nil when the service account does not exist: the agent is not installed.
    static func system(shouldStop: @escaping @Sendable () -> Bool = { false }) -> ScriptRunnerConfiguration? {
        guard let account = serviceAccountOwner(), let bootSession = currentBootSession() else { return nil }
        let root = ScriptRunnerOwner(userID: 0, groupID: 0)
        return ScriptRunnerConfiguration(
            stateDirectory: ScriptRunnerPaths.stateDirectory,
            workFile: ScriptRunnerPaths.workFile,
            pinFile: ScriptRunnerPaths.pinFile,
            enrollmentFile: ScriptRunnerPaths.enrollmentFile,
            root: root,
            serviceAccount: account,
            runnerVersion: installedVersion(owner: root),
            managedPin: { ScriptRunnerPin.managed() },
            managedAddress: { ScriptRunnerServerAddress.managed() },
            fetchPolicyRoot: { try await ScriptRunnerPolicyRootClient.fetch(address: $0) },
            devicePublicKey: { try await ScriptRunnerDeviceIdentity.publicKey() },
            nowMilliseconds: {
                let milliseconds = Date().timeIntervalSince1970 * 1_000
                return milliseconds > 0 ? UInt64(milliseconds) : 0
            },
            shellStartupFile: ScriptRunnerInterpreter.shellStartupFile,
            pythonSites: { ScriptRunnerPythonSite.directories(program: ScriptRunnerInterpreter.python) },
            signedInUser: { ScriptRunnerUser.onScreen() },
            userCommand: { ScriptRunnerUserMode.command(userID: $0, runId: $1) },
            bootSession: bootSession,
            shouldStop: shouldStop
        )
    }

    static func currentBootSession() -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        var length = buffer.count
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &length, nil, 0) == 0, length > 1 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private static func serviceAccountOwner() -> ScriptRunnerOwner? {
        let name = "brewmdm"
        guard let user = getpwnam(name) else { return nil }
        let owner = ScriptRunnerOwner(userID: user.pointee.pw_uid, groupID: user.pointee.pw_gid)
        guard owner.userID != 0, owner.groupID != 0,
              let group = getgrnam(name), group.pointee.gr_gid == owner.groupID
        else { return nil }
        return owner
    }

    /// The release that the package recorded in the daemon's information file, as the update job reads it.
    static func installedVersion(
        path: String = ScriptRunnerPaths.daemonInformation, owner: ScriptRunnerOwner
    ) -> String {
        guard let data = try? ScriptRunnerFile.read(
                path: path, maximumBytes: 1024 * 1024, owner: owner.userID, group: owner.groupID
              ),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = list["BrewMDMEndpointUpdateReleaseVersion"] as? String,
              version.utf8.count <= Int(ScriptWorkLimitsV1.runnerVersionBytes),
              version.range(of: "^[0-9A-Za-z][0-9A-Za-z.+-]*$", options: .regularExpression) != nil
        else { return "unknown" }
        return version
    }
}

/// Asks the root helper for this Mac's public key. The helper lets this job do nothing else.
enum ScriptRunnerDeviceIdentity {
    enum Failure: Error { case unexpectedSelfIdentifier }

    static func publicKey() async throws -> Data {
        let own = try BrewMDMSecuritySelfSigningInfoProvider().selfSigningInfo()
        guard own.bundleIdentifier == BrewMDMExecutableContract.scriptRunnerBundleIdentifier else {
            throw Failure.unexpectedSelfIdentifier
        }
        let client = BrewMDMRootHelperDeviceIdentityClient(
            machServiceName: try BrewMDMRootHelperDeviceIdentityMachServiceName(
                BrewMDMRootHelperDeviceIdentityContract.machServiceName
            ),
            rootHelperIdentity: try BrewMDMCodeSigningIdentity(
                teamIdentifier: own.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier
            )
        )
        return try await client.identity().publicKeyX963
    }
}
