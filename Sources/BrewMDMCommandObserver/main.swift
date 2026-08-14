import BrewMDMBuild

/// Package-owned, unprivileged endpoint for the PATH launcher.
///
/// It deliberately accepts no command-line input. The fixed local handoff and
/// closed-record decoder are composed only when their receiver contract exists;
/// until then this process discards standard input and returns successfully so
/// the launcher's background branch cannot affect its foreground `exec`.
@main
struct BrewMDMCommandObserver {
    static func main() {
        _ = BrewMDMAgentBuild.variant.productIdentifierPrefix
    }
}
