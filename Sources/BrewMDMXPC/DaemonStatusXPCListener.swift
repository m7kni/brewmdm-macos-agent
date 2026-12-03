import Foundation
import Security

protocol BrewMDMDaemonStatusPeerIdentitySourcing: Sendable {
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity
}

private struct BrewMDMCompanionRequirementSelector {
    let identity: BrewMDMCodeSigningIdentity

    // This lookup selects a requirement, not a peer identity. A stale or wrong
    // PID can only pick the wrong branch; Foundation enforces its requirement.
    func selectsCompanion(for connection: NSXPCConnection) -> Bool {
        guard connection.processIdentifier > 0 else { return false }
        let attributes = [
            kSecGuestAttributePid: NSNumber(value: connection.processIdentifier),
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
                identity.designatedRequirement as CFString,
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
    private struct ExportedServices {
        let makeNotices: (@Sendable (BrewMDMDaemonNoticePeer) -> any BrewMDMDaemonNoticeServing)?
        let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> AnyObject
    }

    private let listener: NSXPCListener
    private let peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing
    private let clientRequirement: String
    private let companionSelector: BrewMDMCompanionRequirementSelector?
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> AnyObject
    private let makeNotices: (@Sendable (BrewMDMDaemonNoticePeer) -> any BrewMDMDaemonNoticeServing)?

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            mutationClientIdentity: nil,
            exportedServices: .init(
                makeNotices: nil,
                exportedObject: { peer, _ in exportedObject(peer) }
            )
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
            mutationClientIdentity: mutationClientIdentity,
            exportedServices: .init(
                makeNotices: nil,
                exportedObject: exportedObject
            )
        )
    }

    package convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        mutationClientIdentity: BrewMDMCodeSigningIdentity,
        makeNotices: @escaping @Sendable (BrewMDMDaemonNoticePeer) -> any BrewMDMDaemonNoticeServing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> BrewMDMDaemonStatusService
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            mutationClientIdentity: mutationClientIdentity,
            exportedServices: .init(
                makeNotices: makeNotices,
                exportedObject: { exportedObject($0, $1) }
            )
        )
    }

    private init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing,
        mutationClientIdentity: BrewMDMCodeSigningIdentity?,
        exportedServices: ExportedServices
    ) {
        listener = NSXPCListener(machServiceName: machServiceName.rawValue)
        self.peerIdentitySource = peerIdentitySource
        clientRequirement = clientIdentities.designatedRequirement
        if let identity = mutationClientIdentity,
           identity.teamIdentifier == clientIdentities.teamIdentifier,
           clientIdentities.bundleIdentifiers.contains(identity.bundleIdentifier) {
            companionSelector = BrewMDMCompanionRequirementSelector(identity: identity)
        } else {
            companionSelector = nil
        }
        self.exportedObject = exportedServices.exportedObject
        self.makeNotices = exportedServices.makeNotices
        super.init()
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
        let companion = companionSelector.flatMap { selector in
            selector.selectsCompanion(for: connection) ? selector.identity : nil
        }
        // Install exactly one requirement, on the accepted connection before
        // activation. The broad branch never exports the private selectors.
        connection.setCodeSigningRequirement(companion?.designatedRequirement ?? clientRequirement)
        let service = exportedObject(peer, companion != nil)
        if companion != nil, let makeNotices, let status = service as? BrewMDMDaemonStatusService,
           let noticePeer = BrewMDMDaemonNoticePeer(connection: connection, identity: peer) {
            let notices = makeNotices(noticePeer)
            status.noticePeer = noticePeer
            status.noticeOwner = notices
            connection.interruptionHandler = {
                notices.close()
                noticePeer.invalidate()
            }
            connection.invalidationHandler = { notices.close() }
            connection.exportedInterface = NSXPCInterface(with: BrewMDMDaemonNoticesXPCProtocol.self)
        } else {
            connection.exportedInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
        }
        connection.exportedObject = service
        connection.activate()
        return true
    }
}
