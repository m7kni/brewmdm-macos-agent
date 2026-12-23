import Darwin

/// Lends strings to a C call as a null-terminated array.
package func withManagedScriptCStrings<Result>(
    _ strings: [String],
    body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    let pointers = strings.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    var terminated = pointers + [nil]
    return terminated.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
