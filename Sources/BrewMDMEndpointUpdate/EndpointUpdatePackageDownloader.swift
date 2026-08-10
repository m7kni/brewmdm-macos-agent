import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package struct EndpointUpdatePackageResponseHead: Equatable, Sendable {
    package let status: Int
    package let contentType: String?
    package let contentEncoding: String?
    package let cacheControl: String?
    package let contentLength: UInt64?
    package let redirected: Bool

    package init(
        status: Int,
        contentType: String?,
        contentEncoding: String?,
        cacheControl: String?,
        contentLength: UInt64?,
        redirected: Bool
    ) {
        self.status = status
        self.contentType = contentType
        self.contentEncoding = contentEncoding
        self.cacheControl = cacheControl
        self.contentLength = contentLength
        self.redirected = redirected
    }
}

package struct EndpointUpdatePackageResponse: Sendable {
    package let head: EndpointUpdatePackageResponseHead
    package let body: AsyncThrowingStream<Data, Error>

    package init(
        head: EndpointUpdatePackageResponseHead,
        body: AsyncThrowingStream<Data, Error>
    ) {
        self.head = head
        self.body = body
    }
}

package protocol EndpointUpdatePackageTransport: Sendable {
    func get(path: String) async throws -> EndpointUpdatePackageResponse
}

package enum EndpointUpdatePackageDownloadError: Error, Equatable, Sendable {
    case transportFailed
    case cancelled
    case unexpectedStatus(Int)
    case unexpectedHeaders
    case rejected
    case persistence
}

package struct EndpointUpdatePackageDownloader<Transport: EndpointUpdatePackageTransport>: Sendable {
    private let transport: Transport
    private let temporaryDirectory: String

    package init(
        transport: Transport,
        temporaryDirectory: String = FileManager.default.temporaryDirectory.path
    ) {
        self.transport = transport
        self.temporaryDirectory = temporaryDirectory
    }

    /// Admits, then downloads and stages. Retained so the downloader's own
    /// contract is unchanged; the staging composition uses the admission-taking
    /// form instead, so that admission and revalidation -- which throw the same
    /// error -- can be told apart in a diagnostic.
    package func downloadAndStage<
        Store: EndpointUpdateStagingStore,
        Verifier: EndpointUpdateSignatureVerifier,
        Assessor: EndpointUpdatePackageAssessing
    >(
        manifestTransport: Data,
        stager: EndpointUpdateStager<Store, Verifier>,
        assessor: Assessor,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) async throws -> EndpointUpdateStagedPackage {
        let admission = try stager.admit(
            manifestTransport: manifestTransport,
            rollbackAuthorization: rollbackAuthorization
        )
        return try await downloadAndStage(
            admission,
            stager: stager,
            assessor: assessor,
            rollbackAuthorization: rollbackAuthorization
        )
    }

    package func downloadAndStage<
        Store: EndpointUpdateStagingStore,
        Verifier: EndpointUpdateSignatureVerifier,
        Assessor: EndpointUpdatePackageAssessing
    >(
        _ admission: EndpointUpdateAdmission,
        stager: EndpointUpdateStager<Store, Verifier>,
        assessor: Assessor,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) async throws -> EndpointUpdateStagedPackage {
        // Admission is performed by the caller so it can be attributed
        // separately from revalidation; both throw the same error.
        let response = try await response(for: admission.manifest.manifestId)
        try validate(response.head, admission: admission)
        let packageFile = try await collect(
            response.body,
            expectedSize: admission.manifest.packageSizeBytes,
            expectedSHA256: admission.manifest.packageSha256
        )
        defer { _ = unlink(packageFile.url.path) }
        try stager.revalidate(admission)
        _ = try assessor.assess(
            packageFile: packageFile,
            manifest: admission.manifest
        )
        return try stager.stage(
            admission,
            packageFile: packageFile,
            rollbackAuthorization: rollbackAuthorization
        )
    }

    private func response(for manifestID: String) async throws -> EndpointUpdatePackageResponse {
        do {
            return try await transport.get(
                path: "/agent/v1/endpoint-update/packages/\(manifestID)"
            )
        } catch is CancellationError {
            throw EndpointUpdatePackageDownloadError.cancelled
        } catch let error as EndpointUpdateAuthenticationError {
            throw error
        } catch {
            throw EndpointUpdatePackageDownloadError.transportFailed
        }
    }

    private func validate(
        _ head: EndpointUpdatePackageResponseHead,
        admission: EndpointUpdateAdmission
    ) throws {
        guard head.status == 200 else {
            throw EndpointUpdatePackageDownloadError.unexpectedStatus(head.status)
        }
        guard head.contentType == "application/octet-stream",
              head.contentEncoding == nil,
              head.cacheControl == "no-store",
              head.redirected == false,
              let contentLength = head.contentLength,
              contentLength == admission.manifest.packageSizeBytes,
              contentLength <= UInt64(EndpointUpdateLimitsV1.maximumPackageSizeBytes)
        else {
            throw EndpointUpdatePackageDownloadError.unexpectedHeaders
        }
    }

    private func collect(
        _ body: AsyncThrowingStream<Data, Error>,
        expectedSize: UInt64,
        expectedSHA256: String
    ) async throws -> EndpointUpdatePackageFile {
        guard let canonicalTemporaryDirectory = canonicalDirectory(temporaryDirectory) else {
            throw EndpointUpdatePackageDownloadError.persistence
        }
        let directoryDescriptor = open(
            canonicalTemporaryDirectory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard directoryDescriptor >= 0 else {
            throw EndpointUpdatePackageDownloadError.persistence
        }
        defer { _ = close(directoryDescriptor) }
        var directoryStatus = stat()
        guard fstat(directoryDescriptor, &directoryStatus) == 0,
              (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
              directoryStatus.st_uid == geteuid(),
              (directoryStatus.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else {
            throw EndpointUpdatePackageDownloadError.persistence
        }

        let temporaryName = ".brewmdm-endpoint-update-\(UUID().uuidString).pkg"
        let packageDescriptor = openat(
            directoryDescriptor,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard packageDescriptor >= 0 else {
            throw EndpointUpdatePackageDownloadError.persistence
        }
        var keepFile = false
        defer {
            _ = close(packageDescriptor)
            if !keepFile {
                _ = unlinkat(directoryDescriptor, temporaryName, 0)
            }
        }
        guard fchown(packageDescriptor, geteuid(), getegid()) == 0,
              fchmod(packageDescriptor, S_IRUSR | S_IWUSR) == 0
        else {
            throw EndpointUpdatePackageDownloadError.persistence
        }

        var receivedSize: UInt64 = 0
        var hasher = SHA256()

        do {
            for try await chunk in body {
                guard !chunk.isEmpty else {
                    throw EndpointUpdatePackageDownloadError.rejected
                }
                let nextSize = receivedSize.addingReportingOverflow(UInt64(chunk.count))
                guard !nextSize.overflow,
                      nextSize.partialValue <= UInt64(EndpointUpdateLimitsV1.maximumPackageSizeBytes),
                      nextSize.partialValue <= expectedSize
                else {
                    throw EndpointUpdatePackageDownloadError.rejected
                }
                try writeAll(chunk, to: packageDescriptor)
                hasher.update(data: chunk)
                receivedSize = nextSize.partialValue
            }
        } catch is CancellationError {
            throw EndpointUpdatePackageDownloadError.cancelled
        } catch let error as EndpointUpdatePackageDownloadError {
            throw error
        } catch {
            throw EndpointUpdatePackageDownloadError.transportFailed
        }

        guard receivedSize == expectedSize,
              DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
                  Data(hasher.finalize())
              ) == expectedSHA256
        else {
            throw EndpointUpdatePackageDownloadError.rejected
        }
        var packageStatus = stat()
        guard fsync(packageDescriptor) == 0,
              fstat(packageDescriptor, &packageStatus) == 0,
              (packageStatus.st_mode & S_IFMT) == S_IFREG,
              packageStatus.st_uid == geteuid(),
              (packageStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              packageStatus.st_nlink == 1,
              packageStatus.st_size >= 0,
              UInt64(packageStatus.st_size) == expectedSize
        else {
            throw EndpointUpdatePackageDownloadError.persistence
        }
        keepFile = true
        return EndpointUpdatePackageFile(
            url: URL(fileURLWithPath: canonicalTemporaryDirectory, isDirectory: true)
                .appendingPathComponent(temporaryName, isDirectory: false),
            size: receivedSize
        )
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdatePackageDownloadError.persistence
            }
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: written),
                    bytes.count - written
                )
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else {
                    throw EndpointUpdatePackageDownloadError.persistence
                }
                written += count
            }
        }
    }

    private func canonicalDirectory(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil,
              let end = buffer.firstIndex(of: 0)
        else { return nil }
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
