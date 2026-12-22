import Foundation
import Testing
@testable import BrewMDMXPC

@objc private protocol XPCContinuationProbe {
    func ping()
}

@Suite("single-shot XPC continuation")
struct XPCContinuationResolverTests {
    private enum Failure: Error, Equatable {
        case unavailable
        case refused
    }

    private func exchange(
        _ replies: @escaping (XPCContinuationResolver<Int, Failure>) -> Void
    ) async throws -> Int {
        // An anonymous listener nothing has resumed: no message reaches a peer.
        let listener = NSXPCListener.anonymous()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: XPCContinuationProbe.self)
        return try await withXPCReply(
            connection,
            as: (any XPCContinuationProbe).self,
            unavailable: Failure.unavailable
        ) { _, resolver in
            replies(resolver)
        }
    }

    @Test("the first reply wins and later ones are ignored")
    func firstReplyWins() async throws {
        let value = try await exchange { resolver in
            resolver.resume(.success(1))
            resolver.resume(.failure(.refused))
            resolver.resume(.success(2))
        }
        #expect(value == 1)
    }

    @Test("a typed failure reaches the caller unchanged")
    func typedFailure() async {
        await #expect(throws: Failure.refused) {
            _ = try await exchange { $0.resume(.failure(.refused)) }
        }
    }
}
