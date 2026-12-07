import BrewMDMProtocol
import CoreFoundation
import Foundation

public enum BrewMDMDaemonCatalogueClientError: Error, Equatable, Sendable {
  case connectionUnavailable
  case replyMismatch
  case invalidReply
  case denied
  case unavailable(BrewMDMDaemonCatalogueFailureReason)
}

public enum BrewMDMDaemonCatalogueFailureReason: Equatable, Sendable {
  case httpStatus(Int)
  case transportFailure
  case invalidResponse

  public init?(httpStatusCode: Int) {
    guard (100...599).contains(httpStatusCode) else { return nil }
    self = .httpStatus(httpStatusCode)
  }
}

public struct BrewMDMDaemonCatalogueSnapshot: Equatable, Sendable {
  public let entries: [CatalogueEntryV1]
  public let requests: [CatalogueRequestV1]
  public let justificationUTF8BytesMaximum: UInt64

  public init(
    entries: [CatalogueEntryV1],
    requests: [CatalogueRequestV1],
    justificationUTF8BytesMaximum: UInt64
  ) throws {
    guard entries.count <= Int(CatalogueLimitsV1.pageSizeMaximum),
      requests.count <= Int(CatalogueLimitsV1.pageSizeMaximum),
      entries.allSatisfy(CatalogueProtocolV1.valid),
      requests.allSatisfy(CatalogueProtocolV1.valid),
      justificationUTF8BytesMaximum
        == CatalogueLimitsV1.justificationUtf8BytesMaximum
    else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    self.entries = entries
    self.requests = requests
    self.justificationUTF8BytesMaximum = justificationUTF8BytesMaximum
  }
}

public struct BrewMDMDaemonCatalogueRequestSubmission: Equatable, Sendable {
  public let requestIdentifier: UUID
  public let packageKind: CataloguePackageKindV1
  public let packageIdentity: String
  public let justification: String
  public let localUser: BrewMDMLocalMacOSUser

  public init(
    requestIdentifier: UUID,
    packageKind: CataloguePackageKindV1,
    packageIdentity: String,
    justification: String,
    localUser: BrewMDMLocalMacOSUser
  ) {
    self.requestIdentifier = requestIdentifier
    self.packageKind = packageKind
    self.packageIdentity = packageIdentity
    self.justification = justification
    self.localUser = localUser
  }
}

public enum BrewMDMDaemonCataloguePayloadResult: Equatable, Sendable {
  case available(Data)
  case denied
  case unavailable(BrewMDMDaemonCatalogueFailureReason)
}

public protocol BrewMDMDaemonCatalogueSubmitting: Sendable {
  func catalogue(
    for localUser: BrewMDMLocalMacOSUser
  ) async -> BrewMDMDaemonCataloguePayloadResult

  func submitCatalogueRequest(
    _ submission: BrewMDMDaemonCatalogueRequestSubmission
  ) async -> BrewMDMDaemonCataloguePayloadResult
}

public protocol BrewMDMDaemonCatalogueRequesting: Sendable {
  func catalogue() async throws -> BrewMDMDaemonCatalogueSnapshot

  func requestCatalogueItem(
    packageKind: CataloguePackageKindV1,
    packageIdentity: String,
    justification: String
  ) async throws -> CatalogueRequestV1
}

public final class BrewMDMDaemonCatalogueXPCRequest: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID

  public init(requestIdentifier: UUID) {
    self.requestIdentifier = requestIdentifier
  }

  public required init?(coder: NSCoder) {
    guard
      let value = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?
    else {
      return nil
    }
    requestIdentifier = value
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
  }
}

public final class BrewMDMDaemonCatalogueRequestXPCRequest: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let packageKind: CataloguePackageKindV1
  public let packageIdentity: String
  public let justification: String

  public init(
    requestIdentifier: UUID,
    packageKind: CataloguePackageKindV1,
    packageIdentity: String,
    justification: String
  ) {
    self.requestIdentifier = requestIdentifier
    self.packageKind = packageKind
    self.packageIdentity = packageIdentity
    self.justification = justification
  }

  public required init?(coder: NSCoder) {
    guard
      let requestIdentifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?,
      let rawKind = coder.decodeObject(
        of: NSString.self,
        forKey: "packageKind"
      ) as String?,
      let packageKind = CataloguePackageKindV1(rawValue: rawKind),
      let packageIdentity = coder.decodeObject(
        of: NSString.self,
        forKey: "packageIdentity"
      ) as String?,
      let justification = coder.decodeObject(
        of: NSString.self,
        forKey: "justification"
      ) as String?,
      Self.valid(packageIdentity: packageIdentity, justification: justification)
    else {
      return nil
    }
    self.requestIdentifier = requestIdentifier
    self.packageKind = packageKind
    self.packageIdentity = packageIdentity
    self.justification = justification
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(packageKind.rawValue as NSString, forKey: "packageKind")
    coder.encode(packageIdentity as NSString, forKey: "packageIdentity")
    coder.encode(justification as NSString, forKey: "justification")
  }

  public static func valid(packageIdentity: String, justification: String) -> Bool {
    !packageIdentity.isEmpty
      && UInt64(packageIdentity.utf8.count) <= CommandLimitsV1.packageIdentityUtf8Bytes
      && !justification.isEmpty
      && UInt64(justification.utf8.count)
        <= CatalogueLimitsV1.justificationUtf8BytesMaximum
  }
}

public enum BrewMDMDaemonCatalogueXPCOutcome: String, Equatable, Sendable {
  case available
  case denied
  case unavailable
}

public final class BrewMDMDaemonCatalogueXPCReply: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let outcome: BrewMDMDaemonCatalogueXPCOutcome
  public let payload: Data?
  public let failureReason: BrewMDMDaemonCatalogueFailureReason?

  public init(
    requestIdentifier: UUID,
    outcome: BrewMDMDaemonCatalogueXPCOutcome,
    payload: Data?,
    failureReason: BrewMDMDaemonCatalogueFailureReason? = nil
  ) {
    self.requestIdentifier = requestIdentifier
    self.outcome = outcome
    self.payload = payload
    self.failureReason = failureReason
  }

  public required init?(coder: NSCoder) {
    guard
      let requestIdentifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?,
      let rawOutcome = coder.decodeObject(
        of: NSString.self,
        forKey: "outcome"
      ) as String?,
      let outcome = BrewMDMDaemonCatalogueXPCOutcome(rawValue: rawOutcome)
    else {
      return nil
    }
    let payload = coder.decodeObject(of: NSData.self, forKey: "payload") as Data?
    let failureReason = Self.decodeFailureReason(coder)
    guard (outcome == .available) == (payload != nil),
      payload.map({ $0.count <= Self.maximumPayloadBytes }) ?? true,
      (outcome == .unavailable) == (failureReason != nil)
    else { return nil }
    self.requestIdentifier = requestIdentifier
    self.outcome = outcome
    self.payload = payload
    self.failureReason = failureReason
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(outcome.rawValue as NSString, forKey: "outcome")
    coder.encode(payload as NSData?, forKey: "payload")
    switch failureReason {
    case .httpStatus(let statusCode):
      coder.encode("http-status" as NSString, forKey: "failureReason")
      coder.encode(statusCode, forKey: "failureHTTPStatusCode")
    case .transportFailure:
      coder.encode("transport-failure" as NSString, forKey: "failureReason")
    case .invalidResponse:
      coder.encode("invalid-response" as NSString, forKey: "failureReason")
    case nil:
      break
    }
  }

  private static let maximumPayloadBytes = max(
    BrewMDMManagedCataloguePayload.pageBytes,
    min(Int(CommandLimitsV1.ingressBytes), Int(OperationTransportLimitsV1.messageIngressBytes))
  )

  private static func decodeFailureReason(
    _ coder: NSCoder
  ) -> BrewMDMDaemonCatalogueFailureReason? {
    guard
      let rawReason = coder.decodeObject(
        of: NSString.self,
        forKey: "failureReason"
      ) as String?
    else {
      return nil
    }
    switch rawReason {
    case "http-status":
      let statusCode = coder.decodeInteger(forKey: "failureHTTPStatusCode")
      return BrewMDMDaemonCatalogueFailureReason(httpStatusCode: statusCode)
    case "transport-failure":
      return .transportFailure
    case "invalid-response":
      return .invalidResponse
    default:
      return nil
    }
  }
}

public enum BrewMDMDaemonCataloguePayloadDecoder {
  public static func snapshot(_ data: Data) throws -> BrewMDMDaemonCatalogueSnapshot {
    let root = try strictObject(data, keys: ["schemaVersion", "entries", "requests", "limits"])
    guard integer(root["schemaVersion"]) == 1,
      let entryValues = root["entries"] as? [Any],
      let requestValues = root["requests"] as? [Any],
      let limits = object(root["limits"], keys: ["justificationUtf8BytesMaximum"]),
      let justificationLimit = integer(limits["justificationUtf8BytesMaximum"]),
      entryValues.count <= Int(CatalogueLimitsV1.pageSizeMaximum),
      requestValues.count <= Int(CatalogueLimitsV1.pageSizeMaximum)
    else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    return try BrewMDMDaemonCatalogueSnapshot(
      entries: entryValues.map { try entry($0) },
      requests: requestValues.map { try request($0) },
      justificationUTF8BytesMaximum: justificationLimit
    )
  }

  public static func request(_ data: Data) throws -> CatalogueRequestV1 {
    let root = try strictObject(data, keys: ["schemaVersion", "request"])
    guard integer(root["schemaVersion"]) == 1 else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    return try request(root["request"] as Any)
  }

  private static func entry(_ value: Any) throws -> CatalogueEntryV1 {
    guard
      let value = object(
        value,
        keys: [
          "identity", "kind", "displayName", "description", "homepage",
          "availableVersion", "required", "selfInstallable",
          "selfInstallUnavailableReason",
        ]),
      let identity = value["identity"] as? String,
      let rawKind = value["kind"] as? String,
      let kind = CataloguePackageKindV1(rawValue: rawKind),
      let displayName = value["displayName"] as? String,
      let description = optionalString(value["description"]),
      let homepage = optionalString(value["homepage"]),
      let availableVersion = optionalString(value["availableVersion"]),
      let required = boolean(value["required"]),
      let selfInstallable = boolean(value["selfInstallable"]),
      let reason = optionalString(value["selfInstallUnavailableReason"])
    else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    let result = CatalogueEntryV1(
      identity: identity,
      kind: kind,
      displayName: displayName,
      description: description,
      homepage: homepage,
      availableVersion: availableVersion,
      required: required,
      selfInstallable: selfInstallable,
      selfInstallUnavailableReason: reason
    )
    guard CatalogueProtocolV1.valid(result) else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    return result
  }

  private static func request(_ value: Any) throws -> CatalogueRequestV1 {
    guard
      let value = object(
        value,
        keys: [
          "requestId", "kind", "identity", "creator", "justification", "state",
          "createdAt", "stateChangedAt", "stateChangedByUserId", "rejectionReason",
          "proposedPolicyRevisionId",
        ]),
      let requestID = value["requestId"] as? String,
      let rawKind = value["kind"] as? String,
      let kind = CataloguePackageKindV1(rawValue: rawKind),
      let identity = value["identity"] as? String,
      let creator = try creator(value["creator"] as Any),
      let justification = value["justification"] as? String,
      let rawState = value["state"] as? String,
      let state = CatalogueRequestStateV1(rawValue: rawState),
      let createdAt = integer(value["createdAt"]),
      let stateChangedAt = integer(value["stateChangedAt"]),
      let changedBy = optionalString(value["stateChangedByUserId"]),
      let rejection = optionalString(value["rejectionReason"]),
      let proposal = optionalString(value["proposedPolicyRevisionId"])
    else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    let result = CatalogueRequestV1(
      requestId: requestID,
      kind: kind,
      identity: identity,
      creator: creator,
      justification: justification,
      state: state,
      createdAt: createdAt,
      stateChangedAt: stateChangedAt,
      stateChangedByUserId: changedBy,
      rejectionReason: rejection,
      proposedPolicyRevisionId: proposal
    )
    guard CatalogueProtocolV1.valid(result) else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    return result
  }

  private static func creator(_ value: Any) throws -> CatalogueRequestCreatorV1? {
    guard let raw = value as? [String: Any], let kind = raw["kind"] as? String else {
      return nil
    }
    switch kind {
    case "console-user":
      guard Set(raw.keys) == ["kind", "userId"],
        let userID = raw["userId"] as? String
      else {
        return nil
      }
      return .consoleUser(userId: userID)
    case "device-self-service":
      guard Set(raw.keys) == ["kind", "deviceId", "localUser"],
        let deviceID = raw["deviceId"] as? String,
        let local = object(raw["localUser"], keys: ["kind", "uid", "auditSessionId"]),
        local["kind"] as? String == "local-macos-user",
        let uid = integer(local["uid"]),
        let audit = signedInteger(local["auditSessionId"])
      else {
        return nil
      }
      return .deviceSelfService(
        deviceId: deviceID,
        localUser: CatalogueLocalMacOSUserV1(
          uid: uid,
          auditSessionId: audit
        )
      )
    default:
      return nil
    }
  }

  private static func strictObject(
    _ data: Data,
    keys: Set<String>
  ) throws -> [String: Any] {
    guard let value = try? JSONSerialization.jsonObject(with: data),
      let result = object(value, keys: keys)
    else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    return result
  }

  private static func object(_ value: Any?, keys: Set<String>) -> [String: Any]? {
    guard let value = value as? [String: Any], Set(value.keys) == keys else {
      return nil
    }
    return value
  }

  private static func optionalString(_ value: Any?) -> String?? {
    if value is NSNull { return .some(nil) }
    guard let value = value as? String else { return nil }
    return .some(value)
  }

  private static func boolean(_ value: Any?) -> Bool? {
    guard let value = value as? NSNumber,
      CFGetTypeID(value) == CFBooleanGetTypeID()
    else {
      return nil
    }
    return value.boolValue
  }

  private static func integer(_ value: Any?) -> UInt64? {
    guard let value = value as? NSNumber,
      CFGetTypeID(value) != CFBooleanGetTypeID(),
      value.doubleValue >= 0,
      value.doubleValue.rounded(.towardZero) == value.doubleValue
    else {
      return nil
    }
    let result = value.uint64Value
    return Double(result) == value.doubleValue ? result : nil
  }

  private static func signedInteger(_ value: Any?) -> Int64? {
    guard let value = value as? NSNumber,
      CFGetTypeID(value) != CFBooleanGetTypeID(),
      value.doubleValue.rounded(.towardZero) == value.doubleValue
    else {
      return nil
    }
    let result = value.int64Value
    return Double(result) == value.doubleValue ? result : nil
  }
}

public enum BrewMDMDaemonCatalogueReplyValidator {
  public static func snapshot(
    _ reply: BrewMDMDaemonCatalogueXPCReply,
    for requestIdentifier: UUID
  ) throws -> BrewMDMDaemonCatalogueSnapshot {
    let payload = try payload(reply, for: requestIdentifier)
    return try BrewMDMDaemonCataloguePayloadDecoder.snapshot(payload)
  }

  public static func request(
    _ reply: BrewMDMDaemonCatalogueXPCReply,
    for requestIdentifier: UUID
  ) throws -> CatalogueRequestV1 {
    let payload = try payload(reply, for: requestIdentifier)
    return try BrewMDMDaemonCataloguePayloadDecoder.request(payload)
  }

  static func payload(
    _ reply: BrewMDMDaemonCatalogueXPCReply,
    for requestIdentifier: UUID
  ) throws -> Data {
    guard reply.requestIdentifier == requestIdentifier else {
      throw BrewMDMDaemonCatalogueClientError.replyMismatch
    }
    switch reply.outcome {
    case .available:
      guard let payload = reply.payload else {
        throw BrewMDMDaemonCatalogueClientError.invalidReply
      }
      return payload
    case .denied:
      throw BrewMDMDaemonCatalogueClientError.denied
    case .unavailable:
      guard let failureReason = reply.failureReason else {
        throw BrewMDMDaemonCatalogueClientError.invalidReply
      }
      throw BrewMDMDaemonCatalogueClientError.unavailable(failureReason)
    }
  }
}
