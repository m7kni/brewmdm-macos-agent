import BrewMDMLogging
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package enum HomebrewInventoryStableStateScannerError: Error, Equatable, Sendable {
    case limitExceeded
    case unavailable
}

package struct HomebrewInventoryStableStateScanLimits: Sendable {
    package let maximumPackages: Int
    package let maximumVersionsPerPackage: Int
    package let maximumVersions: Int
    package let maximumStringUTF8Bytes: Int

    package init(
        maximumPackages: Int,
        maximumVersionsPerPackage: Int,
        maximumVersions: Int,
        maximumStringUTF8Bytes: Int
    ) {
        self.maximumPackages = maximumPackages
        self.maximumVersionsPerPackage = maximumVersionsPerPackage
        self.maximumVersions = maximumVersions
        self.maximumStringUTF8Bytes = maximumStringUTF8Bytes
    }
}

package struct HomebrewInventoryStableStateScanner: Sendable {
    private struct PackageState {
        let name: String
        let versions: [String]
    }

    private struct DirectoryEntries {
        let names: [String]
        let inspectedCount: Int
    }

    private let prefix: URL
    private let limits: HomebrewInventoryStableStateScanLimits

    package init() {
        prefix = URL(fileURLWithPath: "/opt/homebrew", isDirectory: true)
        limits = Self.generatedLimits
    }

    package init(testPrefix: URL) {
        prefix = Self.resolvedTestPrefix(testPrefix)
        limits = Self.generatedLimits
    }

    package init(testPrefix: URL, limits: HomebrewInventoryStableStateScanLimits) {
        prefix = Self.resolvedTestPrefix(testPrefix)
        self.limits = limits
    }

    package func signature() throws -> Data {
        let prefixDescriptor = open(
            prefix.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        if prefixDescriptor < 0, errno != ENOENT {
            throw HomebrewInventoryStableStateScannerError.unavailable
        }
        defer {
            if prefixDescriptor >= 0 { _ = close(prefixDescriptor) }
        }
        var roots: [[PackageState]] = []
        var packageEntryCount = 0
        var versionEntryCount = 0
        for rootName in ["Cellar", "Caskroom"] {
            guard prefixDescriptor >= 0 else {
                roots.append([])
                continue
            }
            let packageBudget = limits.maximumPackages - packageEntryCount
            guard packageBudget >= 0 else {
                throw HomebrewInventoryStableStateScannerError.limitExceeded
            }
            guard let rootDescriptor = try openDirectory(
                parentDescriptor: prefixDescriptor,
                name: rootName,
                missingIsEmpty: true
            ) else {
                roots.append([])
                continue
            }
            defer { _ = close(rootDescriptor) }
            let packageEntries = try directoryNames(
                descriptor: rootDescriptor,
                maximumEntries: packageBudget
            )
            packageEntryCount += packageEntries.inspectedCount
            guard packageEntryCount <= limits.maximumPackages else {
                throw HomebrewInventoryStableStateScannerError.limitExceeded
            }
            var packageStates: [PackageState] = []
            for packageName in packageEntries.names {
                guard let packageDescriptor = try openDirectory(
                    parentDescriptor: rootDescriptor,
                    name: packageName,
                    missingIsEmpty: false
                ) else {
                    throw HomebrewInventoryStableStateScannerError.unavailable
                }
                defer { _ = close(packageDescriptor) }
                let versionEntries = try directoryNames(
                    descriptor: packageDescriptor,
                    maximumEntries: min(
                        limits.maximumVersionsPerPackage,
                        limits.maximumVersions - versionEntryCount
                    )
                )
                guard versionEntries.inspectedCount <= limits.maximumVersionsPerPackage else {
                    throw HomebrewInventoryStableStateScannerError.limitExceeded
                }
                versionEntryCount += versionEntries.inspectedCount
                guard versionEntryCount <= limits.maximumVersions else {
                    throw HomebrewInventoryStableStateScannerError.limitExceeded
                }
                let stateVersions = rootName == "Caskroom"
                    ? versionEntries.names.filter { $0 != ".metadata" }
                    : versionEntries.names
                if !stateVersions.isEmpty {
                    packageStates.append(PackageState(
                        name: packageName,
                        versions: stateVersions
                    ))
                }
            }
            roots.append(packageStates)
        }
        return Self.digest(roots: roots)
    }

    package static func signature(for installed: HomebrewInventoryContentV1) -> Data {
        return digest(roots: [
            installed.formulae.map {
                PackageState(
                    name: $0.identity.token,
                    versions: $0.installed.map(\.version).sorted(by: utf8Less)
                )
            }.sorted { utf8Less($0.name, $1.name) },
            installed.casks.map {
                PackageState(name: $0.identity.token, versions: [$0.installedVersion])
            }.sorted { utf8Less($0.name, $1.name) },
        ])
    }

    /// The signature of a report: the installed packages and the policy catalogue
    /// whose metadata goes with them. A changed catalogue needs a new report too.
    package static func signature(_ installed: Data, catalogue: [String]) -> Data {
        var framed = installed
        append("catalogue", to: &framed)
        for identity in catalogue {
            append(identity, to: &framed)
        }
        return Data(SHA256.hash(data: framed))
    }

    private func openDirectory(
        parentDescriptor: Int32,
        name: String,
        missingIsEmpty: Bool
    ) throws -> Int32? {
        let descriptor = name.withCString {
            openat(
                parentDescriptor,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        if descriptor >= 0 { return descriptor }
        if missingIsEmpty, errno == ENOENT { return nil }
        throw HomebrewInventoryStableStateScannerError.unavailable
    }

    private func directoryNames(
        descriptor: Int32,
        maximumEntries: Int
    ) throws -> DirectoryEntries {
        guard maximumEntries >= 0 else {
            throw HomebrewInventoryStableStateScannerError.limitExceeded
        }
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = close(duplicate) }
            throw HomebrewInventoryStableStateScannerError.unavailable
        }
        defer { _ = closedir(directory) }

        var names: [String] = []
        var entryCount = 0
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else {
                    throw HomebrewInventoryStableStateScannerError.unavailable
                }
                return DirectoryEntries(
                    names: names.sorted(by: Self.utf8Less),
                    inspectedCount: entryCount
                )
            }
            guard let name = directoryEntryName(entry) else {
                throw HomebrewInventoryStableStateScannerError.unavailable
            }
            if name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.utf8.contains(0x2F) else {
                throw HomebrewInventoryStableStateScannerError.unavailable
            }
            entryCount += 1
            guard entryCount <= maximumEntries,
                  name.utf8.count <= limits.maximumStringUTF8Bytes
            else {
                throw HomebrewInventoryStableStateScannerError.limitExceeded
            }
            var status = stat()
            guard name.withCString({
                fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
            }) == 0 else {
                throw HomebrewInventoryStableStateScannerError.unavailable
            }
            if status.st_mode & S_IFMT == S_IFDIR {
                names.append(name)
            }
        }
    }

    private func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafePointer(to: entry.pointee.d_name) { name in
            name.withMemoryRebound(
                to: CChar.self,
                capacity: Int(entry.pointee.d_namlen) + 1
            ) { String(validatingCString: $0) }
        }
    }

    private static func digest(roots: [[PackageState]]) -> Data {
        var framed = Data()
        for (rootName, packages) in zip(["Cellar", "Caskroom"], roots) {
            append("root", to: &framed)
            append(rootName, to: &framed)
            for package in packages {
                append("package", to: &framed)
                append(package.name, to: &framed)
                for version in package.versions {
                    append("version", to: &framed)
                    append(version, to: &framed)
                }
            }
        }
        return Data(SHA256.hash(data: framed))
    }

    private static func utf8Less(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func append(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        var length = UInt64(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
    }

    private static let generatedLimits = HomebrewInventoryStableStateScanLimits(
        maximumPackages: HomebrewInventoryLimits.maximumPackageRecords,
        maximumVersionsPerPackage: HomebrewInventoryLimits.maximumInstalledVersionsPerFormula,
        maximumVersions: HomebrewInventoryLimits.maximumInstalledVersionRecords,
        maximumStringUTF8Bytes: HomebrewInventoryLimits.maximumStringUTF8Bytes
    )

    private static func resolvedTestPrefix(_ value: URL) -> URL {
        let parent = value.deletingLastPathComponent()
        guard let resolved = realpath(parent.path, nil) else { return value }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent(value.lastPathComponent, isDirectory: true)
    }
}

/// The policy's package catalogue, read again for each scan and collection. While
/// the policy cannot be read it stays as it was, and it is empty before the first.
package actor HomebrewInventoryPolicyCatalogue {
    package typealias Read = @Sendable () async throws -> [String]

    private let read: Read
    private var latest: [String] = []

    package init(read: @escaping Read) {
        self.read = read
    }

    package func identities() async -> [String] {
        if let identities = try? await read() { latest = identities }
        return latest
    }
}

package actor HomebrewInventoryReportedSignatureLatch {
    private var signature: Data?

    package init() {}

    package func record(_ installed: HomebrewInventoryContentV1, catalogue: [String]) {
        signature = HomebrewInventoryStableStateScanner.signature(
            HomebrewInventoryStableStateScanner.signature(for: installed), catalogue: catalogue
        )
    }

    package func clear() {
        signature = nil
    }

    package func consume() -> Data? {
        defer { signature = nil }
        return signature
    }
}

package actor HomebrewInventoryChangeMonitor {
    package typealias Scan = @Sendable () async throws -> Data
    package typealias Sleep = @Sendable (Duration) async throws -> Void

    private let scan: Scan
    private let publisher: HomebrewInventoryPublicationPublisher
    private let logger: any BrewMDMEndpointLogging
    private let scanInterval: Duration
    private let sleep: Sleep

    package init(
        scanner: HomebrewInventoryStableStateScanner = .init(),
        catalogue: HomebrewInventoryPolicyCatalogue,
        publisher: HomebrewInventoryPublicationPublisher,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger()
    ) {
        scan = {
            let identities = await catalogue.identities()
            return HomebrewInventoryStableStateScanner.signature(try scanner.signature(), catalogue: identities)
        }
        self.publisher = publisher
        self.logger = logger
        scanInterval = .seconds(Int64(DaemonRuntimeLimitsV1.inventoryChangeScanIntervalSeconds))
        sleep = { try await Task.sleep(for: $0) }
    }

    package init(
        scan: @escaping Scan,
        publisher: HomebrewInventoryPublicationPublisher,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
        scanInterval: Duration = .seconds(
            Int64(DaemonRuntimeLimitsV1.inventoryChangeScanIntervalSeconds)
        ),
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.scan = scan
        self.publisher = publisher
        self.logger = logger
        self.scanInterval = scanInterval
        self.sleep = sleep
    }

    package func publishStartupInventory() async {
        do {
            await publisher.publish(signature: try await scan())
        } catch {
            recordScanFailure()
            await publisher.publish()
        }
    }

    package func publishAfterManagedResult() async {
        do {
            await publisher.publish(signature: try await scan())
        } catch {
            recordScanFailure()
            await publisher.publish()
        }
    }

    package func scanForChanges() async {
        do {
            let signature = try await scan()
            guard !Task.isCancelled else { return }
            await publisher.publishPeriodic(signature: signature)
        } catch {
            guard !Task.isCancelled else { return }
            recordScanFailure()
        }
    }

    package func run() async {
        while !Task.isCancelled {
            do {
                try await sleep(scanInterval)
            } catch {
                return
            }
            await scanForChanges()
        }
    }

    private func recordScanFailure() {
        logger.record(.init(
            component: .daemon,
            event: .inventoryCollectionFailed,
            cause: .inventoryUnavailable
        ))
    }
}
