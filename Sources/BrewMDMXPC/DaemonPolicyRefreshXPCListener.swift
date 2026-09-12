import Foundation

public final class BrewMDMDaemonPolicyRefreshListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let performer: any BrewMDMDaemonPolicyRefreshPerforming

    public init(
        machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName,
        clientIdentity: BrewMDMCodeSigningIdentity,
        performer: any BrewMDMDaemonPolicyRefreshPerforming
    ) {
        listener = NSXPCListener(machServiceName: machServiceName.rawValue)
        self.performer = performer
        super.init()
        listener.setConnectionCodeSigningRequirement(clientIdentity.designatedRequirement)
        listener.delegate = self
    }

    public func activate() { listener.activate() }

    public func listener(
        _: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        connection.exportedInterface = NSXPCInterface(
            with: BrewMDMDaemonPolicyRefreshXPCProtocol.self
        )
        connection.exportedObject = BrewMDMDaemonPolicyRefreshXPCService(performer: performer)
        connection.activate()
        return true
    }
}
