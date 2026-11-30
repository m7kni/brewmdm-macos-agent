import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script output")
struct ManagedScriptOutputTests {
    @Test("a value is masked by the key that names it", arguments: [
        ("API_TOKEN=abc def", "API_TOKEN=[REDACTED]"),
        ("password: hunter2", "password:[REDACTED]"),
        ("{\"clientSecret\": \"abc\", \"name\": \"x\"}", "{\"clientSecret\":[REDACTED]"),
        ("Authorization: Bearer abc", "Authorization:[REDACTED]"),
        ("tool --access-key abc", "tool --access-key [REDACTED]"),
        ("<token>abc</token>", "<token>[REDACTED]"),
        ("\u{e9}t\u{e9} secret=abc", "\u{e9}t\u{e9} secret=[REDACTED]"),
    ])
    func masksByKey(line: String, expected: String) {
        #expect(ManagedScriptOutputMask.masked(line) == expected)
    }

    @Test("text with no sensitive key is unchanged, whatever its value looks like", arguments: [
        "uptime: 3 days",
        "serial=ABCDEF0123456789",
        "the password was not changed",
        "",
        "first\n\nthird\n",
    ])
    func leavesOtherTextAlone(text: String) {
        #expect(ManagedScriptOutputMask.masked(text) == text)
    }

    @Test("a value that starts on the next line is masked")
    func masksValueOnNextLine() {
        let text = "<key>apiToken</key>\n<string>abc</string>\n<key>name</key>\n<string>x</string>"
        #expect(ManagedScriptOutputMask.masked(text)
            == "<key>apiToken</key>\n[REDACTED]\n<key>name</key>\n<string>x</string>")
        #expect(ManagedScriptOutputMask.masked("password:\n\nabc\nafter") == "password:\n\n[REDACTED]\nafter")
    }

    @Test("lines indented under a sensitive key continue its value")
    func masksIndentedContinuation() {
        let text = "tokens: [\n  \"abc\",\n  \"def\"\n]\nname: x"
        #expect(ManagedScriptOutputMask.masked(text)
            == "tokens:[REDACTED]\n[REDACTED]\n[REDACTED]\n]\nname: x")
    }

    @Test("a private key block is masked to its end, and to the end of the text when it never ends")
    func masksPrivateKeyBlock() {
        let dashes = String(repeating: "-", count: 5)
        let begin = "\(dashes)BEGIN RSA PRIVATE KEY\(dashes)"
        let end = "\(dashes)END RSA PRIVATE KEY\(dashes)"
        #expect(ManagedScriptOutputMask.masked("a\n\(begin)\nabc\n\(end)\nb")
            == "a\n[REDACTED]\n[REDACTED]\n[REDACTED]\nb")
        #expect(ManagedScriptOutputMask.masked("\(begin)\nabc\ndef") == "[REDACTED]\n[REDACTED]\n[REDACTED]")
        #expect(ManagedScriptOutputMask.masked("value = \(begin)\nabc") == "[REDACTED]\n[REDACTED]")
    }

    @Test("capture keeps the first bytes up to the bound and says so")
    func captureIsBounded() {
        #expect(captured(["abcd"], limit: 4) == ManagedScriptOutput(text: "abcd", truncated: false))
        #expect(captured(["abcde"], limit: 4) == ManagedScriptOutput(text: "abcd", truncated: true))
        #expect(captured(["abc", "def", "g"], limit: 4) == ManagedScriptOutput(text: "abcd", truncated: true))
    }

    @Test("masking cannot grow the text past the bound")
    func maskedTextStaysWithinBound() {
        let output = captured(["token=a"], limit: 10)
        #expect(output == ManagedScriptOutput(text: "token=[RED", truncated: true))
    }

    @Test("carriage returns end lines, so one cannot hide a key, and control characters are replaced")
    func normalisesControlCharacters() {
        #expect(captured(["ok\rtoken=abc\r\nnext\u{1B}[0m\u{0}"], limit: 100).text
            == "ok\ntoken=[REDACTED]\nnext\u{FFFD}[0m\u{FFFD}")
    }

    @Test("bytes that are not UTF-8 are replaced, and the bound holds after that")
    func replacesInvalidBytes() {
        var capture = ManagedScriptOutputCapture(limit: 4)
        [UInt8]([0x61, 0xFF, 0xFE, 0x62]).withUnsafeBytes { capture.append($0) }
        let output = capture.finish()
        #expect(output.text == "a\u{FFFD}")
        #expect(output.truncated)
    }

    private func captured(_ chunks: [String], limit: Int) -> ManagedScriptOutput {
        var capture = ManagedScriptOutputCapture(limit: limit)
        for chunk in chunks { Array(chunk.utf8).withUnsafeBytes { capture.append($0) } }
        return capture.finish()
    }
}
