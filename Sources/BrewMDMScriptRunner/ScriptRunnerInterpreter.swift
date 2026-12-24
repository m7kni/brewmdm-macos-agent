import BrewMDMManagedScript
import BrewMDMProtocol
import Darwin
import Foundation

/// A program that may run a script as root. The list is fixed, and holds only
/// programs that come from Apple.
struct ScriptRunnerInterpreter: Equatable, Sendable {
    /// Every zsh reads this file first, and no option stops it.
    static let shellStartupFile = "/private/etc/zshenv"
    static let python = "/Library/Developer/CommandLineTools/usr/bin/python3"

    /// Every script has this in its environment, because a bash or Python script may start a zsh. By
    /// itself zsh looks for functions in /usr/local/share first, which another account may own.
    static let zshFunctionPath: String = {
        let root = "/usr/share/zsh"
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted()
            .map { "\(root)/\($0)/functions" }
            .filter { FileManager.default.fileExists(atPath: $0) }
        return (["\(root)/site-functions"] + versions).joined(separator: ":")
    }()

    /// Both paths are set again, because the start-up file ran first. The function path is exported
    /// for a zsh that the script starts. With -c, the next argument becomes $0.
    private static let zshStart = """
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export FPATH=/usr/share/zsh/site-functions:/usr/share/zsh/$ZSH_VERSION/functions
    . "$0"
    """

    let path: String
    /// Come before the script's path. The script's text is never an argument.
    let arguments: [String]

    func command(script: String) -> [String] {
        [path] + arguments + [script]
    }

    /// Nil when this Mac cannot run such a script safely.
    static func find(
        _ name: String, shellStartupFile: String, pythonSites: () -> [String]?, owner: ScriptRunnerOwner
    ) -> Self? {
        let interpreter: ScriptRunnerInterpreter
        switch name {
        case ScriptWorkVocabularyV1.interpreterZsh:
            guard shellStartupIsSafe(shellStartupFile, owner: owner) else { return nil }
            interpreter = Self(path: "/bin/zsh", arguments: ["-f", "-c", zshStart])
        case ScriptWorkVocabularyV1.interpreterBash:
            interpreter = Self(path: "/bin/bash", arguments: ["--noprofile", "--norc"])
        case ScriptWorkVocabularyV1.interpreterPython3:
            guard let sites = pythonSites(),
                  sites.allSatisfy({ ScriptRunnerPythonSite.isClosed($0, owner: owner.userID) })
            else { return nil }
            // -I leaves out the user's own packages and every PYTHON variable.
            interpreter = Self(path: python, arguments: ["-I"])
        default:
            return nil
        }
        return belongsToRoot(interpreter.path) ? interpreter : nil
    }

    /// The agent installs a start-up file that only adds its own `brew` command for people. Any
    /// other one could lead to code that the Homebrew account owns.
    private static func shellStartupIsSafe(_ path: String, owner: ScriptRunnerOwner) -> Bool {
        do {
            guard let data = try ScriptRunnerFile.read(
                path: path, maximumBytes: 64 * 1024, owner: owner.userID, mode: 0o644
            ) else { return true }
            return data == BrewCommandShellHook.bytes
        } catch {
            return false
        }
    }

    /// True when root owns the program and everything on the way to it, links included, and
    /// nobody else can write to any of it. A test names its own account beside root.
    static func belongsToRoot(_ path: String, kind: mode_t = S_IFREG, owner: uid_t = 0) -> Bool {
        guard path.utf8.first == 0x2F else { return false }
        var remaining = path.unicodeScalars.split(separator: "/").map(String.init)
        var current = "/"
        var links = 0
        guard isClosed(current, S_IFDIR, owner) else { return false }
        while !remaining.isEmpty {
            let component = remaining.removeFirst()
            if component == "." { continue }
            if component == ".." {
                current = (current as NSString).deletingLastPathComponent
                continue
            }
            let next = (current as NSString).appendingPathComponent(component)
            var status = stat()
            guard lstat(next, &status) == 0, status.st_uid == 0 || status.st_uid == owner else { return false }
            if (status.st_mode & S_IFMT) == S_IFLNK {
                links += 1
                guard links <= 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else {
                    return false
                }
                if target.utf8.first == 0x2F { current = "/" }
                remaining = target.unicodeScalars.split(separator: "/").map(String.init) + remaining
                continue
            }
            guard isClosed(next, remaining.isEmpty ? kind : S_IFDIR, owner) else { return false }
            current = next
        }
        return isClosed(current, kind, owner) && access(current, X_OK) == 0
    }

    private static func isClosed(_ path: String, _ kind: mode_t, _ owner: uid_t) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0 && (status.st_mode & S_IFMT) == kind
            && (status.st_uid == 0 || status.st_uid == owner)
            && (status.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }
}
