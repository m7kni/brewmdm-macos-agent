import Darwin
import Foundation

private final class PeerEventWriter: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL) throws {
        self.fileURL = fileURL
        guard FileManager.default.createFile(atPath: fileURL.path, contents: Data()) else {
            throw EvidenceError.eventFileUnavailable
        }
    }

    func appendReady(expectedTeamIdentifier: String) throws {
        try append("ready pid=\(getpid()) expected-team=\(expectedTeamIdentifier)\n")
    }

    func append(_ peer: BrewMDMTrustedPeerIdentity) {
        let line = "delegate pid=\(peer.processIdentifier) "
            + "euid=\(peer.effectiveUserIdentifier) "
            + "egid=\(peer.effectiveGroupIdentifier) "
            + "asid=\(peer.auditSessionIdentifier)\n"
        try? append(line)
    }

    private func append(_ line: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
        try handle.synchronize()
    }
}

private final class StatusService: NSObject, BrewMDMRootHelperXPCProtocol, @unchecked Sendable {
    func status(
        _ request: BrewMDMRootHelperXPCRequest,
        reply: @escaping (BrewMDMRootHelperXPCReply) -> Void
    ) {
        reply(BrewMDMRootHelperXPCReply(
            requestIdentifier: request.requestIdentifier,
            outcome: .available
        ))
    }
}

private final class ResolutionResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func store(_ value: String) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    var snapshot: String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private enum EvidenceError: Error, CustomStringConvertible {
    case eventFileUnavailable
    case invalidArguments

    var description: String {
        switch self {
        case .eventFileUnavailable:
            return "event file unavailable"
        case .invalidArguments:
            return "invalid arguments"
        }
    }
}

@main
private enum SignedPeerEvidence {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let role = arguments.first else { throw EvidenceError.invalidArguments }
            switch role {
            case "server":
                try runServer(arguments: Array(arguments.dropFirst()))
            case "client":
                try runClient(arguments: Array(arguments.dropFirst()))
            default:
                throw EvidenceError.invalidArguments
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("evidence failure: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func runServer(arguments: [String]) throws -> Never {
        guard arguments.count == 4 else { throw EvidenceError.invalidArguments }
        let machServiceName = try BrewMDMRootHelperMachServiceName(arguments[0])
        let expectedClientIdentity = try BrewMDMCodeSigningIdentity(
            teamIdentifier: arguments[1],
            bundleIdentifier: arguments[2]
        )
        let writer = try PeerEventWriter(fileURL: URL(fileURLWithPath: arguments[3]))
        let listener = BrewMDMRootHelperListener(
            machServiceName: machServiceName,
            clientIdentity: expectedClientIdentity
        ) { peer in
            writer.append(peer)
            return StatusService()
        }
        try writer.appendReady(expectedTeamIdentifier: expectedClientIdentity.teamIdentifier)
        listener.activate()
        RunLoop.current.run()
        fatalError("the XPC service run loop returned")
    }

    private static func runClient(arguments: [String]) throws {
        guard arguments.count == 3 else { throw EvidenceError.invalidArguments }
        let serverIdentity = try BrewMDMCodeSigningIdentity(
            teamIdentifier: arguments[1],
            bundleIdentifier: arguments[2]
        )
        let connection = NSXPCConnection(machServiceName: arguments[0])
        connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMRootHelperXPCProtocol.self)
        connection.setCodeSigningRequirement(serverIdentity.designatedRequirement)

        let resolution = BrewMDMRootHelperSingleResolution()
        let resolutionResult = ResolutionResult()
        let semaphore = DispatchSemaphore(value: 0)
        let finish: @Sendable (String) -> Void = { value in
            guard resolution.claim() else { return }
            resolutionResult.store(value)
            semaphore.signal()
        }
        connection.interruptionHandler = { finish("rejected interruption") }
        connection.invalidationHandler = { finish("rejected invalidation") }
        connection.activate()

        let requestIdentifier = UUID()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            let cocoaError = error as NSError
            finish("rejected \(cocoaError.domain):\(cocoaError.code)")
        }) as? BrewMDMRootHelperXPCProtocol else {
            throw EvidenceError.invalidArguments
        }
        proxy.status(BrewMDMRootHelperXPCRequest(requestIdentifier: requestIdentifier)) { reply in
            do {
                _ = try BrewMDMRootHelperReplyValidator.validate(reply.reply, for: requestIdentifier)
                finish("accepted exact-reply pid=\(getpid())")
            } catch {
                finish("rejected reply")
            }
        }

        semaphore.wait()
        connection.interruptionHandler = nil
        connection.invalidationHandler = nil
        connection.invalidate()
        print(resolutionResult.snapshot)
    }
}
