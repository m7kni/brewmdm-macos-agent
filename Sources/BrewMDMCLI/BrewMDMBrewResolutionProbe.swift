import Darwin
import Foundation
import Synchronization

/// How a fresh login shell resolves the `brew` command.
public enum BrewMDMBrewResolution: Equatable, Sendable {
    /// `brew` runs the managed launcher.
    case managed
    /// `brew` runs something else, so local changes bypass BrewMDM.
    case bypassed
    /// Doctor could not run the shell, or the answer was not recognisable.
    case untested
}

/// Asks the user's own login shell where `brew` resolves, because the
/// installed files cannot show the lookup order: Homebrew's standard shell
/// setup in a user's profile can put the native command first.
public struct BrewMDMBrewResolutionProbe: Sendable {
    static let launcherPath = "/opt/brewmdm/bin/brew"
    static let systemHookPath = "/etc/zshenv"
    static let supportedShells: Set<String> = ["zsh", "bash"]
    private static let maximumOutputBytes = 64 * 1024

    private let shellPath: String?
    private let timeout: DispatchTimeInterval

    public init(
        shellPath: String? = ProcessInfo.processInfo.environment["SHELL"],
        timeout: DispatchTimeInterval = .seconds(10)
    ) {
        self.shellPath = shellPath
        self.timeout = timeout
    }

    /// Reads `type brew` output. Only the first `brew is` line decides: a
    /// profile may print other text first.
    static func classify(_ output: String) -> BrewMDMBrewResolution {
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("brew is ") }) else {
            return .untested
        }
        let resolved = String(line.dropFirst("brew is ".count))
        if resolved == launcherPath { return .managed }
        // zsh names the file that defined a function; bash prints its body.
        if resolved == "a shell function" || resolved == "a shell function from \(systemHookPath)" {
            return .managed
        }
        if resolved == "a function", output.contains(launcherPath) { return .managed }
        return .bypassed
    }

    public func resolve() -> BrewMDMBrewResolution {
        guard let shellPath,
              Self.supportedShells.contains(URL(fileURLWithPath: shellPath).lastPathComponent)
        else { return .untested }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = ["-l", "-i", "-c", "type brew"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return .untested }

        let collected = Collected()
        let reading = DispatchGroup()
        reading.enter()
        let handle = pipe.fileHandleForReading
        DispatchQueue.global().async {
            while let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
                collected.append(chunk, limit: Self.maximumOutputBytes)
            }
            reading.leave()
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            // An interactive shell ignores SIGTERM, so end the child outright.
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            return .untested
        }
        guard reading.wait(timeout: .now() + .seconds(2)) == .success else { return .untested }
        return Self.classify(String(bytes: collected.data, encoding: .utf8) ?? "")
    }
}

private final class Collected: Sendable {
    private let storage = Mutex(Data())

    var data: Data { storage.withLock { $0 } }

    func append(_ chunk: Data, limit: Int) {
        storage.withLock { buffer in
            if buffer.count < limit { buffer.append(chunk) }
        }
    }
}
