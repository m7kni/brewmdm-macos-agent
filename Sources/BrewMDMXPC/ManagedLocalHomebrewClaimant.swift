import BrewMDMProtocol
import Darwin
import Foundation

/// This account name is for protected device-local audit only, not a reply or receipt.
package struct ManagedLocalHomebrewClaimant: Equatable, Sendable {
    package let uid: UInt32
    package let auditSessionID: Int32
    package let shortName: String

    struct Account: Sendable {
        let uid: UInt32
        let shortName: String
    }

    static func resolve(
        peer: BrewMDMTrustedPeerIdentity,
        cliAuthorized: Bool,
        serviceUID: UInt32,
        lookup: (UInt32) -> Account?
    ) -> Self? {
        let uid = peer.effectiveUserIdentifier
        let session = peer.auditSessionIdentifier
        let uidRange = UInt64(CatalogueLimitsV1.localUserUIDMinimum)...UInt64(CatalogueLimitsV1.localUserUIDMaximum)
        let sessionRange = Int64(CatalogueLimitsV1.localUserAuditSessionIDMinimum)...Int64(CatalogueLimitsV1.localUserAuditSessionIDMaximum)
        guard cliAuthorized, uid != 0, uid != serviceUID, uidRange.contains(UInt64(uid)),
              sessionRange.contains(Int64(session)),
              let account = lookup(uid), account.uid == uid,
              account.shortName.lowercased() != "brewmdm",
              !account.shortName.isEmpty, account.shortName.utf8.count <= 255,
              account.shortName.unicodeScalars.allSatisfy({
                  !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
              })
        else { return nil }
        return Self(uid: uid, auditSessionID: session, shortName: account.shortName)
    }

    static func account(for uid: UInt32) -> Account? {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var scratch = [CChar](repeating: 0, count: 16 * 1024)
        return scratch.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress,
                  getpwuid_r(uid, &entry, base, buffer.count, &result) == 0,
                  result != nil, let name = entry.pw_name,
                  UInt(bitPattern: name) >= UInt(bitPattern: base)
            else { return nil }
            let offset = UInt(bitPattern: name) - UInt(bitPattern: base)
            guard offset < UInt(buffer.count) else { return nil }
            let bytes = buffer[Int(offset)...].prefix(256).prefix { $0 != 0 }
            guard bytes.count < 256, Int(offset) + bytes.count < buffer.count,
                  let shortName = String(bytes: bytes.map { UInt8(bitPattern: $0) }, encoding: .utf8)
            else { return nil }
            return Account(uid: entry.pw_uid, shortName: shortName)
        }
    }
}
