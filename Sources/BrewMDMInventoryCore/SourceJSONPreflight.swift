import Foundation

enum SourceJSONPreflight {
  static func validate(_ data: Data) throws {
    guard String(data: data, encoding: .utf8) != nil else {
      throw HomebrewInventorySourceError.invalidUTF8
    }

    var parser = SourceJSONParser(bytes: Array(data))
    try parser.parseDocument()
  }
}

private struct SourceJSONParser {
  private static let maximumNestingDepth = 64
  private static let maximumNodes = 1_000_000
  private static let maximumStringUTF8Bytes = 1_048_576

  private let bytes: [UInt8]
  private var position = 0
  private var nodeCount = 0

  init(bytes: [UInt8]) {
    self.bytes = bytes
  }

  mutating func parseDocument() throws {
    skipWhitespace()
    try parseValue(containerDepth: 0)
    skipWhitespace()
    guard position == bytes.count else { throw invalidJSON() }
  }

  private mutating func parseValue(containerDepth: Int) throws {
    nodeCount += 1
    guard nodeCount <= Self.maximumNodes else {
      throw HomebrewInventorySourceError.limitExceeded
    }
    guard let byte = currentByte else { throw invalidJSON() }

    switch byte {
    case 0x7B: try parseObject(parentDepth: containerDepth)
    case 0x5B: try parseArray(parentDepth: containerDepth)
    case 0x22: _ = try parseString(collect: false)
    case 0x74: try consumeLiteral([0x74, 0x72, 0x75, 0x65])
    case 0x66: try consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
    case 0x6E: try consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
    case 0x2D, 0x30...0x39: try parseNumber()
    default: throw invalidJSON()
    }
  }

  private mutating func parseObject(parentDepth: Int) throws {
    let depth = parentDepth + 1
    guard depth <= Self.maximumNestingDepth else {
      throw HomebrewInventorySourceError.limitExceeded
    }
    position += 1
    skipWhitespace()
    if consume(0x7D) { return }

    var memberNames = Set<Data>()
    while true {
      guard currentByte == 0x22 else { throw invalidJSON() }
      let memberName = try parseString(collect: true)
      guard memberNames.insert(memberName).inserted else {
        throw HomebrewInventorySourceError.duplicateKey
      }
      skipWhitespace()
      guard consume(0x3A) else { throw invalidJSON() }
      skipWhitespace()
      try parseValue(containerDepth: depth)
      skipWhitespace()
      if consume(0x7D) { return }
      guard consume(0x2C) else { throw invalidJSON() }
      skipWhitespace()
    }
  }

  private mutating func parseArray(parentDepth: Int) throws {
    let depth = parentDepth + 1
    guard depth <= Self.maximumNestingDepth else {
      throw HomebrewInventorySourceError.limitExceeded
    }
    position += 1
    skipWhitespace()
    if consume(0x5D) { return }

    while true {
      try parseValue(containerDepth: depth)
      skipWhitespace()
      if consume(0x5D) { return }
      guard consume(0x2C) else { throw invalidJSON() }
      skipWhitespace()
    }
  }

  private mutating func parseString(collect: Bool) throws -> Data {
    guard consume(0x22) else { throw invalidJSON() }
    var result: [UInt8] = []
    var decodedByteCount = 0

    while let byte = currentByte {
      position += 1
      switch byte {
      case 0x22:
        return Data(result)
      case 0x00...0x1F:
        throw invalidJSON()
      case 0x5C:
        guard let escaped = currentByte else { throw invalidJSON() }
        position += 1
        switch escaped {
        case 0x22, 0x2F, 0x5C:
          decodedByteCount += 1
          if collect { result.append(escaped) }
        case 0x62:
          decodedByteCount += 1
          if collect { result.append(0x08) }
        case 0x66:
          decodedByteCount += 1
          if collect { result.append(0x0C) }
        case 0x6E:
          decodedByteCount += 1
          if collect { result.append(0x0A) }
        case 0x72:
          decodedByteCount += 1
          if collect { result.append(0x0D) }
        case 0x74:
          decodedByteCount += 1
          if collect { result.append(0x09) }
        case 0x75:
          decodedByteCount += try appendUnicodeEscape(to: &result, collect: collect)
        default:
          throw invalidJSON()
        }
      default:
        decodedByteCount += 1
        if collect { result.append(byte) }
      }
      guard decodedByteCount <= Self.maximumStringUTF8Bytes else {
        throw HomebrewInventorySourceError.limitExceeded
      }
    }
    throw invalidJSON()
  }

  private mutating func appendUnicodeEscape(
    to result: inout [UInt8],
    collect: Bool
  ) throws -> Int {
    let first = try parseHexQuad()
    let scalarValue: UInt32?
    if (0xD800...0xDBFF).contains(first) {
      let savedPosition = position
      if consume(0x5C), consume(0x75) {
        let second = try parseHexQuad()
        if (0xDC00...0xDFFF).contains(second) {
          scalarValue = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        } else {
          position = savedPosition
          scalarValue = nil
        }
      } else {
        position = savedPosition
        scalarValue = nil
      }
    } else if (0xDC00...0xDFFF).contains(first) {
      scalarValue = nil
    } else {
      scalarValue = first
    }

    if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
      let decoded = Array(String(scalar).utf8)
      if collect { result.append(contentsOf: decoded) }
      return decoded.count
    } else {
      if collect {
        result.append(0xFF)
        result.append(UInt8((first >> 8) & 0xFF))
        result.append(UInt8(first & 0xFF))
      }
      return 3
    }
  }

  private mutating func parseHexQuad() throws -> UInt32 {
    var value: UInt32 = 0
    for _ in 0..<4 {
      guard let byte = currentByte, let digit = hexValue(byte) else { throw invalidJSON() }
      position += 1
      value = (value << 4) | digit
    }
    return value
  }

  private func hexValue(_ byte: UInt8) -> UInt32? {
    switch byte {
    case 0x30...0x39: UInt32(byte - 0x30)
    case 0x41...0x46: UInt32(byte - 0x41 + 10)
    case 0x61...0x66: UInt32(byte - 0x61 + 10)
    default: nil
    }
  }

  private mutating func parseNumber() throws {
    if consume(0x2D), currentByte == nil { throw invalidJSON() }

    if consume(0x30) {
      if let byte = currentByte, (0x30...0x39).contains(byte) { throw invalidJSON() }
    } else {
      guard let byte = currentByte, (0x31...0x39).contains(byte) else {
        throw invalidJSON()
      }
      position += 1
      while let byte = currentByte, (0x30...0x39).contains(byte) { position += 1 }
    }

    if consume(0x2E) {
      guard let byte = currentByte, (0x30...0x39).contains(byte) else {
        throw invalidJSON()
      }
      while let byte = currentByte, (0x30...0x39).contains(byte) { position += 1 }
    }

    if currentByte == 0x65 || currentByte == 0x45 {
      position += 1
      if currentByte == 0x2B || currentByte == 0x2D { position += 1 }
      guard let byte = currentByte, (0x30...0x39).contains(byte) else {
        throw invalidJSON()
      }
      while let byte = currentByte, (0x30...0x39).contains(byte) { position += 1 }
    }
  }

  private mutating func consumeLiteral(_ literal: [UInt8]) throws {
    guard position + literal.count <= bytes.count,
      bytes[position..<(position + literal.count)].elementsEqual(literal)
    else {
      throw invalidJSON()
    }
    position += literal.count
  }

  private mutating func skipWhitespace() {
    while let byte = currentByte,
      byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    {
      position += 1
    }
  }

  private mutating func consume(_ byte: UInt8) -> Bool {
    guard currentByte == byte else { return false }
    position += 1
    return true
  }

  private var currentByte: UInt8? {
    position < bytes.count ? bytes[position] : nil
  }

  private func invalidJSON() -> HomebrewInventorySourceError {
    .invalidJSON
  }
}
