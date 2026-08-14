import BrewMDMProtocol
import Foundation

// Binds the tap journal to the existing containment coordinator.  Current
// endpoint authority is checked at both preparation points; a policy refresh
// network failure is deliberately irrelevant because the coordinator checks
// the currently selected locally trusted policy instead.
package struct TapOperationContainmentAdapter: TapOperationContainmentCoordinating, Sendable {
    private let targetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding
    private let coordinator: HomebrewContainmentCoordinator
    private let recorder: any TapAttemptEventRecording

    package init(
        targetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding,
        coordinator: HomebrewContainmentCoordinator,
        recorder: any TapAttemptEventRecording = NoTapAttemptEventRecorder()
    ) {
        self.targetBindingProvider = targetBindingProvider
        self.coordinator = coordinator
        self.recorder = recorder
    }

    package func prepare(_ offer: TapOperationOfferV1) async throws -> Data {
        let binding = try await targetBindingProvider.currentTargetBinding()
        guard binding.endpointID == offer.targetBinding.endpointId,
              binding.deviceKeyID == offer.targetBinding.deviceKeyId,
              binding.deviceKeyFingerprint == offer.targetBinding.deviceKeyFingerprint,
              binding.authorityVersion == offer.targetBinding.authorityVersion
        else { throw HomebrewContainmentRemoteOperationError.targetAuthorityChanged }
        return try await coordinator.prepareTapOperation(offer)
    }

    package func reserveUnknownReport(for offer: TapOperationOfferV1) async throws -> Data {
        _ = try await prepare(offer)
        return try await coordinator.reserveTapUnknownReport(for: offer, recorder: recorder)
    }

    package func preStateChangedReport(
        for offer: TapOperationOfferV1, savedPreState: Data, fixedPlanBytes: Data
    ) async throws -> Data {
        _ = try await prepare(offer)
        return try await coordinator.reserveTapPreStateChangedReport(
            for: offer, savedPreState: savedPreState, fixedPlanBytes: fixedPlanBytes,
            recorder: recorder
        )
    }

    package func launch(
        _ offer: TapOperationOfferV1, acceptedStartPreState: Data, fixedPlanBytes: Data
    ) async throws -> Data {
        _ = try await prepare(offer)
        return try await coordinator.executeTapOperation(
            offer, acceptedStartPreState: acceptedStartPreState, fixedPlanBytes: fixedPlanBytes,
            recorder: recorder, finalTargetBindingProvider: targetBindingProvider
        )
    }

    package func recover(
        _ offer: TapOperationOfferV1, reservedUnknownReport: Data
    ) async throws -> Data {
        _ = try await prepare(offer)
        return try await coordinator.recoverTapOperation(offer, reservedUnknownReport: reservedUnknownReport)
    }

    package func deliver(_ durableReport: Data, offer: TapOperationOfferV1) async throws {
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                            boundary: .containmentDelivery, phase: .will)
        try await coordinator.deliverTapReport(durableReport, offer: offer, recorder: recorder)
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                            boundary: .containmentDelivery, phase: .did)
    }
}
