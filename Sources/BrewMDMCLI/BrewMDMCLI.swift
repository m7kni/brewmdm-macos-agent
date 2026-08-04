import BrewMDMXPC

public enum BrewMDMCLICommand: Equatable, Sendable {
    case status

    public static func parse(arguments: [String]) throws -> Self {
        guard arguments == ["status"] else {
            throw BrewMDMCLIError.invalidInvocation
        }
        return .status
    }
}

public enum BrewMDMCLIError: Error, Equatable, Sendable {
    case invalidInvocation
}

public enum BrewMDMCLIResult: Equatable, Sendable {
    case available
    case denied
    case unavailable
    case invalidInvocation
}

public struct BrewMDMCLI: Sendable {
    private let client: any BrewMDMRootHelperStatusRequesting

    public init(client: any BrewMDMRootHelperStatusRequesting) {
        self.client = client
    }

    public func run(arguments: [String]) async -> BrewMDMCLIResult {
        guard (try? BrewMDMCLICommand.parse(arguments: arguments)) == .status else {
            return .invalidInvocation
        }
        do {
            return try await client.status() == .available ? .available : .denied
        } catch {
            return .unavailable
        }
    }
}
