import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

/// The trust store BrewMDM owns, and its record of what it put there. It is a
/// separate Homebrew configuration home, used only for the commands below. No
/// other account's store, nor the service account's own, is ever opened.
struct ManagedTapTrustStore: Sendable {
    private static let maximumBytes = 4 * 1024 * 1024
    private static let recordName = "managed-tap-trust.v1.json"
    private static let temporaryName = ".managed-tap-trust.v1.json.tmp"
    /// Homebrew writes this file. BrewMDM only reads it.
    private static let trustFileName = "trust.json"
    /// The value of `XDG_CONFIG_HOME`. Homebrew keeps `homebrew/trust.json` in it.
    let configurationHome: String
    private let recordFile: DarwinAtomicStateFile

    init(directory: String = "/private/var/db/brewmdm") {
        configurationHome = directory + "/homebrew-trust"
        recordFile = DarwinAtomicStateFile(
            directory: directory, name: Self.recordName, temporaryName: Self.temporaryName,
            maximumBytes: Self.maximumBytes
        )
    }

    struct Record: Codable, Equatable, Sendable {
        struct Tap: Codable, Equatable, Sendable {
            let reference: String
            /// Withdrawal names the signed remote, so it still finds the entry
            /// after the installed tap has been pointed somewhere else.
            let remote: String
        }

        /// References BrewMDM added, saved before Homebrew is asked to add them.
        var added: [Tap] = []
        /// References the last read back from Homebrew proved present.
        var applied: [String] = []
        /// The trust file as it was at that read back.
        var verifiedStoreDigest: String?
    }

    func load() throws -> Record? {
        try recordFile.read().map { try JSONDecoder().decode(Record.self, from: $0) }
    }

    func save(_ record: Record) throws {
        guard record != Record() else { return try recordFile.remove() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try recordFile.replace(encoder.encode(record))
    }

    func trustFileDigest() throws -> String {
        let bytes = try DarwinAtomicStateFile.read(
            directory: configurationHome + "/homebrew", name: Self.trustFileName, maximumBytes: Self.maximumBytes
        )
        return SHA256.hash(data: bytes ?? Data()).map { String(format: "%02x", $0) }.joined()
    }

    func prepareConfigurationHome() throws {
        guard mkdir(configurationHome, S_IRWXU) == 0 || errno == EEXIST else {
            throw DarwinAtomicStateFileError.persistenceFailure
        }
        var status = stat()
        guard lstat(configurationHome, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(), (status.st_mode & (S_IRWXG | S_IRWXO)) == 0
        else { throw DarwinAtomicStateFileError.persistenceFailure }
    }
}

extension ManagedTapTrustStore {
    /// Stops commands trusting the taps of an earlier enrolment. Its policy stays stored
    /// until the first refresh of the new enrolment, which can be long after the start.
    /// Only the applied taps go: the record of what BrewMDM added is still needed to clean up.
    func withdrawEarlierEnrolment(
        policyStore: some PolicyTrustStore, authority: PolicyBootstrapAuthority
    ) async throws {
        do {
            guard try await PolicyTrustManager(store: policyStore)
                .bootstrapRequirement(authority: authority) == .authorityChanged else { return }
        } catch PolicyTrustManagerError.stateUnavailable {
            return // No tap is trusted from a policy record that cannot be read.
        }
        // Launches trust nothing from a tap record that cannot be read either.
        guard var record = try? load(), !record.applied.isEmpty else { return }
        record.applied = []
        record.verifiedStoreDigest = nil
        try save(record)
    }
}

package enum ManagedTapTrustEnrolment {
    /// Run at every start, before anything runs Homebrew.
    package static func withdrawEarlier(
        policyStore: some PolicyTrustStore, authority: PolicyBootstrapAuthority
    ) async throws {
        try await ManagedTapTrustStore().withdrawEarlierEnrolment(policyStore: policyStore, authority: authority)
    }
}

/// What Homebrew says its store holds.
struct HomebrewTrustListing: Decodable, Equatable, Sendable {
    var taps: [String]
    var formulae: [String]
    var casks: [String]
    var commands: [String]
}

protocol HomebrewTapTrustCommanding: Sendable {
    func listing() async throws -> HomebrewTrustListing
    func trust(remotes: [String]) async throws
    func untrust(remotes: [String]) async throws
}

/// Homebrew's own `trust` and `untrust`, with fixed arguments, as the service
/// account and against BrewMDM's configuration home only.
struct MacOSHomebrewTapTrustCommands: HomebrewTapTrustCommanding {
    private static let batch = 32
    let configurationHome: String
    var runner = MacOSHomebrewProcessRunner()

    func listing() async throws -> HomebrewTrustListing {
        let output = try await runner.execute(
            specification: HomebrewProcessSpecification(trustListing: ()), configurationHome: configurationHome
        )
        return try JSONDecoder().decode(HomebrewTrustListing.self, from: output)
    }

    func trust(remotes: [String]) async throws { try await run(remotes, trusted: true) }
    func untrust(remotes: [String]) async throws { try await run(remotes, trusted: false) }

    private func run(_ remotes: [String], trusted: Bool) async throws {
        for start in stride(from: 0, to: remotes.count, by: Self.batch) {
            _ = try await runner.execute(
                specification: HomebrewProcessSpecification(
                    tapTrust: trusted, remotes: Array(remotes[start..<min(start + Self.batch, remotes.count)])
                ),
                configurationHome: configurationHome
            )
        }
    }
}

package enum ManagedTapTrustOutcome: Equatable, Sendable {
    /// Read back from Homebrew: the identities of the signed taps it trusts.
    case verified(Set<String>)
    /// The store could not be changed or read. Nothing is claimed about it.
    case unavailable
    /// Another Homebrew operation holds the lock. Try again next cycle.
    case deferred
}

/// Brings BrewMDM's trust store to the signed list. It withdraws before it
/// adds, and it withdraws only what its record says BrewMDM added.
package struct ManagedTapTrustReconciler: Sendable {
    private let store: ManagedTapTrustStore
    private let commands: any HomebrewTapTrustCommanding
    private let eligibility: ManagedTapEligibility
    private let gate: any HomebrewContainmentInvocationGating

    package init(gate: any HomebrewContainmentInvocationGating) {
        let store = ManagedTapTrustStore()
        self.init(
            store: store, commands: MacOSHomebrewTapTrustCommands(configurationHome: store.configurationHome),
            eligibility: ManagedTapEligibility(), gate: gate
        )
    }

    init(
        store: ManagedTapTrustStore, commands: any HomebrewTapTrustCommanding,
        eligibility: ManagedTapEligibility, gate: any HomebrewContainmentInvocationGating
    ) {
        self.store = store
        self.commands = commands
        self.eligibility = eligibility
        self.gate = gate
    }

    /// `entries` is the signed list, and empty for a policy without one.
    package func reconcile(_ entries: [TapTrustEntryV1]) async -> ManagedTapTrustOutcome {
        do {
            // Most Macs have no managed taps. They take no lock and start nothing.
            if entries.isEmpty, try store.load() == nil { return .verified([]) }
            let lease: any HomebrewContainmentInvocationLease
            do {
                lease = try gate.acquire()
            } catch HomebrewContainmentCoordinatorError.operationInProgress {
                return .deferred
            }
            defer { lease.release() }
            return .verified(try await apply(entries))
        } catch is CancellationError {
            return .deferred
        } catch {
            return Task.isCancelled ? .deferred : .unavailable
        }
    }

    private func apply(_ entries: [TapTrustEntryV1]) async throws -> Set<String> {
        let eligible = entries.compactMap { entry in
            eligibility.reference(for: entry).map { (entry: entry, reference: $0) }
        }
        let stored = eligible.filter { !ManagedTapEligibility.isOfficial($0.reference) }
        let wanted = Set(stored.map(\.reference))
        func identities(_ applied: Set<String>) -> Set<String> {
            Set(eligible.filter {
                ManagedTapEligibility.isOfficial($0.reference) || applied.contains($0.reference)
            }.map(\.entry.identity))
        }

        var record = try store.load() ?? .init()
        if Set(record.applied) == wanted, record.added.allSatisfy({ wanted.contains($0.reference) }),
           let digest = record.verifiedStoreDigest, try store.trustFileDigest() == digest {
            return identities(wanted)
        }
        if wanted.isEmpty, record == .init() { return identities([]) }

        // Nothing is claimed as applied until Homebrew has been read again.
        record.applied.removeAll { !wanted.contains($0) }
        record.verifiedStoreDigest = nil
        try store.save(record)
        try store.prepareConfigurationHome()
        var listing = try await commands.listing()

        let stale = record.added.filter { !wanted.contains($0.reference) }
        let withdrawn = stale.filter { listing.taps.contains($0.reference) }
        if !withdrawn.isEmpty {
            // `brew untrust --tap` also removes a tap's formula, cask and command
            // entries. BrewMDM never adds those, so somebody else did.
            let items = listing.formulae + listing.casks + listing.commands
            guard !withdrawn.contains(where: { tap in items.contains { $0.hasPrefix(tap.reference + "/") } }) else {
                throw ManagedTapTrustError.foreignEntries
            }
            try await commands.untrust(remotes: withdrawn.map(\.remote))
            listing = try await commands.listing()
            guard !withdrawn.contains(where: { listing.taps.contains($0.reference) }) else {
                throw ManagedTapTrustError.notApplied
            }
        }
        record.added.removeAll { !wanted.contains($0.reference) }

        var missing: [ManagedTapTrustStore.Record.Tap] = []
        for tap in stored where !listing.taps.contains(tap.reference)
            && !missing.contains(where: { $0.reference == tap.reference }) {
            missing.append(.init(reference: tap.reference, remote: tap.entry.remote))
        }
        if !missing.isEmpty {
            // An entry already present and not recorded was not added here, so
            // it is never recorded and never withdrawn.
            record.added.removeAll { old in missing.contains { $0.reference == old.reference } }
            record.added += missing
            try store.save(record)
            try await commands.trust(remotes: missing.map(\.remote))
            listing = try await commands.listing()
        }
        let applied = wanted.intersection(listing.taps)
        record.applied = applied.sorted()
        record.verifiedStoreDigest = try store.trustFileDigest()
        if wanted.isEmpty { record = .init() }
        try store.save(record)
        return identities(applied)
    }
}

enum ManagedTapTrustError: Error, Equatable, Sendable {
    case foreignEntries
    case notApplied
}

/// The references a package command may trust, checked again at every launch.
/// A tap must have been applied and still be in the accepted signed policy with
/// its signed remote, so a new policy withdraws trust from the next command
/// even before the store itself is cleaned.
struct ManagedTapTrustLaunchReader: Sendable {
    var store = ManagedTapTrustStore()
    var eligibility = ManagedTapEligibility()
    var acceptedTaps: @Sendable () throws -> [TapTrustEntryV1]? = {
        try Self.acceptedTaps(in: DarwinAtomicPolicyTrustStore().currentRecord(), enrolment: nil)
    }

    static func acceptedTaps(
        in record: PolicyTrustStoreRecord, enrolment _: PolicyBootstrapAuthority?
    ) -> [TapTrustEntryV1]? {
        guard case .valid(let state) = record else { return nil }
        return state.lastKnownGood?.tapTrust
    }

    /// Any failure means no managed trust: Homebrew then refuses the tap.
    func references() -> [String] {
        guard let applied = try? store.load()?.applied, !applied.isEmpty,
              let entries = try? acceptedTaps()
        else { return [] }
        return Set(entries.compactMap(eligibility.reference(for:))).intersection(applied).sorted()
    }
}
