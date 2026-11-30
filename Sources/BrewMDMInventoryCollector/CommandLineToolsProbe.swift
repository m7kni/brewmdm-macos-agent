import Darwin
import Foundation

/// Apple's Command Line Tools package, as a non-root process can see it.
///
/// The device-facts contract has no member for this yet, so nothing reports it: the collector and
/// the Homebrew bootstrap take this one detection once the member exists. See
/// `docs/command-line-tools.md`.
///
/// It never runs `xcode-select`, `git` or any other developer-tool shim: on a Mac without the tools
/// those ask the signed-in user to install them.
struct CommandLineToolsProbe {
    enum State: Equatable { case installed, notInstalled, undetermined }

    struct Observation: Equatable {
        let state: State
        /// The receipt's version, unchanged. Nil when the tools have no readable receipt, which
        /// says nothing about whether they work.
        let version: String?
        /// Nil unless the tools are installed.
        let path: String?
    }

    /// Apple's fixed install location.
    static let toolsDirectory = "/Library/Developer/CommandLineTools"
    private static let receiptIdentifier = "com.apple.pkg.CLTools_Executables"
    private static let maximumVersionUTF8Bytes = 64

    static func collect() -> Observation {
        collect(toolsDirectory: toolsDirectory) {
            fixedCommand("/usr/sbin/pkgutil", ["--pkg-info", receiptIdentifier])
        }
    }

    /// The installed files decide, not the receipt: Apple's removal instructions delete the
    /// directory and leave the receipt behind.
    ///
    /// Homebrew treats `clang` as the tools being present and its installer treats `git` so; both
    /// must be there, so a Mac this calls installed is one that neither would try to repair.
    static func collect(toolsDirectory: String, receiptInfo: () -> String?) -> Observation {
        let tools = ["clang", "git"].map { tool(atPath: "\(toolsDirectory)/usr/bin/\($0)") }
        if tools.contains(.missing) {
            return Observation(state: .notInstalled, version: nil, path: nil)
        }
        if tools.contains(.undetermined) {
            return Observation(state: .undetermined, version: nil, path: nil)
        }
        return Observation(
            state: .installed,
            version: receiptVersion(in: receiptInfo()),
            path: toolsDirectory
        )
    }

    private enum Tool: Equatable { case present, missing, undetermined }

    private static func tool(atPath path: String) -> Tool {
        var value = stat()
        guard stat(path, &value) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .undetermined
        }
        return value.st_mode & S_IFMT == S_IFREG && value.st_mode & 0o111 != 0 ? .present : .missing
    }

    private static func receiptVersion(in info: String?) -> String? {
        guard let version = field("version", in: info),
              version.utf8.count <= maximumVersionUTF8Bytes,
              version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ component in
                  !component.isEmpty && component.utf8.allSatisfy { (0x30...0x39).contains($0) }
              })
        else { return nil }
        return version
    }
}
