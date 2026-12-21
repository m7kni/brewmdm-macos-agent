import Darwin
import Foundation
import OpenDirectory

// Entry point for the disposable hosted workflow only. No configurable identity or home.
@main
struct ServiceAccountRemovalQualification {
    private static let account = "brewmdm"
    private static let home = "/private/var/db/brewmdm"
    private static let residualGroupID: gid_t = 49_123

    private enum Scenario: String {
        case clean
        case groupOnly = "group-only"
    }

    private enum Failure: String, Error {
        case invalidInvocation
        case directoryLookup
        case posixLookup
        case homeLookup
        case unexpectedInitialState
        case creationNotFresh
        case groupIDInUse
        case unexpectedFixture
        case notAbsent
    }

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        #if FRESH_POSIX_READBACK
        if let status = BrewMDMServiceAccountPOSIXReadback.runChildIfRequested(arguments: arguments) {
            exit(status)
        }
        #endif

        guard geteuid() == 0,
              ProcessInfo.processInfo.environment["QUALIFICATION_RUNNER"] == "github-hosted",
              arguments.count >= 2, let scenario = Scenario(rawValue: arguments[1]) else {
            print("::error::Hosted qualification invocation refused")
            exit(1)
        }
        do {
            switch (arguments[0], arguments.count) {
            case ("prepare", 2): try prepare(scenario)
            case ("measure", 2): try measure(scenario)
            case ("remove", 2): try remove(scenario)
            case ("verify", 3): try verifyAbsence(identifiers: arguments[2], scenario: scenario)
            default: throw Failure.invalidInvocation
            }
        } catch let failure as BrewMDMServiceAccountLifecycleError {
            // Distinguish an actual removal error from setup or compilation failure.
            print("::error::\(scenario.rawValue) \(arguments[0]) failed: \(failure)")
            exit(1)
        } catch let failure as Failure {
            print("::error::\(scenario.rawValue) qualification failed: \(failure.rawValue)")
            exit(1)
        } catch {
            // Do not print NSError's directory payload or paths.
            print("::error::\(scenario.rawValue) qualification failed: systemError")
            exit(1)
        }
    }

    private static func makeSystem() throws -> DarwinBrewMDMServiceAccountSystem {
        #if FRESH_POSIX_READBACK
        try DarwinBrewMDMServiceAccountSystem(installerExecutable: URL(fileURLWithPath: CommandLine.arguments[0]))
        #else
        try DarwinBrewMDMServiceAccountSystem()
        #endif
    }

    private static func remove(_ scenario: Scenario) throws {
        let system = try makeSystem()
        switch scenario {
        case .clean:
            try system.removeBrewMDMServiceAccountIfExact()
        case .groupOnly:
            // The installer resumes an interrupted removal in one process: it
            // inspects the partial account, removes the leftover group, then
            // ensures a fresh account. Remove that account again so the final
            // absence check still holds.
            guard try system.inspectBrewMDMServiceAccount() == .teardownInProgress else { throw Failure.unexpectedFixture }
            try system.removeBrewMDMServiceAccountIfExact()
            guard try BrewMDMServiceAccountLifecycle(system: system).ensure()?.ownsWholeAccount == true else {
                throw Failure.creationNotFresh
            }
            guard try system.inspectBrewMDMServiceAccount() == .exact else { throw Failure.unexpectedFixture }
            try system.removeBrewMDMServiceAccountIfExact()
        }
    }

    private static func prepare(_ scenario: Scenario) throws {
        guard try directoryUsers().isEmpty, try directoryGroups().isEmpty,
              try lookup({ getpwnam(account) }) == nil,
              try lookup({ getgrnam(account) }) == nil,
              try homeStat() == nil else { throw Failure.unexpectedInitialState }
        print("Initial local directory, POSIX and home are absent")
        switch scenario {
        case .clean:
            let lifecycle = try BrewMDMServiceAccountLifecycle(system: makeSystem())
            guard try lifecycle.ensure()?.ownsWholeAccount == true else { throw Failure.creationNotFresh }
        case .groupOnly:
            guard try directoryGroups(groupID: residualGroupID).isEmpty,
                  try lookup({ getgrgid(residualGroupID) }) == nil else { throw Failure.groupIDInUse }
            let node = try localNode()
            _ = try node.createRecord(
                withRecordType: kODRecordTypeGroups,
                name: account,
                attributes: [
                    kODAttributeTypeFullName: ["BrewMDM Service"],
                    kODAttributeTypePrimaryGroupID: [String(residualGroupID)],
                ]
            )
        }
    }

    // Separate process from preparation. Independently check the fixture and record
    // its IDs for the final readback, without logging them or passing them to removal.
    private static func measure(_ scenario: Scenario) throws {
        let users = try directoryUsers()
        let groups = try directoryGroups()
        guard groups.count == 1, let group = try lookup({ getgrnam(account) }),
              try directoryGroups(groupID: group.gr_gid).map(\.recordName) == [account],
              try lookup({ getgrgid(group.gr_gid) }).map({ String(cString: $0.gr_name) }) == account
        else { throw Failure.unexpectedFixture }
        switch scenario {
        case .clean:
            guard users.count == 1, let user = try lookup({ getpwnam(account) }),
                  user.pw_gid == group.gr_gid,
                  try directoryUsers(userID: user.pw_uid).map(\.recordName) == [account],
                  try lookup({ getpwuid(user.pw_uid) }).map({ String(cString: $0.pw_name) }) == account,
                  let item = try homeStat(), item.st_uid == user.pw_uid, item.st_gid == group.gr_gid,
                  (item.st_mode & (S_IFMT | S_IRWXU | S_IRWXG | S_IRWXO)) == (S_IFDIR | S_IRWXU),
                  try makeSystem().inspectBrewMDMServiceAccount() == .exact
            else { throw Failure.unexpectedFixture }
            print("\(user.pw_uid):\(group.gr_gid)")
        case .groupOnly:
            guard group.gr_gid == residualGroupID, users.isEmpty, try lookup({ getpwnam(account) }) == nil,
                  try homeStat() == nil, try makeSystem().inspectBrewMDMServiceAccount() == .teardownInProgress
            else { throw Failure.unexpectedFixture }
            print("-:\(group.gr_gid)")
        }
    }

    // Separate process from removal. Check the real stores by name and by the
    // observed ID, never the product's own readback result or its child mode.
    private static func verifyAbsence(identifiers: String, scenario: Scenario) throws {
        let parts = identifiers.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let groupID = gid_t(parts[1]) else { throw Failure.invalidInvocation }
        let userID = uid_t(parts[0])
        guard scenario == .clean ? userID != nil : (parts[0] == "-" && groupID == residualGroupID)
        else { throw Failure.invalidInvocation }

        let localUserByName = try !directoryUsers().isEmpty
        let localGroupByName = try !directoryGroups().isEmpty
        let posixUserByName = try lookup { getpwnam(account) } != nil
        let posixGroupByName = try lookup { getgrnam(account) } != nil
        let localUserByID = try userID.map { try !directoryUsers(userID: $0).isEmpty } ?? false
        let posixUserByID = try userID.map { id in try lookup { getpwuid(id) } != nil } ?? false
        let localGroupByID = try !directoryGroups(groupID: groupID).isEmpty
        let posixGroupByID = try lookup { getgrgid(groupID) } != nil
        let homePresent = try homeStat() != nil
        let observations = [
            ("directory-user-name", localUserByName), ("directory-user-id", localUserByID),
            ("directory-group-name", localGroupByName), ("directory-group-id", localGroupByID),
            ("posix-user-name", posixUserByName), ("posix-user-id", posixUserByID),
            ("posix-group-name", posixGroupByName), ("posix-group-id", posixGroupByID), ("home", homePresent),
        ]
        let remaining = observations.filter { $0.1 }.map { $0.0 }
        guard remaining.isEmpty else {
            print("Remaining after removal: \(remaining.joined(separator: ", "))")
            throw Failure.notAbsent
        }
        print("Final local directory, POSIX and home are absent")
    }

    private static func localNode() throws -> ODNode {
        try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
    }

    private static func directoryRecords(type: String, attribute: String, value: String) throws -> [ODRecord] {
        let query = try ODQuery(
            node: localNode(), forRecordTypes: type, attribute: attribute,
            matchType: ODMatchType(kODMatchEqualTo), queryValues: value,
            returnAttributes: kODAttributeTypeRecordName, maximumResults: 0
        )
        guard let records = try query.resultsAllowingPartial(false) as? [ODRecord] else { throw Failure.directoryLookup }
        return records
    }

    private static func directoryUsers(userID: uid_t? = nil) throws -> [ODRecord] {
        try directoryRecords(type: kODRecordTypeUsers, attribute: userID == nil ? kODAttributeTypeRecordName : kODAttributeTypeUniqueID,
                             value: userID.map { String($0) } ?? account)
    }

    private static func directoryGroups(groupID: gid_t? = nil) throws -> [ODRecord] {
        try directoryRecords(type: kODRecordTypeGroups, attribute: groupID == nil ? kODAttributeTypeRecordName : kODAttributeTypePrimaryGroupID,
                             value: groupID.map { String($0) } ?? account)
    }

    private static func lookup<Record>(_ find: () -> UnsafeMutablePointer<Record>?) throws -> Record? {
        errno = 0
        if let entry = find() { return entry.pointee }
        guard errno == 0 else { throw Failure.posixLookup }
        return nil
    }

    private static func homeStat() throws -> stat? {
        var item = stat()
        if lstat(home, &item) == 0 { return item }
        guard errno == ENOENT else { throw Failure.homeLookup }
        return nil
    }
}
