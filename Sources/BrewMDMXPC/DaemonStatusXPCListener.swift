import Darwin
import Foundation
import Security

protocol BrewMDMDaemonStatusPeerIdentitySourcing: Sendable {
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity
}

protocol BrewMDMDaemonMutationPeerAuthorizing: Sendable {
    func permitsMutation(for connection: NSXPCConnection) -> Bool
}

protocol BrewMDMDaemonStatusPeerAuditTokenSourcing: Sendable {
    func auditToken(for connection: NSXPCConnection) -> Data?
}

struct BrewMDMSystemDaemonStatusPeerAuditTokenSource:
    BrewMDMDaemonStatusPeerAuditTokenSourcing
{
    func auditToken(for connection: NSXPCConnection) -> Data? {
        guard connection.responds(to: NSSelectorFromString("auditToken")),
              let value = connection.value(forKey: "auditToken") as? NSValue
        else {
            return nil
        }
        var size = 0
        _ = NSGetSizeAndAlignment(value.objCType, &size, nil)
        guard size == MemoryLayout<audit_token_t>.size else {
            return nil
        }
        var token = audit_token_t()
        value.getValue(&token, size: MemoryLayout<audit_token_t>.size)
        let data = withUnsafeBytes(of: &token) { Data($0) }
        guard data.count == MemoryLayout<audit_token_t>.size,
              data.contains(where: { $0 != 0 })
        else {
            return nil
        }
        return data
    }
}

struct BrewMDMSystemDaemonMutationPeerAuthorizer:
    BrewMDMDaemonMutationPeerAuthorizing
{
    let designatedRequirement: String
    let auditTokenSource: any BrewMDMDaemonStatusPeerAuditTokenSourcing

    init(
        identity: BrewMDMCodeSigningIdentity,
        auditTokenSource: any BrewMDMDaemonStatusPeerAuditTokenSourcing =
            BrewMDMSystemDaemonStatusPeerAuditTokenSource()
    ) {
        self.designatedRequirement = identity.designatedRequirement
        self.auditTokenSource = auditTokenSource
    }

    init(
        designatedRequirement: String,
        auditTokenSource: any BrewMDMDaemonStatusPeerAuditTokenSourcing =
            BrewMDMSystemDaemonStatusPeerAuditTokenSource()
    ) {
        self.designatedRequirement = designatedRequirement
        self.auditTokenSource = auditTokenSource
    }

    func permitsMutation(for connection: NSXPCConnection) -> Bool {
        guard let auditTokenData = auditTokenSource.auditToken(for: connection),
              auditTokenData.count == MemoryLayout<audit_token_t>.size,
              auditTokenData.contains(where: { $0 != 0 })
        else {
            return false
        }
        let attributes = [
            kSecGuestAttributeAudit: auditTokenData as CFData,
        ] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guest)
                == errSecSuccess,
              let guest
        else {
            return false
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
                designatedRequirement as CFString,
                SecCSFlags(),
                &requirement
              ) == errSecSuccess,
              let requirement
        else {
            return false
        }
        return SecCodeCheckValidity(guest, SecCSFlags(), requirement) == errSecSuccess
    }
}

private struct BrewMDMDenyDaemonMutationPeerAuthorizer:
    BrewMDMDaemonMutationPeerAuthorizing
{
    func permitsMutation(for _: NSXPCConnection) -> Bool { false }
}

/// The signed BrewMDM CLI, run by an ordinary local account, may forward a
/// managed `brew` command (macos-agent #440). Both the code signature and the
/// kernel's peer credentials must agree; root, the service account and an
/// account the directory cannot resolve are refused.
private struct BrewMDMLocalHomebrewPeerAuthorizer: BrewMDMDaemonMutationPeerAuthorizing {
    let signature: BrewMDMSystemDaemonMutationPeerAuthorizer
    let peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing
    let serviceUID: UInt32

    func permitsMutation(for connection: NSXPCConnection) -> Bool {
        guard signature.permitsMutation(for: connection) else { return false }
        return ManagedLocalHomebrewClaimant.resolve(
            peer: peerIdentitySource.identity(for: connection),
            cliAuthorized: true,
            serviceUID: serviceUID,
            lookup: ManagedLocalHomebrewClaimant.account(for:)
        ) != nil
    }
}

private struct BrewMDMSystemDaemonStatusPeerIdentitySource:
    BrewMDMDaemonStatusPeerIdentitySourcing
{
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity {
        BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: connection.effectiveUserIdentifier,
            effectiveGroupIdentifier: connection.effectiveGroupIdentifier,
            processIdentifier: connection.processIdentifier,
            auditSessionIdentifier: connection.auditSessionIdentifier
        )
    }
}

public final class BrewMDMDaemonStatusListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing
    private let mutationPeerAuthorizer: any BrewMDMDaemonMutationPeerAuthorizing
    private let localHomebrewPeerAuthorizer: any BrewMDMDaemonMutationPeerAuthorizing
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity, Bool, Bool) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            mutationPeerAuthorizer: BrewMDMDenyDaemonMutationPeerAuthorizer(),
            localHomebrewPeerAuthorizer: BrewMDMDenyDaemonMutationPeerAuthorizer(),
            exportedObject: { peer, _, _ in exportedObject(peer) }
        )
    }

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        mutationClientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            mutationPeerAuthorizer: BrewMDMSystemDaemonMutationPeerAuthorizer(
                identity: mutationClientIdentity
            ),
            localHomebrewPeerAuthorizer: BrewMDMDenyDaemonMutationPeerAuthorizer(),
            exportedObject: { peer, permitsMutation, _ in exportedObject(peer, permitsMutation) }
        )
    }

    /// The daemon's composition: the companion may submit catalogue requests
    /// and the signed CLI may forward a managed local `brew` command. Each
    /// permission is decided separately from the accepted connection.
    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        mutationClientIdentity: BrewMDMCodeSigningIdentity,
        localHomebrewClientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool, Bool) -> AnyObject
    ) {
        let peerIdentitySource = BrewMDMSystemDaemonStatusPeerIdentitySource()
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: peerIdentitySource,
            mutationPeerAuthorizer: BrewMDMSystemDaemonMutationPeerAuthorizer(
                identity: mutationClientIdentity
            ),
            localHomebrewPeerAuthorizer: BrewMDMLocalHomebrewPeerAuthorizer(
                signature: BrewMDMSystemDaemonMutationPeerAuthorizer(
                    identity: localHomebrewClientIdentity
                ),
                peerIdentitySource: peerIdentitySource,
                serviceUID: geteuid()
            ),
            exportedObject: exportedObject
        )
    }

    init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing,
        mutationPeerAuthorizer: any BrewMDMDaemonMutationPeerAuthorizing,
        localHomebrewPeerAuthorizer: any BrewMDMDaemonMutationPeerAuthorizing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool, Bool) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName.rawValue)
        self.peerIdentitySource = peerIdentitySource
        self.mutationPeerAuthorizer = mutationPeerAuthorizer
        self.localHomebrewPeerAuthorizer = localHomebrewPeerAuthorizer
        self.exportedObject = exportedObject
        super.init()
        listener.setConnectionCodeSigningRequirement(clientIdentities.designatedRequirement)
        listener.delegate = self
    }

    public func activate() {
        listener.activate()
    }

    public func listener(
        _: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        let peer = peerIdentitySource.identity(for: connection)
        let permitsMutation = mutationPeerAuthorizer.permitsMutation(for: connection)
        let permitsLocalHomebrew = localHomebrewPeerAuthorizer.permitsMutation(for: connection)
        connection.exportedInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
        connection.exportedObject = exportedObject(peer, permitsMutation, permitsLocalHomebrew)
        connection.activate()
        return true
    }
}
