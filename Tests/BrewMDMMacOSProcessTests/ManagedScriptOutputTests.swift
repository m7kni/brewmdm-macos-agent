import BrewMDMManagedScript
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
        ("machine example.com login x password abc", "machine example.com login x password [REDACTED]"),
        ("password abc", "password [REDACTED]"),
        ("password -> abc", "password ->[REDACTED]"),
        ("tokens[0]=abc", "tokens[0]=[REDACTED]"),
        ("PASSWORD+=abc", "PASSWORD+=[REDACTED]"),
        ("DB_PASS=abc", "DB_PASS=[REDACTED]"),
        ("Uid=sa;Pwd=abc;", "Uid=sa;Pwd=[REDACTED]"),
        ("userPin: 1234", "userPin:[REDACTED]"),
        ("jwt: abc", "jwt:[REDACTED]"),
        ("DATABASE_URL=https://user:password@host/db", "DATABASE_URL=https://[REDACTED]@host/db"),
        ("from https://user:password@a to https://b/c", "from https://[REDACTED]@a to https://b/c"),
        ("\u{e9}t\u{e9} secret=abc", "\u{e9}t\u{e9} secret=[REDACTED]"),
    ])
    func masksByKey(line: String, expected: String) {
        #expect(ManagedScriptOutputMask.masked(line) == expected)
    }

    @Test("text with no sensitive key is unchanged, whatever its value looks like", arguments: [
        "uptime: 3 days",
        "serial=ABCDEF0123456789",
        "the password was not changed",
        "PASS 3 of 4",
        "pass 3 of 4",
        "compass: north",
        "bypass=1",
        "see https://example.com/a?b=c",
        "mail user@example.com",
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

    @Test("a list at the key's own indent and a backslash continue its value")
    func masksSameIndentContinuation() {
        #expect(ManagedScriptOutputMask.masked("tokens:\n- abc\n- def\nname: x")
            == "tokens:\n[REDACTED]\n[REDACTED]\nname: x")
        #expect(ManagedScriptOutputMask.masked("password=abc\\\ndef\\\nghi\nname: x")
            == "password=[REDACTED]\n[REDACTED]\n[REDACTED]\nname: x")
        #expect(ManagedScriptOutputMask.masked("name:\n- a\n- b") == "name:\n- a\n- b")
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

    @Test("capture keeps complete output and withholds an unresolved line at the bound")
    func captureIsBounded() {
        #expect(captured(["abcd"], limit: 4) == ManagedScriptOutput(text: "abcd", truncated: false))
        #expect(captured(["abcde"], limit: 4) == ManagedScriptOutput(text: "", truncated: true))
        #expect(captured(["ok\n", "tail", "more"], limit: 7) == ManagedScriptOutput(text: "ok\n", truncated: true))
        #expect(captured(["ok\r\nmore"], limit: 3) == ManagedScriptOutput(text: "ok\n", truncated: true))
    }

    @Test("a stream that has not reached EOF only returns complete lines")
    func withholdsUnfinishedStreamTail() {
        #expect(captured(["ok\ntail"], limit: 20, reachedEnd: false)
            == ManagedScriptOutput(text: "ok\n", truncated: true))
        #expect(captured(["ok\n"], limit: 20, reachedEnd: false)
            == ManagedScriptOutput(text: "ok\n", truncated: true))
        #expect(captured(["ok\n"], limit: 20, reachedEnd: true)
            == ManagedScriptOutput(text: "ok\n", truncated: false))
        #expect(captured([], limit: 20, reachedEnd: false) == ManagedScriptOutput(text: "", truncated: true))
        #expect(captured([], limit: 20, reachedEnd: true) == .empty)
    }

    @Test("masking cannot grow the text past the bound")
    func maskedTextStaysWithinBound() {
        let output = captured(["token=a"], limit: 10)
        #expect(output == ManagedScriptOutput(text: "token=[RED", truncated: true))
    }

    @Test("carriage returns end lines, so one cannot hide a key, and control characters are replaced")
    func normalisesControlCharacters() {
        #expect(captured(["ok\rtoken=abc\r\nnext\u{8}\u{0}"], limit: 100).text
            == "ok\ntoken=[REDACTED]\nnext\u{FFFD}\u{FFFD}")
    }

    @Test("terminal escape sequences are dropped, so a coloured key is still a key")
    func dropsEscapeSequences() {
        #expect(captured(["\u{1B}[1;31mpass\u{1B}[0mword\u{1B}[0m: abc"], limit: 100).text == "password:[REDACTED]")
        #expect(captured(["\u{1B}]8;;https://example.com\u{1B}\\link\u{1B}]8;;\u{7} end"], limit: 100).text
            == "link end")
        // An unfinished sequence cannot swallow the next line.
        #expect(captured(["\u{1B}]title\ntoken=abc"], limit: 100).text == "\ntoken=[REDACTED]")
    }

    @Test("bytes that are not UTF-8 are replaced, and the bound holds after that")
    func replacesInvalidBytes() {
        var capture = ManagedScriptOutputCapture(limit: 4)
        [UInt8]([0x61, 0xFF, 0xFE, 0x62]).withUnsafeBytes { capture.append($0) }
        capture.markEndOfStream()
        let output = capture.finish()
        #expect(output.text == "a\u{FFFD}")
        #expect(output.truncated)
    }

    private func captured(_ chunks: [String], limit: Int, reachedEnd: Bool = true) -> ManagedScriptOutput {
        var capture = ManagedScriptOutputCapture(limit: limit)
        for chunk in chunks { Array(chunk.utf8).withUnsafeBytes { capture.append($0) } }
        if reachedEnd { capture.markEndOfStream() }
        return capture.finish()
    }
}
