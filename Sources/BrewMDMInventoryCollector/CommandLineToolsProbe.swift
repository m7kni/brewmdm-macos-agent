import BrewMDMProtocol
import Darwin
import Foundation

/// Apple's Command Line Tools package, as a non-root process can see it.
///
/// It never runs `xcode-select`, `git` or any other developer-tool shim: on a Mac without the tools
/// those ask the signed-in user to install them.
package struct CommandLineToolsProbe {
    package enum State: Equatable, Sendable { case installed, notInstalled, incomplete, undetermined }

    package struct Observation: Equatable, Sendable {
        package init(state: State, version: String?, path: String?) {
            self.state = state
            self.version = version
            self.path = path
        }

        package let state: State
        /// The receipt's version, unchanged. Nil when the tools have no readable receipt, which
        /// says nothing about whether they work.
        package let version: String?
        /// Nil unless the tools are installed.
        package let path: String?
    }

    /// Apple's fixed install location.
    static let toolsDirectory = CommandLineToolsV4.installedPath

    /// Inspect the installed files. A receipt lookup is not needed for the status response.
    package static func collect() -> Observation {
        collect(toolsDirectory: toolsDirectory)
    }

    static func collectForDeviceFacts(
        toolsDirectory: String,
        processRunner _: any AppObservationProcessRunning
    ) -> Observation {
        collect(toolsDirectory: toolsDirectory)
    }

    /// The installed files decide, not the receipt: Apple's removal instructions delete the
    /// directory and leave the receipt behind.
    ///
    /// Homebrew treats `clang` as the tools being present and its installer treats `git` so; both
    /// must be there, so a Mac this calls installed is one that neither would try to repair.
    static func collect(toolsDirectory: String, receiptInfo: () -> String? = { nil }) -> Observation {
        let clang = tool(atPath: "\(toolsDirectory)/usr/bin/clang")
        let git = tool(atPath: "\(toolsDirectory)/usr/bin/git")
        switch (clang, git) {
        case (.present, .present):
            return Observation(state: .installed, version: receiptVersion(in: receiptInfo()), path: toolsDirectory)
        case (.present, .missing), (.missing, .present):
            return Observation(state: .incomplete, version: nil, path: nil)
        case (.missing, .missing):
            return Observation(state: .notInstalled, version: nil, path: nil)
        default:
            return Observation(state: .undetermined, version: nil, path: nil)
        }
    }

    private enum Tool { case present, missing, undetermined }

    private static func tool(atPath path: String) -> Tool {
        var value = stat()
        guard stat(path, &value) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .undetermined
        }
        return value.st_mode & S_IFMT == S_IFREG && value.st_mode & 0o111 != 0 ? .present : .missing
    }

    private static func receiptVersion(in info: String?) -> String? {
        guard let version = field("version", in: info),
              UInt64(version.utf8.count) <= DeviceFactsLimitsV4.commandLineToolsVersionUtf8Bytes,
              version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ component in
                  !component.isEmpty && component.utf8.allSatisfy { (0x30...0x39).contains($0) }
              })
        else { return nil }
        return version
    }
}
