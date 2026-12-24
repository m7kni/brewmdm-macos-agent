import BrewMDMProtocol
import Foundation

// The operation protocol intentionally owns message bytes but not HTTP routes or
// device authentication. The daemon supplies authenticated, route-bound closures.
package struct HomebrewRemoteOperationHTTPPorts: Sendable {
    // Command offers deliberately have their own frozen GET route.  It is
    // checked by the same daemon worker before the older mutation stream.
    package let receiveCommandOffer: @Sendable () async throws -> Data?
    package let receiveOffer: @Sendable () async throws -> Data?
    package let acknowledge: @Sendable (Data) async throws -> Data
    package let start: @Sendable (Data) async throws -> Data
    package let outputChunk: @Sendable (Data) async throws -> Data
    package let commandOutputChunk: @Sendable (Data) async throws -> Data
    package let result: @Sendable (Data) async throws -> Data
    package let commandResult: @Sendable (Data) async throws -> Data
    package let failure: @Sendable (Data) async throws -> Data
    package let commandFailure: @Sendable (Data) async throws -> Data
    // Succeeds only when a poll with a new session is answered.
    package let confirmSession: @Sendable () async throws -> Void

    package init(
        receiveCommandOffer: @escaping @Sendable () async throws -> Data? = { nil },
        receiveOffer: @escaping @Sendable () async throws -> Data?,
        acknowledge: @escaping @Sendable (Data) async throws -> Data,
        start: @escaping @Sendable (Data) async throws -> Data,
        outputChunk: @escaping @Sendable (Data) async throws -> Data,
        commandOutputChunk: @escaping @Sendable (Data) async throws -> Data = { _ in
            throw HomebrewRemoteOperationClientError.deliveryFailed
        },
        result: @escaping @Sendable (Data) async throws -> Data,
        commandResult: @escaping @Sendable (Data) async throws -> Data = { _ in
            throw HomebrewRemoteOperationClientError.deliveryFailed
        },
        failure: @escaping @Sendable (Data) async throws -> Data = { _ in
            throw HomebrewRemoteOperationClientError.deliveryFailed
        },
        commandFailure: @escaping @Sendable (Data) async throws -> Data = { _ in
            throw HomebrewRemoteOperationClientError.deliveryFailed
        },
        confirmSession: @escaping @Sendable () async throws -> Void = {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    ) {
        self.receiveCommandOffer = receiveCommandOffer
        self.receiveOffer = receiveOffer
        self.acknowledge = acknowledge
        self.start = start
        self.outputChunk = outputChunk
        self.commandOutputChunk = commandOutputChunk
        self.result = result
        self.commandResult = commandResult
        self.failure = failure
        self.commandFailure = commandFailure
        self.confirmSession = confirmSession
    }
}

package enum HomebrewRemoteOffer: Equatable, Sendable {
    case command(CommandOfferV1)
    case operation(OperationOfferV1)
    // Keep the transport bytes alongside the decoded offer.  A tap journal's
    // acknowledgement is custody of this authenticated body, not an encoding
    // chosen later by the endpoint.
    case tap(TapOperationOfferV1, exactOfferBytes: Data)
}

package enum HomebrewRemoteOperationClientError: Error, Equatable, Sendable {
    case invalidOffer
    case invalidReceipt
    case deliveryFailed
    case cancelled
    /// The server judged the report and refused it.
    case refused
    /// An operation route refused a new session too. This judges the report only
    /// if the server is still accepting new sessions.
    case unauthorized
}

// This client has no URL, credential, logging, or process-launch responsibility.
// It only replays exact typed protocol messages through authenticated HTTP ports.
package struct HomebrewRemoteOperationClient: Sendable {
    private let ports: HomebrewRemoteOperationHTTPPorts
    private let now: @Sendable () -> UInt64
    private let random: @Sendable () -> Double
    private let wait: @Sendable (TimeInterval) async -> Void

    package init(
        ports: HomebrewRemoteOperationHTTPPorts,
        now: @escaping @Sendable () -> UInt64,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0 ..< 1) },
        wait: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            // Task.sleep observes cancellation. retry checks cancellation again after
            // the injected wait so test doubles may remain non-throwing.
            try? await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.ports = ports
        self.now = now
        self.random = random
        self.wait = wait
    }

    package func confirmSession() async throws {
        try await ports.confirmSession()
    }

    package func receiveOffer() async throws -> OperationOfferV1? {
        guard let bytes = try await retry(ports.receiveOffer) else { return nil }
        do {
            let offer = try decodeOperationOfferV1(bytes)
            guard offer.leaseExpiresAt > now() else {
                throw HomebrewRemoteOperationClientError.invalidOffer
            }
            return offer
        } catch let error as HomebrewRemoteOperationClientError {
            throw error
        } catch {
            throw HomebrewRemoteOperationClientError.invalidOffer
        }
    }

    // There is intentionally one offer poller.  A command is fetched first,
    // then the existing mutation offer path is considered only when no command
    // is present, so the two paths cannot race each other in the daemon.
    package func receiveNextOffer(
        skippingCommand: @Sendable (CommandOfferV1) -> Bool = { _ in false }
    ) async throws -> HomebrewRemoteOffer? {
        if let command = try await receiveCommandOffer(skipping: skippingCommand) {
            return .command(command)
        }
        guard let bytes = try await retry(ports.receiveOffer) else { return nil }
        if let offer = try? decodeOperationOfferV1(bytes) {
            guard offer.leaseExpiresAt > now() else {
                throw HomebrewRemoteOperationClientError.invalidOffer
            }
            return .operation(offer)
        }
        do {
            let offer = try decodeTapOperationOfferV1(bytes)
            guard offer.leaseExpiresAt > now() else {
                throw HomebrewRemoteOperationClientError.invalidOffer
            }
            return .tap(offer, exactOfferBytes: bytes)
        } catch {
            throw HomebrewRemoteOperationClientError.invalidOffer
        }
    }

    /// Polls the command route alone, for when package work has to wait.
    package func receiveCommandOffer(
        skipping: @Sendable (CommandOfferV1) -> Bool
    ) async throws -> CommandOfferV1? {
        guard let bytes = try await retry(ports.receiveCommandOffer) else { return nil }
        do {
            let offer = try decodeCommandOfferV1(bytes)
            guard offer.leaseExpiresAt > now() else {
                throw HomebrewRemoteOperationClientError.invalidOffer
            }
            // A command whose report was given up must not hide the other work.
            return skipping(offer) ? nil : offer
        } catch let error as HomebrewRemoteOperationClientError {
            throw error
        } catch {
            throw HomebrewRemoteOperationClientError.invalidOffer
        }
    }

    package func acknowledge(
        _ request: OperationAcknowledgementRequestV1
    ) async throws -> OperationAcknowledgementReceiptV1 {
        let bytes = try acknowledgementBytes(request)
        return try await acknowledge(requestBytes: bytes)
    }

    package func acknowledge(
        requestBytes: Data
    ) async throws -> OperationAcknowledgementReceiptV1 {
        try await acknowledgeExact(requestBytes: requestBytes).receipt
    }

    // Tap custody needs the transport response itself, not a re-encoding of a
    // decoded receipt.  Retain it only after validating its binding.
    package func acknowledgeExact(
        requestBytes: Data
    ) async throws -> (receipt: OperationAcknowledgementReceiptV1, bytes: Data) {
        let request: OperationAcknowledgementRequestV1
    do { request = try decodeOperationAcknowledgementRequestV1(requestBytes) } catch {
      throw HomebrewRemoteOperationClientError.deliveryFailed
    }
        let response = try await retry { try await ports.acknowledge(requestBytes) }
        do {
            let receipt = try decodeOperationAcknowledgementReceiptV1(response)
            guard receipt.operationId == request.operationId,
                  receipt.deliveryAttemptId == request.deliveryAttemptId,
                  receipt.offerDigest == request.offerDigest,
                  receipt.journalDigest == request.journalDigest
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return (receipt, response)
        } catch {
            throw HomebrewRemoteOperationClientError.invalidReceipt
        }
    }

    package func start(_ request: OperationStartRequestV1) async throws -> OperationStartReceiptV1 {
        let bytes = try startBytes(request)
        return try await start(requestBytes: bytes)
    }

    package func start(requestBytes: Data) async throws -> OperationStartReceiptV1 {
        try await startExact(requestBytes: requestBytes).receipt
    }

    package func startExact(
        requestBytes: Data
    ) async throws -> (receipt: OperationStartReceiptV1, bytes: Data) {
        let request: OperationStartRequestV1
    do { request = try decodeOperationStartRequestV1(requestBytes) } catch {
      throw HomebrewRemoteOperationClientError.deliveryFailed
    }
        let response = try await retry { try await ports.start(requestBytes) }
        do {
            let receipt = try decodeOperationStartReceiptV1(response)
            guard receipt.operationId == request.operationId,
                  receipt.deliveryAttemptId == request.deliveryAttemptId,
                  receipt.offerDigest == request.offerDigest,
                  receipt.policyIdentity == request.policyIdentity
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return (receipt, response)
        } catch {
            throw HomebrewRemoteOperationClientError.invalidReceipt
        }
    }

    package func sendOutputChunk(
        _ chunk: OperationOutputChunkV1
    ) async throws -> OperationOutputChunkReceiptV1 {
        let bytes = try outputChunkBytes(chunk)
    return try await sendOutputChunk(chunkBytes: bytes)
  }

  package func sendOutputChunk(
    chunkBytes: Data
  ) async throws -> OperationOutputChunkReceiptV1 {
    let chunk: OperationOutputChunkV1
    do { chunk = try decodeOperationOutputChunkV1(chunkBytes) } catch {
      throw HomebrewRemoteOperationClientError.deliveryFailed
    }
    let response = try await retry { try await ports.outputChunk(chunkBytes) }
        do {
            let receipt = try decodeOperationOutputChunkReceiptV1(response)
            guard receipt.operationId == chunk.operationId,
                  receipt.deliveryAttemptId == chunk.deliveryAttemptId,
                  receipt.offerDigest == chunk.offerDigest,
                  receipt.ordinal == chunk.ordinal,
                  receipt.payloadDigest == chunk.payloadDigest
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return receipt
        } catch {
            throw HomebrewRemoteOperationClientError.invalidReceipt
        }
    }

    package func sendResult(_ result: OperationResultV1) async throws -> OperationResultReceiptV1 {
        let bytes = try resultBytes(result)
        return try await sendResult(resultBytes: bytes)
    }

    package func sendCommandResult(
        _ result: CommandResultV1
    ) async throws -> CommandResultReceiptV1 {
        let bytes = try commandResultBytes(result)
        return try await sendCommandResult(resultBytes: bytes)
    }

    package func sendCommandResult(
        resultBytes: Data
    ) async throws -> CommandResultReceiptV1 {
        let result: CommandResultV1
        do { result = try decodeCommandResultV1(resultBytes) } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
        let response = try await retry { try await ports.commandResult(resultBytes) }
        do {
            let receipt = try decodeCommandResultReceiptV1(response)
            let manifestDigest = try digestText(.outputManifest(result.outputManifest))
            guard receipt.operationId == result.operationId,
                  receipt.deliveryAttemptId == result.deliveryAttemptId,
                  receipt.offerDigest == result.offerDigest,
                  receipt.outputManifestDigest == manifestDigest
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return receipt
        } catch {
            throw HomebrewRemoteOperationClientError.invalidReceipt
        }
    }

    package func sendCommandOutputChunk(chunkBytes: Data) async throws -> OperationOutputChunkReceiptV1 {
        let chunk: OperationOutputChunkV1
        do { chunk = try decodeOperationOutputChunkV1(chunkBytes) } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
        let response = try await retry { try await ports.commandOutputChunk(chunkBytes) }
        do {
            let receipt = try decodeOperationOutputChunkReceiptV1(response)
            guard receipt.operationId == chunk.operationId,
                  receipt.deliveryAttemptId == chunk.deliveryAttemptId,
                  receipt.offerDigest == chunk.offerDigest,
                  receipt.ordinal == chunk.ordinal,
                  receipt.payloadDigest == chunk.payloadDigest
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return receipt
        } catch { throw HomebrewRemoteOperationClientError.invalidReceipt }
    }

    package func sendResult(resultBytes: Data) async throws -> OperationResultReceiptV1 {
        try await sendResultExact(resultBytes: resultBytes).receipt
    }

    package func sendResultExact(
        resultBytes: Data
    ) async throws -> (receipt: OperationResultReceiptV1, bytes: Data) {
        let result: OperationResultV1
    do { result = try decodeOperationResultV1(resultBytes) } catch {
      throw HomebrewRemoteOperationClientError.deliveryFailed
    }
        let response = try await retry { try await ports.result(resultBytes) }
        do {
            let receipt = try decodeOperationResultReceiptV1(response)
            let manifestDigest = try digestText(.outputManifest(result.outputManifest))
            guard receipt.operationId == result.operationId,
                  receipt.deliveryAttemptId == result.deliveryAttemptId,
                  receipt.offerDigest == result.offerDigest,
                  receipt.containmentReportDigest == result.containmentReportDigest,
                  receipt.outputManifestDigest == manifestDigest
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return (receipt, response)
        } catch {
            throw HomebrewRemoteOperationClientError.invalidReceipt
        }
    }

    package func sendFailure(requestBytes: Data) async throws -> OperationFailureReceiptV1 {
        try await sendFailureExact(requestBytes: requestBytes).receipt
    }

    package func sendFailureExact(
        requestBytes: Data
    ) async throws -> (receipt: OperationFailureReceiptV1, bytes: Data) {
        let request: OperationFailureRequestV1
    do { request = try decodeOperationFailureRequestV1(requestBytes) } catch {
      throw HomebrewRemoteOperationClientError.deliveryFailed
    }

        let response = try await retry { try await ports.failure(requestBytes) }
        do {
            let receipt = try decodeOperationFailureReceiptV1(response)
            guard receipt.operationId == request.operationId,
                  receipt.deliveryAttemptId == request.deliveryAttemptId,
                  receipt.offerDigest == request.offerDigest,
                  receipt.journalDigest == request.journalDigest,
                  receipt.stage == request.stage,
                  receipt.failureReason == request.failureReason
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return (receipt, response)
        } catch {
            throw HomebrewRemoteOperationClientError.invalidReceipt
        }
    }

    package func sendCommandFailure(requestBytes: Data) async throws -> OperationFailureReceiptV1 {
        let request: OperationFailureRequestV1
        do { request = try decodeOperationFailureRequestV1(requestBytes) } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
        let response = try await retry { try await ports.commandFailure(requestBytes) }
        do {
            let receipt = try decodeOperationFailureReceiptV1(response)
            guard receipt.operationId == request.operationId,
                  receipt.deliveryAttemptId == request.deliveryAttemptId,
                  receipt.offerDigest == request.offerDigest,
                  receipt.journalDigest == request.journalDigest,
                  receipt.stage == request.stage,
                  receipt.failureReason == request.failureReason
            else { throw HomebrewRemoteOperationClientError.invalidReceipt }
            return receipt
        } catch { throw HomebrewRemoteOperationClientError.invalidReceipt }
    }

    // Outbound JSON is untrusted until it has passed the protocol's concrete strict
    // decoder. This keeps malformed typed values from reaching a transport port.
    private func acknowledgementBytes(_ request: OperationAcknowledgementRequestV1) throws -> Data {
        do {
            let bytes = try JSONEncoder().encode(request)
            guard try decodeOperationAcknowledgementRequestV1(bytes) == request else {
                throw HomebrewRemoteOperationClientError.deliveryFailed
            }
            return bytes
        } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    }

    private func startBytes(_ request: OperationStartRequestV1) throws -> Data {
        do {
            let bytes = try JSONEncoder().encode(request)
            guard try decodeOperationStartRequestV1(bytes) == request else {
                throw HomebrewRemoteOperationClientError.deliveryFailed
            }
            return bytes
        } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    }

    private func outputChunkBytes(_ chunk: OperationOutputChunkV1) throws -> Data {
        do {
            let bytes = try JSONEncoder().encode(chunk)
            guard try decodeOperationOutputChunkV1(bytes) == chunk else {
                throw HomebrewRemoteOperationClientError.deliveryFailed
            }
            return bytes
        } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    }

    private func resultBytes(_ result: OperationResultV1) throws -> Data {
        do {
            let bytes = try JSONEncoder().encode(result)
            guard try decodeOperationResultV1(bytes) == result else {
                throw HomebrewRemoteOperationClientError.deliveryFailed
            }
            return bytes
        } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    }

    private func commandResultBytes(_ result: CommandResultV1) throws -> Data {
        do {
            let bytes = try JSONEncoder().encode(result)
            guard try decodeCommandResultV1(bytes) == result else {
                throw HomebrewRemoteOperationClientError.deliveryFailed
            }
            return bytes
        } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    }

    private func digestText(_ message: OperationMessageV1) throws -> String {
    do {
      return DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(try hashOperationV1(message))
    } catch {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
    }

    private func retry<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let maximum = OperationTransportLimitsV1.maximumDeliveryAttempts
        for attempt in 0 ..< maximum {
            guard !Task.isCancelled else { throw HomebrewRemoteOperationClientError.cancelled }
            do { return try await operation() } catch HomebrewRemoteOperationClientError.refused {
                // Sending the same bytes again at once cannot change a judgement.
                throw HomebrewRemoteOperationClientError.refused
            } catch HomebrewRemoteOperationClientError.unauthorized {
                throw HomebrewRemoteOperationClientError.unauthorized
            } catch {
                if Task.isCancelled { throw HomebrewRemoteOperationClientError.cancelled }
                guard attempt + 1 < maximum else {
                    throw HomebrewRemoteOperationClientError.deliveryFailed
                }
                let multiplier = UInt64(1) << min(attempt, 63)
                let proposed = OperationTransportLimitsV1.retryBaseSeconds
                    .multipliedReportingOverflow(by: multiplier)
                let delay = min(
                    OperationTransportLimitsV1.retryMaximumSeconds,
                    proposed.overflow ? OperationTransportLimitsV1.retryMaximumSeconds : proposed.partialValue
                )
                // Spread clients after a common outage without shortening a
                // protocol wait or exceeding the maximum delivery delay.
                let jittered = Double(delay) * (1 + random() / 4)
                await wait(min(jittered, Double(OperationTransportLimitsV1.retryMaximumSeconds)))
                guard !Task.isCancelled else {
                    throw HomebrewRemoteOperationClientError.cancelled
                }
            }
        }
        throw HomebrewRemoteOperationClientError.deliveryFailed
    }
}
