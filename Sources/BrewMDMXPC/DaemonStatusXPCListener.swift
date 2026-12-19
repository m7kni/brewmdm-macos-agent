import Darwin
import Foundation
import Security

struct DaemonStatusPeerPolicy: Sendable {
    enum Role: Equatable, Sendable {
        case readOnly
        case companion
        case cli
    }

    let allowedClients: String
    let companion: String?
    let cli: String?

    // A PID lookup can race with process exit and reuse. Its only purpose is
    // to select which requirement XPC must enforce on the actual sender.
    var matchesCandidate: @Sendable (pid_t, String) -> Bool = { pid, candidate in
        guard pid > 0 else { return false }
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guest)
                == errSecSuccess,
              let guest,
              let requirement = DaemonStatusPeerPolicy.compile(candidate)
        else { return false }
        return SecCodeCheckValidity(guest, SecCSFlags(), requirement) == errSecSuccess
    }

    // The signed CLI can forward local commands only for a resolved ordinary
    // account. The kernel supplies these credentials on the accepted connection.
    var allowsLocalHomebrew: @Sendable (BrewMDMTrustedPeerIdentity) -> Bool = { peer in
        ManagedLocalHomebrewClaimant.resolve(
            peer: peer,
            cliAuthorized: true,
            serviceUID: geteuid(),
            lookup: ManagedLocalHomebrewClaimant.account(for:)
        ) != nil
    }

    private static func compile(_ text: String) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement)
                == errSecSuccess
        else { return nil }
        return requirement
    }

    func admission(for peer: BrewMDMTrustedPeerIdentity) -> (role: Role, requirement: String)? {
        let appMatch = companion.flatMap { matchesCandidate(peer.processIdentifier, $0) ? $0 : nil }
        let cliMatch = cli.flatMap { matchesCandidate(peer.processIdentifier, $0) ? $0 : nil }
        let role: Role
        let requirement: String
        switch (appMatch, cliMatch) {
        case (.some, .some):
            return nil
        case (let app?, nil):
            role = .companion
            requirement = "(\(allowedClients)) and (\(app))"
        case (nil, let commandLine?):
            role = allowsLocalHomebrew(peer) ? .cli : .readOnly
            requirement = "(\(allowedClients)) and (\(commandLine))"
        case (nil, nil):
            role = .readOnly
            requirement = allowedClients
        }
        // Foundation treats an invalid requirement string as a fatal error.
        guard Self.compile(requirement) != nil else { return nil }
        return (role, requirement)
    }
}

public final class BrewMDMDaemonStatusListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let policy: DaemonStatusPeerPolicy
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity, Bool, Bool) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            listener: NSXPCListener(machServiceName: machServiceName.rawValue),
            policy: DaemonStatusPeerPolicy(
                allowedClients: clientIdentities.designatedRequirement,
                companion: nil,
                cli: nil
            ),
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
            listener: NSXPCListener(machServiceName: machServiceName.rawValue),
            policy: DaemonStatusPeerPolicy(
                allowedClients: clientIdentities.designatedRequirement,
                companion: mutationClientIdentity.designatedRequirement,
                cli: nil
            ),
            exportedObject: { peer, permitsMutation, _ in exportedObject(peer, permitsMutation) }
        )
    }

    /// The daemon's composition: the companion may submit catalogue requests
    /// and the signed CLI may forward a managed local `brew` command. Each
    /// connection can carry at most one of these permissions.
    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        mutationClientIdentity: BrewMDMCodeSigningIdentity,
        localHomebrewClientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool, Bool) -> AnyObject
    ) {
        self.init(
            listener: NSXPCListener(machServiceName: machServiceName.rawValue),
            policy: DaemonStatusPeerPolicy(
                allowedClients: clientIdentities.designatedRequirement,
                companion: mutationClientIdentity.designatedRequirement,
                cli: localHomebrewClientIdentity.designatedRequirement
            ),
            exportedObject: exportedObject
        )
    }

    init(
        listener: NSXPCListener,
        policy: DaemonStatusPeerPolicy,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool, Bool) -> AnyObject
    ) {
        self.listener = listener
        self.policy = policy
        self.exportedObject = exportedObject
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
        let peer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: connection.effectiveUserIdentifier,
            effectiveGroupIdentifier: connection.effectiveGroupIdentifier,
            processIdentifier: connection.processIdentifier,
            auditSessionIdentifier: connection.auditSessionIdentifier
        )
        guard let admission = policy.admission(for: peer) else { return false }
        // Install one requirement before activation. XPC checks every incoming
        // message against the allowlist and the selected role before dispatch.
        connection.setCodeSigningRequirement(admission.requirement)
        connection.exportedInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
        connection.exportedObject = exportedObject(peer, admission.role == .companion, admission.role == .cli)
        connection.activate()
        return true
    }
}
