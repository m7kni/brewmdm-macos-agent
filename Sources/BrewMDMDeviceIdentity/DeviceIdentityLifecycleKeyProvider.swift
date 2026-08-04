import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Security

public enum DeviceIdentityLifecycleKind: String, Codable, Equatable, Sendable {
    case rotation
    case reEnrollment = "re-enrollment"
}

public enum DeviceIdentityLifecyclePhase: String, Codable, Equatable, Sendable {
    case preparing
    case staged
    case discarding
    case serverCommitted = "server-committed"
    case promoting
    case cleanupRequired = "cleanup-required"
}

public enum DeviceIdentityLifecycleServerEvidence: Equatable, Sendable {
    case serverCommitted
    case stagedKeyAuthenticated
    case oldKeyAuthenticated
    case conflict
}

public struct DeviceIdentityLifecycleRecovery: Sendable {
    public let operationID: UUID?
    public let kind: DeviceIdentityLifecycleKind?
    public let phase: DeviceIdentityLifecyclePhase?
    public let activeSigningKey: (any DeviceIdentitySigningKey)?
    public let stagedSigningKey: (any DeviceIdentitySigningKey)?

    init(
        operationID: UUID?,
        kind: DeviceIdentityLifecycleKind?,
        phase: DeviceIdentityLifecyclePhase?,
        activeSigningKey: (any DeviceIdentitySigningKey)?,
        stagedSigningKey: (any DeviceIdentitySigningKey)?
    ) {
        self.operationID = operationID
        self.kind = kind
        self.phase = phase
        self.activeSigningKey = activeSigningKey
        self.stagedSigningKey = stagedSigningKey
    }
}

struct DeviceIdentityKeyPointer: Codable, Equatable, Sendable {
    let backing: DeviceIdentityKeyBacking
    let locator: String
    let publicKeyFingerprint: Data

    init(
        backing: DeviceIdentityKeyBacking,
        locator: String,
        signingKey: any DeviceIdentitySigningKey
    ) throws {
        guard signingKey.backing == backing else {
            throw DeviceIdentityError.lifecycleConflict
        }
        self.backing = backing
        self.locator = locator
        self.publicKeyFingerprint = try Self.fingerprint(signingKey)
    }

    static func fingerprint(_ signingKey: any DeviceIdentitySigningKey) throws -> Data {
        let publicKey = try signingKey.publicKeyX963()
        guard publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              publicKey.first == 0x04,
              let verifier = try? P256.Signing.PublicKey(x963Representation: publicKey)
        else {
            throw DeviceIdentityError.publicKeyUnavailable
        }
        let message = Data("brewmdm-device-identity-key-custody-check-v1".utf8)
        let signatureBytes = try signingKey.sign(message)
        guard let signature = try? P256.Signing.ECDSASignature(
            rawRepresentation: signatureBytes
        ), verifier.isValidSignature(signature, for: message) else {
            throw DeviceIdentityError.signingFailed
        }
        return Data(SHA256.hash(data: publicKey))
    }
}

struct DeviceIdentityLifecycleState: Codable, Equatable, Sendable {
    let operationID: UUID
    let kind: DeviceIdentityLifecycleKind
    var phase: DeviceIdentityLifecyclePhase
    let activePointer: DeviceIdentityKeyPointer?
    var stagedPointer: DeviceIdentityKeyPointer

    var isValidPreparation: Bool {
        guard phase == .preparing,
              stagedPointer.publicKeyFingerprint.isEmpty,
              stagedPointer.locator == Self.stagedLocator(
                  operationID: operationID,
                  kind: kind,
                  backing: stagedPointer.backing
              ),
              kind != .rotation || activePointer != nil
        else {
            return false
        }
        if let activePointer {
            guard activePointer.publicKeyFingerprint.count == SHA256.byteCount,
                  activePointer.backing != stagedPointer.backing
                    || activePointer.locator != stagedPointer.locator
            else {
                return false
            }
        }
        return true
    }

    static func stagedLocator(
        operationID: UUID,
        kind: DeviceIdentityLifecycleKind,
        backing: DeviceIdentityKeyBacking
    ) -> String {
        "lifecycle.\(kind.rawValue).\(operationID.uuidString.lowercased()).\(backing.rawValue)"
    }

    func permitsTransition(to next: DeviceIdentityLifecycleState) -> Bool {
        guard operationID == next.operationID,
              kind == next.kind,
              activePointer == next.activePointer,
              stagedPointer.backing == next.stagedPointer.backing,
              stagedPointer.locator == next.stagedPointer.locator
        else {
            return false
        }
        switch (phase, next.phase) {
        case (.preparing, .staged):
            return stagedPointer.publicKeyFingerprint.isEmpty
                && next.stagedPointer.publicKeyFingerprint.count == SHA256.byteCount
        case (.staged, .discarding), (.staged, .serverCommitted),
             (.serverCommitted, .promoting), (.promoting, .cleanupRequired):
            return stagedPointer == next.stagedPointer
        default:
            return false
        }
    }
}

protocol DeviceIdentityLocatedKeyStore: Sendable {
    func loadSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> (any DeviceIdentitySigningKey)?
    func createSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> any DeviceIdentitySigningKey
    @discardableResult
    func deleteSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> Bool
}

protocol DeviceIdentityLifecycleRecordStore: Sendable {
    var serializationIdentifier: String { get }

    func loadActivePointer() throws -> DeviceIdentityKeyPointer?
    func replaceActivePointer(
        expected: DeviceIdentityKeyPointer?,
        with pointer: DeviceIdentityKeyPointer
    ) throws
    func loadLifecycleState() throws -> DeviceIdentityLifecycleState?
    func createLifecycleState(_ state: DeviceIdentityLifecycleState) throws
    func replaceLifecycleState(
        _ expected: DeviceIdentityLifecycleState,
        with state: DeviceIdentityLifecycleState
    ) throws
    func removeLifecycleState(expected: DeviceIdentityLifecycleState) throws
}

struct DeviceIdentityLifecycleFileLock: Sendable {
    private let path: String

    init(identifier: String) {
        self.path = Self.path(identifier: identifier)
    }

    func withExclusiveAccess<Result>(
        _ body: () throws -> Result
    ) throws -> Result {
        let descriptor = open(
            path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw DeviceIdentityError.keychainFailure
        }
        defer { close(descriptor) }

        var information = stat()
        guard fstat(descriptor, &information) == 0,
              information.st_uid == geteuid(),
              information.st_mode & S_IFMT == S_IFREG,
              information.st_mode & 0o077 == 0
        else {
            throw DeviceIdentityError.keychainFailure
        }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR {
                throw DeviceIdentityError.keychainFailure
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    static func removeFileIfPresent(identifier: String) {
        let result = unlink(path(identifier: identifier))
        if result != 0, errno != ENOENT {
            assertionFailure("failed to remove isolated lifecycle lock")
        }
    }

    private static func path(identifier: String) -> String {
        let digest = SHA256.hash(data: Data(identifier.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("brewmdm-device-identity-\(name).lock")
            .path
    }
}

enum DeviceIdentityLifecycleCheckpoint: Equatable, Sendable {
    case preparingPersisted
    case stagedKeyCreated
    case stagedKeyVerified
    case stagedPersisted
    case discardingPersisted
    case discardedKeyDeleted
    case serverCommittedPersisted
    case activePointerUpdated
    case promotedKeyVerified
    case promotingPersisted
    case oldKeyDeleted
    case cleanupRequiredPersisted
    case lifecycleStateRemoved
}

public struct DeviceIdentityLifecycleKeyProvider: Sendable {
    private let secureEnclaveIsAvailable: @Sendable () -> Bool
    private let keyStore: any DeviceIdentityLocatedKeyStore
    private let recordStore: any DeviceIdentityLifecycleRecordStore
    private let custodyLock: DeviceIdentityLifecycleFileLock
    private let interruption: @Sendable (DeviceIdentityLifecycleCheckpoint) throws -> Void

    public init() {
        self.init(keychainNamespace: "com.brewmdm.agent.device-identity.v1")
    }

    public init(keychainNamespace: String) {
        self.init(
            secureEnclaveIsAvailable: { SecureEnclave.isAvailable },
            keyStore: NativeDeviceIdentityLocatedKeyStore(namespace: keychainNamespace),
            recordStore: KeychainDeviceIdentityLifecycleRecordStore(
                service: keychainNamespace + ".lifecycle-state"
            )
        )
    }

    init(
        secureEnclaveIsAvailable: @escaping @Sendable () -> Bool,
        keyStore: any DeviceIdentityLocatedKeyStore,
        recordStore: any DeviceIdentityLifecycleRecordStore,
        interruption: @escaping @Sendable (DeviceIdentityLifecycleCheckpoint) throws -> Void = {
            _ in
        }
    ) {
        self.secureEnclaveIsAvailable = secureEnclaveIsAvailable
        self.keyStore = keyStore
        self.recordStore = recordStore
        self.custodyLock = DeviceIdentityLifecycleFileLock(
            identifier: recordStore.serializationIdentifier
        )
        self.interruption = interruption
    }

    public func stage(
        operationID: UUID,
        kind: DeviceIdentityLifecycleKind
    ) throws -> DeviceIdentityLifecycleRecovery {
        try custodyLock.withExclusiveAccess {
            try stageLocked(operationID: operationID, kind: kind)
        }
    }

    private func stageLocked(
        operationID: UUID,
        kind: DeviceIdentityLifecycleKind
    ) throws -> DeviceIdentityLifecycleRecovery {
        if let existing = try recordStore.loadLifecycleState() {
            guard existing.operationID == operationID, existing.kind == kind else {
                throw DeviceIdentityError.lifecycleConflict
            }
            return try recoverLocked()
        }

        let activePointer = try recordStore.loadActivePointer()
        let activeKey = try loadActiveKey(pointer: activePointer, kind: kind)
        let backing: DeviceIdentityKeyBacking
        switch kind {
        case .rotation:
            guard let activePointer, activeKey != nil else {
                throw DeviceIdentityError.lifecycleConflict
            }
            backing = activePointer.backing
        case .reEnrollment:
            backing = activeKey?.backing
                ?? (secureEnclaveIsAvailable() ? .secureEnclave : .softwareKeychain)
        }
        let locator = DeviceIdentityLifecycleState.stagedLocator(
            operationID: operationID,
            kind: kind,
            backing: backing
        )
        if let activePointer,
           activePointer.backing == backing,
           activePointer.locator == locator
        {
            throw DeviceIdentityError.lifecycleConflict
        }
        let placeholder = DeviceIdentityKeyPointer(
            backing: backing,
            locator: locator,
            publicKeyFingerprint: Data()
        )
        let preparing = DeviceIdentityLifecycleState(
            operationID: operationID,
            kind: kind,
            phase: .preparing,
            activePointer: activePointer,
            stagedPointer: placeholder
        )
        try recordStore.createLifecycleState(preparing)
        try interruption(.preparingPersisted)
        return try recoverLocked()
    }

    public func loadOrCreateActiveSigningKey() throws -> any DeviceIdentitySigningKey {
        try custodyLock.withExclusiveAccess {
            try loadOrCreateActiveSigningKeyLocked()
        }
    }

    private func loadOrCreateActiveSigningKeyLocked() throws -> any DeviceIdentitySigningKey {
        if try recordStore.loadLifecycleState() != nil {
            let recovered = try recoverLocked()
            guard let activeKey = recovered.activeSigningKey else {
                throw DeviceIdentityError.lifecycleConflict
            }
            return activeKey
        }
        if let pointer = try recordStore.loadActivePointer() {
            guard let activeKey = try loadAndVerify(pointer: pointer) else {
                throw DeviceIdentityError.lifecycleConflict
            }
            return activeKey
        }

        let initialLocator = "signing-key"
        let secureKey = try keyStore.loadSigningKey(
            backing: .secureEnclave,
            locator: initialLocator
        )
        let softwareKey = try keyStore.loadSigningKey(
            backing: .softwareKeychain,
            locator: initialLocator
        )
        let backing: DeviceIdentityKeyBacking
        let key: any DeviceIdentitySigningKey
        switch (secureKey, softwareKey) {
        case (.some, .some):
            throw DeviceIdentityError.lifecycleConflict
        case (.some(let existing), .none):
            backing = .secureEnclave
            key = existing
        case (.none, .some(let existing)):
            backing = .softwareKeychain
            key = existing
        case (.none, .none):
            backing = secureEnclaveIsAvailable() ? .secureEnclave : .softwareKeychain
            key = try keyStore.createSigningKey(
                backing: backing,
                locator: initialLocator
            )
        }
        let pointer = try DeviceIdentityKeyPointer(
            backing: backing,
            locator: initialLocator,
            signingKey: key
        )
        try recordStore.replaceActivePointer(expected: nil, with: pointer)
        guard let reloaded = try loadAndVerify(pointer: pointer) else {
            throw DeviceIdentityError.lifecycleConflict
        }
        return reloaded
    }

    public func recover() throws -> DeviceIdentityLifecycleRecovery {
        try custodyLock.withExclusiveAccess {
            try recoverLocked()
        }
    }

    private func recoverLocked() throws -> DeviceIdentityLifecycleRecovery {
        guard let state = try recordStore.loadLifecycleState() else {
            let activeKey = try recordStore.loadActivePointer().flatMap {
                try loadAndVerify(pointer: $0)
            }
            return DeviceIdentityLifecycleRecovery(
                operationID: nil,
                kind: nil,
                phase: nil,
                activeSigningKey: activeKey,
                stagedSigningKey: nil
            )
        }
        switch state.phase {
        case .preparing:
            return try recoverPreparing(state)
        case .staged:
            return try stagedRecovery(state)
        case .discarding:
            return try discard(state)
        case .serverCommitted, .promoting, .cleanupRequired:
            return try promote(state)
        }
    }

    public func record(
        evidence: DeviceIdentityLifecycleServerEvidence,
        operationID: UUID,
        kind: DeviceIdentityLifecycleKind
    ) throws -> DeviceIdentityLifecycleRecovery {
        try custodyLock.withExclusiveAccess {
            try recordLocked(evidence: evidence, operationID: operationID, kind: kind)
        }
    }

    private func recordLocked(
        evidence: DeviceIdentityLifecycleServerEvidence,
        operationID: UUID,
        kind: DeviceIdentityLifecycleKind
    ) throws -> DeviceIdentityLifecycleRecovery {
        guard var state = try recordStore.loadLifecycleState(),
              state.operationID == operationID,
              state.kind == kind
        else {
            throw DeviceIdentityError.lifecycleConflict
        }
        if evidence == .conflict {
            throw DeviceIdentityError.lifecycleConflict
        }
        if state.phase == .preparing {
            _ = try recoverPreparing(state)
            guard let recovered = try recordStore.loadLifecycleState() else {
                throw DeviceIdentityError.lifecycleConflict
            }
            state = recovered
        }
        switch evidence {
        case .conflict:
            throw DeviceIdentityError.lifecycleConflict
        case .oldKeyAuthenticated:
            guard state.phase == .staged else {
                throw DeviceIdentityError.lifecycleConflict
            }
            _ = try stagedRecovery(state)
            guard state.activePointer != nil else {
                throw DeviceIdentityError.lifecycleConflict
            }
            let staged = state
            state.phase = .discarding
            try recordStore.replaceLifecycleState(staged, with: state)
            try interruption(.discardingPersisted)
            return try discard(state)
        case .serverCommitted, .stagedKeyAuthenticated:
            if state.phase == .staged {
                _ = try stagedRecovery(state)
                let staged = state
                state.phase = .serverCommitted
                try recordStore.replaceLifecycleState(staged, with: state)
                try interruption(.serverCommittedPersisted)
            }
            return try promote(state)
        }
    }

    private func recoverPreparing(
        _ state: DeviceIdentityLifecycleState
    ) throws -> DeviceIdentityLifecycleRecovery {
        try validateStableState(state)
        if state.kind == .rotation {
            guard let activePointer = state.activePointer,
                  try loadAndVerify(pointer: activePointer) != nil
            else {
                throw DeviceIdentityError.lifecycleConflict
            }
        }
        let stagedKey: any DeviceIdentitySigningKey
        if let existing = try keyStore.loadSigningKey(
            backing: state.stagedPointer.backing,
            locator: state.stagedPointer.locator
        ) {
            stagedKey = existing
        } else {
            stagedKey = try keyStore.createSigningKey(
                backing: state.stagedPointer.backing,
                locator: state.stagedPointer.locator
            )
            try interruption(.stagedKeyCreated)
        }
        let stagedPointer = try DeviceIdentityKeyPointer(
            backing: state.stagedPointer.backing,
            locator: state.stagedPointer.locator,
            signingKey: stagedKey
        )
        try interruption(.stagedKeyVerified)
        var staged = state
        staged.phase = .staged
        staged.stagedPointer = stagedPointer
        try recordStore.replaceLifecycleState(state, with: staged)
        try interruption(.stagedPersisted)
        return try stagedRecovery(staged)
    }

    private func stagedRecovery(
        _ state: DeviceIdentityLifecycleState
    ) throws -> DeviceIdentityLifecycleRecovery {
        try validateStableState(state)
        let activeKey = try loadActiveKey(pointer: state.activePointer, kind: state.kind)
        if state.kind == .rotation, activeKey == nil {
            throw DeviceIdentityError.lifecycleConflict
        }
        guard let stagedKey = try loadAndVerify(pointer: state.stagedPointer) else {
            throw DeviceIdentityError.lifecycleConflict
        }
        return DeviceIdentityLifecycleRecovery(
            operationID: state.operationID,
            kind: state.kind,
            phase: state.phase,
            activeSigningKey: activeKey,
            stagedSigningKey: stagedKey
        )
    }

    private func promote(
        _ initialState: DeviceIdentityLifecycleState
    ) throws -> DeviceIdentityLifecycleRecovery {
        var state = initialState
        try validateDeterministicState(state)
        guard let stagedKey = try loadAndVerify(pointer: state.stagedPointer) else {
            throw DeviceIdentityError.lifecycleConflict
        }
        if state.phase == .serverCommitted {
            let currentPointer = try recordStore.loadActivePointer()
            if currentPointer == state.activePointer {
                if state.kind == .rotation {
                    guard let oldPointer = state.activePointer,
                          try loadAndVerify(pointer: oldPointer) != nil
                    else {
                        throw DeviceIdentityError.lifecycleConflict
                    }
                }
                try recordStore.replaceActivePointer(
                    expected: state.activePointer,
                    with: state.stagedPointer
                )
                try interruption(.activePointerUpdated)
            } else if currentPointer != state.stagedPointer {
                throw DeviceIdentityError.lifecycleConflict
            }
            guard try loadAndVerify(pointer: state.stagedPointer) != nil else {
                throw DeviceIdentityError.lifecycleConflict
            }
            try interruption(.promotedKeyVerified)
            let committed = state
            state.phase = .promoting
            try recordStore.replaceLifecycleState(committed, with: state)
            try interruption(.promotingPersisted)
        }
        guard state.phase == .promoting || state.phase == .cleanupRequired,
              try recordStore.loadActivePointer() == state.stagedPointer,
              try loadAndVerify(pointer: state.stagedPointer) != nil
        else {
            throw DeviceIdentityError.lifecycleConflict
        }

        if let oldPointer = state.activePointer,
           oldPointer != state.stagedPointer
        {
            do {
                _ = try keyStore.deleteSigningKey(
                    backing: oldPointer.backing,
                    locator: oldPointer.locator
                )
            } catch {
                if state.phase != .cleanupRequired {
                    let promoting = state
                    state.phase = .cleanupRequired
                    try recordStore.replaceLifecycleState(promoting, with: state)
                }
                try interruption(.cleanupRequiredPersisted)
                throw error
            }
        }
        try interruption(.oldKeyDeleted)
        try recordStore.removeLifecycleState(expected: state)
        try interruption(.lifecycleStateRemoved)
        return DeviceIdentityLifecycleRecovery(
            operationID: nil,
            kind: nil,
            phase: nil,
            activeSigningKey: stagedKey,
            stagedSigningKey: nil
        )
    }

    private func discard(
        _ state: DeviceIdentityLifecycleState
    ) throws -> DeviceIdentityLifecycleRecovery {
        try validateDeterministicState(state)
        guard state.phase == .discarding,
              let activePointer = state.activePointer,
              try recordStore.loadActivePointer() == activePointer,
              let activeKey = try loadAndVerify(pointer: activePointer),
              activePointer.backing != state.stagedPointer.backing
                || activePointer.locator != state.stagedPointer.locator
        else {
            throw DeviceIdentityError.lifecycleConflict
        }
        if try keyStore.loadSigningKey(
            backing: state.stagedPointer.backing,
            locator: state.stagedPointer.locator
        ) != nil {
            guard try loadAndVerify(pointer: state.stagedPointer) != nil else {
                throw DeviceIdentityError.lifecycleConflict
            }
            _ = try keyStore.deleteSigningKey(
                backing: state.stagedPointer.backing,
                locator: state.stagedPointer.locator
            )
        }
        try interruption(.discardedKeyDeleted)
        try recordStore.removeLifecycleState(expected: state)
        try interruption(.lifecycleStateRemoved)
        return DeviceIdentityLifecycleRecovery(
            operationID: nil,
            kind: nil,
            phase: nil,
            activeSigningKey: activeKey,
            stagedSigningKey: nil
        )
    }

    private func validateStableState(_ state: DeviceIdentityLifecycleState) throws {
        try validateDeterministicState(state)
        guard try recordStore.loadActivePointer() == state.activePointer else {
            throw DeviceIdentityError.lifecycleConflict
        }
    }

    private func validateDeterministicState(
        _ state: DeviceIdentityLifecycleState
    ) throws {
        let expectedLocator = DeviceIdentityLifecycleState.stagedLocator(
            operationID: state.operationID,
            kind: state.kind,
            backing: state.stagedPointer.backing
        )
        guard state.stagedPointer.locator == expectedLocator else {
            throw DeviceIdentityError.lifecycleConflict
        }
        if let activePointer = state.activePointer,
           activePointer.backing == state.stagedPointer.backing,
           activePointer.locator == state.stagedPointer.locator
        {
            throw DeviceIdentityError.lifecycleConflict
        }
        switch state.phase {
        case .preparing:
            guard state.stagedPointer.publicKeyFingerprint.isEmpty else {
                throw DeviceIdentityError.lifecycleConflict
            }
        case .staged, .discarding, .serverCommitted, .promoting, .cleanupRequired:
            guard state.stagedPointer.publicKeyFingerprint.count == SHA256.byteCount else {
                throw DeviceIdentityError.lifecycleConflict
            }
        }
    }

    private func loadAndVerify(
        pointer: DeviceIdentityKeyPointer
    ) throws -> (any DeviceIdentitySigningKey)? {
        try validate(pointer: pointer)
        guard let key = try keyStore.loadSigningKey(
            backing: pointer.backing,
            locator: pointer.locator
        ) else {
            return nil
        }
        guard key.backing == pointer.backing else {
            throw DeviceIdentityError.lifecycleConflict
        }
        let fingerprint = try DeviceIdentityKeyPointer.fingerprint(key)
        guard fingerprint == pointer.publicKeyFingerprint else {
            throw DeviceIdentityError.lifecycleConflict
        }
        return key
    }

    private func validate(pointer: DeviceIdentityKeyPointer) throws {
        guard pointer.publicKeyFingerprint.count == SHA256.byteCount else {
            throw DeviceIdentityError.lifecycleConflict
        }
        if pointer.locator == "signing-key" {
            return
        }
        let components = pointer.locator.split(
            separator: ".",
            omittingEmptySubsequences: false
        )
        guard components.count == 4,
              components[0] == "lifecycle",
              DeviceIdentityLifecycleKind(rawValue: String(components[1])) != nil,
              let operationID = UUID(uuidString: String(components[2])),
              operationID.uuidString.lowercased() == components[2],
              components[3] == Substring(pointer.backing.rawValue)
        else {
            throw DeviceIdentityError.lifecycleConflict
        }
    }

    private func loadActiveKey(
        pointer: DeviceIdentityKeyPointer?,
        kind: DeviceIdentityLifecycleKind
    ) throws -> (any DeviceIdentitySigningKey)? {
        guard let pointer else {
            return nil
        }
        do {
            return try loadAndVerify(pointer: pointer)
        } catch let error as DeviceIdentityError where error == .lifecycleConflict {
            throw error
        } catch {
            if kind == .reEnrollment {
                return nil
            }
            throw error
        }
    }

}

struct NativeDeviceIdentityLocatedKeyStore: DeviceIdentityLocatedKeyStore {
    private let namespace: String

    init(namespace: String) {
        self.namespace = namespace
    }

    func loadSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> (any DeviceIdentitySigningKey)? {
        try store(backing: backing, locator: locator).loadSigningKey()
    }

    func createSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> any DeviceIdentitySigningKey {
        try store(backing: backing, locator: locator).createSigningKey()
    }

    @discardableResult
    func deleteSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> Bool {
        switch backing {
        case .secureEnclave:
            return try secureEnclaveStore(locator: locator).deleteSigningKey()
        case .softwareKeychain:
            return try softwareKeychainStore(locator: locator).deleteSigningKey()
        }
    }

    private func store(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) -> any DeviceIdentityKeyStore {
        switch backing {
        case .secureEnclave:
            secureEnclaveStore(locator: locator)
        case .softwareKeychain:
            softwareKeychainStore(locator: locator)
        }
    }

    private func secureEnclaveStore(locator: String) -> SecureEnclaveP256KeyStore {
        SecureEnclaveP256KeyStore(
            service: namespace + ".secure-enclave",
            account: locator
        )
    }

    private func softwareKeychainStore(locator: String) -> SoftwareKeychainP256KeyStore {
        let tag = locator == "signing-key"
            ? namespace + ".software-key"
            : namespace + ".software-key." + locator
        return SoftwareKeychainP256KeyStore(
            applicationTag: Data(tag.utf8),
            label: "BrewMDM agent device identity " + locator
        )
    }
}

struct KeychainDeviceIdentityLifecycleRecordStore: DeviceIdentityLifecycleRecordStore {
    private enum Account: String {
        case activePointer = "active-pointer"
        case lifecycleState = "lifecycle-state"
    }

    private let service: String
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    init(service: String) {
        self.service = service
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.sortedKeys]
    }

    var serializationIdentifier: String { service }

    func loadActivePointer() throws -> DeviceIdentityKeyPointer? {
        try load(DeviceIdentityKeyPointer.self, account: .activePointer)
    }

    func replaceActivePointer(
        expected: DeviceIdentityKeyPointer?,
        with pointer: DeviceIdentityKeyPointer
    ) throws {
        try replace(expected: expected, with: pointer, account: .activePointer)
    }

    func loadLifecycleState() throws -> DeviceIdentityLifecycleState? {
        try load(DeviceIdentityLifecycleState.self, account: .lifecycleState)
    }

    func createLifecycleState(_ state: DeviceIdentityLifecycleState) throws {
        guard state.isValidPreparation else {
            throw DeviceIdentityError.lifecycleConflict
        }
        let data: Data
        do {
            data = try encoder.encode(state)
        } catch {
            throw DeviceIdentityError.lifecycleConflict
        }
        var attributes = baseQuery(account: .lifecycleState)
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecSuccess {
            return
        }
        if status == errSecDuplicateItem {
            throw DeviceIdentityError.lifecycleConflict
        }
        throw DeviceIdentityError.keychainFailure
    }

    func replaceLifecycleState(
        _ expected: DeviceIdentityLifecycleState,
        with state: DeviceIdentityLifecycleState
    ) throws {
        guard expected.permitsTransition(to: state) else {
            throw DeviceIdentityError.lifecycleConflict
        }
        try replace(expected: expected, with: state, account: .lifecycleState)
    }

    func removeLifecycleState(expected: DeviceIdentityLifecycleState) throws {
        guard try loadLifecycleState() == expected else {
            throw DeviceIdentityError.lifecycleConflict
        }
        let status = SecItemDelete(baseQuery(account: .lifecycleState) as CFDictionary)
        if status == errSecItemNotFound {
            throw DeviceIdentityError.lifecycleConflict
        }
        guard status == errSecSuccess else {
            throw DeviceIdentityError.keychainFailure
        }
    }

    private func load<Value: Decodable>(
        _ type: Value.Type,
        account: Account
    ) throws -> Value? {
        var query = baseQuery(account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw DeviceIdentityError.keychainFailure
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw DeviceIdentityError.lifecycleConflict
        }
    }

    private func replace<Value: Codable & Equatable>(
        expected: Value?,
        with value: Value,
        account: Account
    ) throws {
        guard try load(Value.self, account: account) == expected else {
            throw DeviceIdentityError.lifecycleConflict
        }
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            throw DeviceIdentityError.lifecycleConflict
        }
        let query = baseQuery(account: account)
        if expected != nil {
            let updateStatus = SecItemUpdate(
                query as CFDictionary,
                [kSecValueData: data] as CFDictionary
            )
            if updateStatus == errSecItemNotFound {
                throw DeviceIdentityError.lifecycleConflict
            }
            guard updateStatus == errSecSuccess else {
                throw DeviceIdentityError.keychainFailure
            }
            return
        }
        var attributes = query
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData] = data
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            throw DeviceIdentityError.lifecycleConflict
        }
        guard addStatus == errSecSuccess else {
            throw DeviceIdentityError.keychainFailure
        }
    }

    private func baseQuery(account: Account) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account.rawValue,
            kSecAttrSynchronizable: false,
        ]
    }
}

extension DeviceIdentityKeyPointer {
    init(
        backing: DeviceIdentityKeyBacking,
        locator: String,
        publicKeyFingerprint: Data
    ) {
        self.backing = backing
        self.locator = locator
        self.publicKeyFingerprint = publicKeyFingerprint
    }
}
