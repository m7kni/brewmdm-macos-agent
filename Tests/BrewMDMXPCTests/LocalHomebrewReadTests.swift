import Foundation
import Testing

@testable import BrewMDMXPC

/// macos-agent #440: a user's read-only brew command runs as the service
/// account, so nothing a user types may become a file, URL or unlisted option.
@Suite("managed local Homebrew read contract")
struct LocalHomebrewReadTests {
    @Test("each verb accepts its listed options and package names")
    func acceptedReads() throws {
        let outdated = try #require(BrewMDMLocalHomebrewRead(verb: .outdated, operands: ["--json=v2", "fixture-tool"]))
        #expect(outdated.arguments == ["outdated", "--json=v2", "fixture-tool"])
        #expect(BrewMDMLocalHomebrewRead(verb: .info, operands: ["fixture-org/tools/fixture-tool@3"]) != nil)
        #expect(BrewMDMLocalHomebrewRead(verb: .search, operands: ["/^fixture.*/"]) != nil)
        #expect(BrewMDMLocalHomebrewRead(verb: .search, operands: ["/\u{301}tool/"]) != nil)
        #expect(BrewMDMLocalHomebrewRead(verb: .search, operands: ["two words"]) != nil)
        #expect(BrewMDMLocalHomebrewRead(verb: .desc, operands: ["-s", "two words"]) != nil)
        #expect(BrewMDMLocalHomebrewRead(verb: .tapInfo, operands: ["fixture-org/tools"])?.arguments.first == "tap-info")
        for verb in BrewMDMLocalHomebrewRead.Verb.allCases {
            #expect(BrewMDMLocalHomebrewRead(verb: verb, operands: ["--help"]) != nil)
        }
    }

    @Test("no operand can name a file or a URL, and unlisted options are refused", arguments: [
        "/tmp/evil.rb", "./evil.rb", "evil.rb", "evil.RB", "evil.json", "tmp/evil/tool.rb", "../evil",
        "https://example.invalid/evil.rb", "fixture-tool\n", "", "a/b", "--eval-all", "--brewfile=/tmp/Brewfile",
        "--fetch-HEAD", "--debug",
    ])
    func refusedOperands(_ operand: String) {
        for verb in BrewMDMLocalHomebrewRead.Verb.allCases where verb != .search && verb != .tapInfo {
            #expect(BrewMDMLocalHomebrewRead(verb: verb, operands: [operand]) == nil)
        }
    }

    @Test("a search term shaped like a path is refused, because Homebrew would load it", arguments: [
        "tmp/evil/tool.rb", "/tmp/evil.rb", "https://example.invalid/evil.rb", "--fedora", "folder/\u{301}tool",
    ])
    func refusedSearchTerms(_ term: String) {
        #expect(BrewMDMLocalHomebrewRead(verb: .search, operands: [term]) == nil)
        #expect(BrewMDMLocalHomebrewRead(verb: .desc, operands: ["-s", term]) == nil)
    }

    @Test("requests and replies round-trip through secure coding")
    func secureCoding() throws {
        let request = BrewMDMDaemonLocalHomebrewReadXPCRequest(
            requestIdentifier: UUID(),
            request: try #require(BrewMDMLocalHomebrewRead(verb: .outdated, operands: ["--verbose"]))
        )
        let requestData = try NSKeyedArchiver.archivedData(withRootObject: request, requiringSecureCoding: true)
        let decodedRequest = try #require(try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonLocalHomebrewReadXPCRequest.self, from: requestData
        ))
        #expect(decodedRequest.requestIdentifier == request.requestIdentifier)
        #expect(decodedRequest.request == request.request)

        for result in [
            BrewMDMLocalHomebrewReadResult.answered(output: Data("fixture-tool\n".utf8), exitStatus: 1), .refused(.busy),
        ] {
            let reply = BrewMDMDaemonLocalHomebrewReadXPCReply(requestIdentifier: UUID(), result: result)
            let replyData = try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
            let decodedReply = try #require(try NSKeyedUnarchiver.unarchivedObject(
                ofClass: BrewMDMDaemonLocalHomebrewReadXPCReply.self, from: replyData
            ))
            #expect(decodedReply.requestIdentifier == reply.requestIdentifier)
            #expect(decodedReply.result == result)
        }
    }
}
