import BrewMDMProtocol
import CryptoKit
import Foundation

package enum HomebrewReadOnlyCommandResultError: Error, Equatable, Sendable {
  case missingExitStatus
  case invalidExitStatus
}

// This converts the existing closed-category output capture into the protocol's
// existing output-manifest shape. It deliberately retains no raw child output.
package enum HomebrewReadOnlyCommandResultBuilder {
  package static func output(
    offer: CommandOfferV1,
    execution: HomebrewReadOnlyCommandExecution
  ) throws -> (chunk: OperationOutputChunkV1, manifest: OperationOutputManifestV1) {
    let summaryBytes = try buildOperationOutputSummaryBytesV1(execution.capture.summary)
    let summaryDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: summaryBytes))
    )
    let chunk = OperationOutputChunkV1(
      operationId: offer.operationId,
      deliveryAttemptId: offer.deliveryAttemptId,
      offerDigest: offer.offerDigest,
      ordinal: 0,
      payloadDigest: summaryDigest,
      payload: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(summaryBytes)
    )
    let manifest = OperationOutputManifestV1(
      disposition: execution.capture.truncated ? "truncated" : "captured",
      chunkDigests: [summaryDigest],
      aggregateDigest: summaryDigest,
      redactedBytes: UInt64(summaryBytes.count),
      truncated: execution.capture.truncated
    )
    guard verifyOperationOutputManifestV1(
      manifest, chunks: [chunk], expectedOperationId: offer.operationId,
      expectedDeliveryAttemptId: offer.deliveryAttemptId, expectedOfferDigest: offer.offerDigest
    ) else { throw HomebrewReadOnlyCommandResultError.invalidExitStatus }
    return (chunk, manifest)
  }

  package static func make(
    offer: CommandOfferV1,
    journalDigest: String,
    execution: HomebrewReadOnlyCommandExecution,
    completedAt: UInt64
  ) throws -> CommandResultV1 {
    guard let exitStatus = execution.exitStatus else {
      throw HomebrewReadOnlyCommandResultError.missingExitStatus
    }
    guard exitStatus <= CommandLimitsV1.exitStatusMaximum else {
      throw HomebrewReadOnlyCommandResultError.invalidExitStatus
    }
    let manifest = try output(offer: offer, execution: execution).manifest
    return CommandResultV1(
      operationId: offer.operationId,
      deliveryAttemptId: offer.deliveryAttemptId,
      offerDigest: offer.offerDigest,
      journalDigest: journalDigest,
      exitStatus: exitStatus,
      outputManifest: manifest,
      completedAt: completedAt
    )
  }
}
