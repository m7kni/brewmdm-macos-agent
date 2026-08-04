import BrewMDMDaemon
import Darwin
import Dispatch

guard let account = getpwuid(geteuid()) else {
    exit(EX_NOUSER)
}

private let accountName = String(cString: account.pointee.pw_name)
private let launchResult = BrewMDMDaemonLaunchGate.validate(
    effectiveUserID: geteuid(),
    accountName: accountName
)

guard launchResult == .allowed else {
    exit(EX_NOPERM)
}

// The daemon deliberately has no work loop yet. Its purpose in this wave is
// to establish the fixed non-root launch boundary without creating a command,
// policy, or durable-journal surface ahead of the later owned lanes.
dispatchMain()
