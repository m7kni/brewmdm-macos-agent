import Darwin
import Dispatch

@main
struct BrewMDMUserAgentMain {
    static func main() {
        guard geteuid() != 0 else {
            exit(EX_NOPERM)
        }

        // User-facing behavior is intentionally deferred to the XPC/CLI lane.
        // This process only establishes the unprivileged launchd boundary.
        dispatchMain()
    }
}
