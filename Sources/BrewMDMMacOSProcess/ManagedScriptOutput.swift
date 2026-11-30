import Foundation

/// Keeps the first `limit` bytes of one stream and discards the rest. A script
/// that exceeds the bound runs on; its output is reported as truncated.
struct ManagedScriptOutputCapture: Sendable {
    private let limit: Int
    private var bytes: [UInt8] = []
    private var truncated = false

    init(limit: Int) {
        self.limit = limit
    }

    mutating func append(_ chunk: UnsafeRawBufferPointer) {
        let accepted = min(chunk.count, limit - bytes.count)
        if accepted < chunk.count { truncated = true }
        bytes.append(contentsOf: chunk.prefix(accepted))
    }

    /// The reportable text: valid UTF-8 with no control characters, masked by
    /// key, and still within the bound after both. Raw bytes never leave here.
    func finish() -> ManagedScriptOutput {
        let masked = ManagedScriptOutputMask.masked(Self.printable(bytes))
        guard masked.utf8.count > limit else {
            return ManagedScriptOutput(text: masked, truncated: truncated)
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

    private static func printable(_ bytes: [UInt8]) -> String {
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        var text = ""
        var previousWasReturn = false
        while true {
            let scalar: Unicode.Scalar
            switch decoder.decode(&iterator) {
            case .scalarValue(let value): scalar = value
            case .error: scalar = "\u{FFFD}"
            case .emptyInput: return text
            }
            let isReturn = scalar == "\r"
            switch scalar.value {
            case 0x0D:
                text.unicodeScalars.append("\n")
            case 0x0A:
                // A carriage return and line feed pair is one line break.
                if !previousWasReturn { text.unicodeScalars.append("\n") }
            case 0x09, 0x20...0x7E, 0xA0...:
                text.unicodeScalars.append(scalar)
            default:
                text.unicodeScalars.append("\u{FFFD}")
            }
            previousWasReturn = isReturn
        }
    }
}

/// Masks secrets by the key that names them, never by matching inside a value.
/// From a sensitive key onwards the rest of the line is replaced, whatever its
/// shape, and so are the lines that continue that value. It is conservative: a
/// harmless value under a sensitive key is masked too.
package enum ManagedScriptOutputMask {
    package static let replacement = "[REDACTED]"

    private static let sensitiveNames = [
        "password", "passwd", "passphrase", "passcode", "secret", "token", "credential",
        "authorization", "bearer", "cookie", "apikey", "accesskey", "privatekey", "signingkey",
        "recoverykey", "encryptionkey",
    ]

    package static func masked(_ text: String) -> String {
        var state = MaskState()
        return text.unicodeScalars
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { state.masked(String($0)) }
            .joined(separator: "\n")
    }

    private struct MaskState {
        /// Lines indented deeper than this continue the masked value.
        private var continuationIndent: Int?
        /// The key's line held no value, so the next line with text is it.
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

            if expectsValue {
                expectsValue = false
                return ManagedScriptOutputMask.replacement
            }
            if let outer = continuationIndent {
                if indent > outer { return ManagedScriptOutputMask.replacement }
                continuationIndent = nil
            }
            if let valueStart = ManagedScriptOutputMask.valueStart(in: bytes) {
                continuationIndent = indent
                let value = bytes[valueStart...]
                expectsValue = ManagedScriptOutputMask.holdsNoValue(value)
                if expectsValue { return line }
                var kept = String()
                // The kept prefix ends at an ASCII separator, so it is whole
                // characters.
                for scalar in line.unicodeScalars.prefix(while: prefixLimit(valueStart)) {
                    kept.unicodeScalars.append(scalar)
                }
                return kept + ManagedScriptOutputMask.replacement
            }
            return startsPrivateKey ? ManagedScriptOutputMask.replacement : line
        }

        /// The label of a PEM or armoured block is the key that names it.
        private static func marksPrivateKey(_ line: String, _ boundary: String) -> Bool {
            line.contains(boundary) && line.contains("PRIVATE KEY")
        }

        private func prefixLimit(_ byteCount: Int) -> (Unicode.Scalar) -> Bool {
            var used = 0
            return { scalar in
                used += UTF8.width(scalar)
                return used <= byteCount
            }
        }
    }

    /// The offset just past the separator that follows the first sensitive
    /// key, or nil when the line has none.
    private static func valueStart(in line: [UInt8]) -> Int? {
        var index = 0
        while index < line.count {
            guard isKeyByte(line[index]) else {
                index += 1
                continue
            }
            var end = index
            while end < line.count, isKeyByte(line[end]) { end += 1 }
            if isSensitive(line[index..<end]),
               let start = separatorEnd(in: line, after: end, isOption: line[index] == 0x2D)
            {
                return start
            }
            index = end
        }
        return nil
    }

    private static func separatorEnd(in line: [UInt8], after end: Int, isOption: Bool) -> Int? {
        var index = end
        // A closing quote or bracket of the key, then any space.
        while index < line.count, [0x22, 0x27, 0x5D, 0x60, 0x20, 0x09].contains(line[index]) { index += 1 }
        guard index < line.count else { return nil }
        // ":" "=" and the angle brackets of a property list or XML element.
        if [0x3A, 0x3D, 0x3C, 0x3E].contains(line[index]) { return index + 1 }
        // A command-line option separated from its value by a space.
        return isOption && index > end ? index : nil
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

    private static func isSensitive(_ key: ArraySlice<UInt8>) -> Bool {
        var name = ""
        for byte in key {
            switch byte {
            case 0x41...0x5A: name.unicodeScalars.append(Unicode.Scalar(byte + 32))
            case 0x30...0x39, 0x61...0x7A: name.unicodeScalars.append(Unicode.Scalar(byte))
            default: continue
            }
        }
        return sensitiveNames.contains { name.contains($0) }
    }
}
