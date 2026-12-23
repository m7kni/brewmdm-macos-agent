import Foundation

package struct ManagedScriptOutput: Equatable, Sendable {
    package let text: String
    package let truncated: Bool

    package static let empty = ManagedScriptOutput(text: "", truncated: false)

    package init(text: String, truncated: Bool) {
        self.text = text
        self.truncated = truncated
    }
}

/// Captures a bounded prefix of one stream. A script that exceeds the bound
/// runs on; its output is reported as truncated.
package struct ManagedScriptOutputCapture: Sendable {
    private let limit: Int
    private var bytes: [UInt8] = []
    private var truncated = false
    private var reachedEnd = false

    package init(limit: Int) {
        self.limit = limit
    }

    package mutating func append(_ chunk: UnsafeRawBufferPointer) {
        let accepted = min(chunk.count, limit - bytes.count)
        if accepted < chunk.count { truncated = true }
        bytes.append(contentsOf: chunk.prefix(accepted))
    }

    package mutating func markEndOfStream() {
        reachedEnd = true
    }

    /// The reportable text: valid UTF-8 with no control characters, masked by
    /// key, and still within the bound after both. Raw bytes never leave here.
    package func finish() -> ManagedScriptOutput {
        // Cleanup can discard further bytes from inherited pipes. Only EOF
        // observed by this capture proves completeness, even after a newline.
        let incomplete = truncated || !reachedEnd
        var end = bytes.endIndex
        if incomplete {
            // Masking can need the rest of a line to classify its contents.
            // Only pass complete lines to it when the capture may end mid-line.
            end = bytes.lastIndex { $0 == 0x0A || $0 == 0x0D }.map { $0 + 1 } ?? bytes.startIndex
        }
        let masked = ManagedScriptOutputMask.masked(Self.printable(bytes[..<end]))
        guard masked.utf8.count > limit else {
            return ManagedScriptOutput(text: masked, truncated: incomplete)
        }
        var bounded = ""
        var used = 0
        for scalar in masked.unicodeScalars {
            let width = UTF8.width(scalar)
            guard used + width <= limit else { break }
            bounded.unicodeScalars.append(scalar)
            used += width
        }
        return ManagedScriptOutput(text: bounded, truncated: true)
    }

    private static func printable(_ bytes: ArraySlice<UInt8>) -> String {
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        var text = PrintableText()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): text.append(scalar)
            case .error: text.append("\u{FFFD}")
            case .emptyInput: return text.value
            }
        }
    }
}

/// Text with no control characters. Terminal escape sequences are dropped whole,
/// so a coloured key reads as the key, and every kind of line end is one.
private struct PrintableText {
    private enum Escape {
        case none
        case started
        case control
        case string
    }

    private(set) var value = ""
    private var escape = Escape.none
    private var previousWasReturn = false

    mutating func append(_ scalar: Unicode.Scalar) {
        // A line end always ends a sequence, so an unfinished one cannot hide
        // what follows it.
        if scalar == "\n" || scalar == "\r" {
            escape = .none
            if !(scalar == "\n" && previousWasReturn) { value.unicodeScalars.append("\n") }
            previousWasReturn = scalar == "\r"
            return
        }
        previousWasReturn = false
        if escapeConsumes(scalar) { return }
        switch scalar.value {
        case 0x09, 0x20...0x7E, 0xA0...: value.unicodeScalars.append(scalar)
        default: value.unicodeScalars.append("\u{FFFD}")
        }
    }

    private mutating func escapeConsumes(_ scalar: Unicode.Scalar) -> Bool {
        switch escape {
        case .none:
            guard scalar.value == 0x1B else { return false }
            escape = .started
        case .started:
            switch scalar {
            case "[": escape = .control
            case "]": escape = .string
            default: escape = .none
            }
        case .control:
            if (0x40...0x7E).contains(scalar.value) { escape = .none }
        case .string:
            if scalar.value == 0x07 { escape = .none }
            if scalar.value == 0x1B { escape = .started }
        }
        return true
    }
}

/// Masks secrets by the key that names them, never by what a value looks like.
/// From a sensitive key onwards the rest of the line is replaced, whatever its
/// shape, and so are the lines that visibly continue that value. Two places are
/// keys by position: a private key block's label, and the user part of a URL.
///
/// It is conservative, so a harmless value under a sensitive key is masked too.
/// It is not a guarantee. A secret with no such key beside it, or a value that
/// spreads over further lines with no indent, list marker, backslash or block
/// label to show it, is not recognised.
package enum ManagedScriptOutputMask {
    package static let replacement = "[REDACTED]"

    /// Sensitive anywhere inside a key.
    private static let sensitiveNames = [
        "password", "passwd", "passphrase", "passcode", "secret", "token", "credential",
        "authorization", "bearer", "cookie", "apikey", "accesskey", "privatekey", "signingkey",
        "recoverykey", "encryptionkey",
    ]
    /// Sensitive only as a whole word of a key, because they are short.
    private static let sensitiveWords: Set<String> = ["auth", "jwt", "otp", "pass", "pin", "pwd"]
    /// The words that start a netrc line, where a space separates key and value.
    private static let spacedLineWords: Set<String> = ["account", "default", "login", "machine"]
    private static let userInfoTerminators: Set<Character> = [" ", "\t", "\"", "'", "`", "<", ">"]

    package static func masked(_ text: String) -> String {
        var state = MaskState()
        return text.unicodeScalars
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { state.masked(withoutUserInfo(String($0))) }
            .joined(separator: "\n")
    }

    private struct MaskState {
        /// The indent of the key whose value may continue on further lines.
        private var keyIndent: Int?
        /// The key's line held no value, so a list at its own indent continues it.
        private var listContinues = false
        /// The next line with text is the value, or the rest of it.
        private var expectsValue = false
        private var insidePrivateKeyBlock = false

        mutating func masked(_ line: String) -> String {
            let bytes = Array(line.utf8)
            if insidePrivateKeyBlock {
                insidePrivateKeyBlock = !Self.marksPrivateKey(line, "END ")
                return ManagedScriptOutputMask.replacement
            }
            let indent = bytes.prefix { $0 == 0x20 || $0 == 0x09 }.count
            let isBlank = indent == bytes.count
            if isBlank { return line }

            let startsPrivateKey = Self.marksPrivateKey(line, "BEGIN ")
            if startsPrivateKey { insidePrivateKeyBlock = !Self.marksPrivateKey(line, "END ") }

            if continuesValue(bytes, indent: indent) { return ManagedScriptOutputMask.replacement }
            if let valueStart = ManagedScriptOutputMask.valueStart(in: bytes) {
                keyIndent = indent
                let holdsNoValue = ManagedScriptOutputMask.holdsNoValue(bytes[valueStart...])
                listContinues = holdsNoValue
                expectsValue = holdsNoValue || bytes.last == 0x5C
                if holdsNoValue { return line }
                // The value starts after an ASCII separator, so the kept part
                // is whole characters.
                var kept = ""
                var used = 0
                for scalar in line.unicodeScalars where used < valueStart {
                    kept.unicodeScalars.append(scalar)
                    used += UTF8.width(scalar)
                }
                return kept + ManagedScriptOutputMask.replacement
            }
            return startsPrivateKey ? ManagedScriptOutputMask.replacement : line
        }

        private mutating func continuesValue(_ bytes: [UInt8], indent: Int) -> Bool {
            if expectsValue {
                expectsValue = bytes.last == 0x5C
                return true
            }
            guard let keyIndent else { return false }
            let isListItem = bytes[indent] == 0x2D
                && (indent + 1 == bytes.count || bytes[indent + 1] == 0x20 || bytes[indent + 1] == 0x09)
            if indent > keyIndent || (listContinues && indent == keyIndent && isListItem) { return true }
            self.keyIndent = nil
            listContinues = false
            return false
        }

        /// The label of a PEM or armoured block is the key that names it.
        private static func marksPrivateKey(_ line: String, _ boundary: String) -> Bool {
            line.contains(boundary) && line.contains("PRIVATE KEY")
        }
    }

    /// Replaces what stands between "://" and the last "@" of the same token.
    private static func withoutUserInfo(_ line: String) -> String {
        var remaining = Substring(line)
        var result = ""
        while let scheme = remaining.range(of: "://") {
            result += String(remaining[..<scheme.upperBound])
            remaining = remaining[scheme.upperBound...]
            let token = remaining.prefix { !userInfoTerminators.contains($0) }
            if let at = token.lastIndex(of: "@") {
                result += replacement
                remaining = remaining[at...]
            }
        }
        return result + String(remaining)
    }

    /// The offset of the value that follows the first sensitive key, or nil when
    /// the line has none.
    private static func valueStart(in line: [UInt8]) -> Int? {
        var index = 0
        var isFirstKey = true
        var takesSpacedValues = false
        while index < line.count {
            guard isKeyByte(line[index]) else {
                index += 1
                continue
            }
            var end = index
            while end < line.count, isKeyByte(line[end]) { end += 1 }
            let keyWords = words(of: line[index..<end])
            let name = keyWords.joined()
            let isLongName = sensitiveNames.contains { name.contains($0) }
            if isFirstKey { takesSpacedValues = isLongName || spacedLineWords.contains(name) }
            if isLongName || keyWords.contains(where: { sensitiveWords.contains($0) }),
               let start = separatorEnd(
                   in: line, after: end, spaced: takesSpacedValues || line[index] == 0x2D
               )
            {
                return start
            }
            isFirstKey = false
            index = end
        }
        return nil
    }

    private static func separatorEnd(in line: [UInt8], after end: Int, spaced: Bool) -> Int? {
        var index = end
        // A subscript belongs to the key.
        if index < line.count, line[index] == 0x5B, let close = line[index...].firstIndex(of: 0x5D) {
            index = close + 1
        }
        // A closing quote or bracket of the key, then any space.
        while index < line.count, [0x22, 0x27, 0x5D, 0x60, 0x20, 0x09].contains(line[index]) { index += 1 }
        guard index < line.count else { return nil }
        // "+=", "?=", "|=", "-=" and the arrow "->".
        if index + 1 < line.count, [0x2B, 0x2D, 0x3F, 0x7C].contains(line[index]),
           [0x3D, 0x3E].contains(line[index + 1])
        {
            return index + 2
        }
        // ":" "=" and the angle brackets of a property list or XML element.
        if [0x3A, 0x3C, 0x3D, 0x3E].contains(line[index]) { return index + 1 }
        return spaced && index > end ? index : nil
    }

    private static func holdsNoValue(_ value: ArraySlice<UInt8>) -> Bool {
        let text = value.filter { ![0x20, 0x09, 0x22, 0x27].contains($0) }
        return text.isEmpty || text == Array("/key>".utf8)
    }

    private static func isKeyByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x2D, 0x2E: true
        default: false
        }
    }

    /// The lower-case words of a key, split at punctuation and at a capital
    /// that follows a small letter or a digit.
    private static func words(of key: ArraySlice<UInt8>) -> [String] {
        var words: [String] = []
        var word = ""
        var previousEndsWord = false
        for byte in key {
            let isCapital = (0x41...0x5A).contains(byte)
            let isSmall = (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
            if (isCapital && previousEndsWord) || !(isCapital || isSmall), !word.isEmpty {
                words.append(word)
                word = ""
            }
            if isCapital { word.unicodeScalars.append(Unicode.Scalar(byte + 32)) }
            if isSmall { word.unicodeScalars.append(Unicode.Scalar(byte)) }
            previousEndsWord = isSmall
        }
        if !word.isEmpty { words.append(word) }
        return words
    }
}
