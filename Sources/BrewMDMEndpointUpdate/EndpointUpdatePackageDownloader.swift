import BrewMDMProtocol
import CryptoKit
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
}

package struct EndpointUpdatePackageDownloader<Transport: EndpointUpdatePackageTransport>: Sendable {
    private let transport: Transport

    package init(transport: Transport) {
        self.transport = transport
    }

    package func downloadAndStage<
        Store: EndpointUpdateStagingStore,
        Floor: EndpointUpdateRollbackFloorStore,
        Verifier: EndpointUpdateSignatureVerifier,
        Assessor: EndpointUpdatePackageAssessing
    >(
        manifestTransport: Data,
        stager: EndpointUpdateStager<Store, Floor, Verifier>,
        assessor: Assessor,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) async throws -> EndpointUpdateStagedPackage {
        let admission = try stager.admit(
            manifestTransport: manifestTransport,
            rollbackAuthorization: rollbackAuthorization
        )
        let response = try await response(for: admission.manifest.manifestId)
        try validate(response.head, admission: admission)
        let packageData = try await collect(
            response.body,
            expectedSize: admission.manifest.packageSizeBytes,
            expectedSHA256: admission.manifest.packageSha256
        )
        _ = try assessor.assess(
            packageData: packageData,
            manifest: admission.manifest
        )
        return try stager.stage(
            admission,
            packageData: packageData,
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
    ) async throws -> Data {
        var packageData = Data()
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
                packageData.append(chunk)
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
        return packageData
    }
}
