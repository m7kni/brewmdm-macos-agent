import BrewMDMLogging
import Foundation
import Testing

@Suite("closed endpoint logging")
struct BrewMDMEndpointLogTests {
    @Test("uses the compiled variant product namespace as the subsystem")
    func variantSubsystem() {
        let buildVariant = ProcessInfo.processInfo.environment["BREWMDM_BUILD_VARIANT"] ?? "production"
        let expectedSubsystem = buildVariant == "test" ? ["uk", "brewmdm"].joined(separator: ".") : "app.brewmdm"
        #expect(BrewMDMSystemEndpointLogger.subsystem == expectedSubsystem)
    }

    @Test("records render only closed public vocabulary")
    func closedRendering() throws {
        let record = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .policyReconciliationRefused,
            cause: .policyAuthorityChanged
        )

        #expect(record.level == .error)
        #expect(record.message == "event=policy-reconciliation-refused cause=policy-authority-changed")
    }

    @Test("unsupported recovery is a closed error-level refusal")
    func unsupportedRecoveryRefusalRendering() {
        let record = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .operationRecoveryRefused,
            cause: .unsupportedRecoveryVersion
        )

        #expect(record.level == .error)
        #expect(record.message == "event=operation-recovery-refused cause=unsupported-recovery-version")
    }

    @Test("command observation socket failures record a closed error type only")
    func commandObservationSocketFailureRendering() {
        let record = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .commandObservationSocketBindFailed,
            errorType: .posix
        )

        #expect(record.level == .error)
        #expect(record.message == "event=command-observation-socket-bind-failed error-type=posix")
    }

    @Test("the trust lineage a build verifies against is stated, not inferred")
    func trustLineageRendering() throws {
        let record = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .endpointUpdateTrustLineage,
            lineage: .production
        )

        #expect(record.level == .info)
        #expect(record.message == "event=endpoint-update-trust-lineage lineage=production")
    }

    @Test("process identity records have fixed event shapes and info severity")
    func processIdentityRecordShapes() {
        let records: [(BrewMDMEndpointLogRecord, String)] = [
            (
                .init(component: .daemon, event: .compiledProtocolRevision, protocolRevision: "6db5c3cda055ebb513e7e8233df8672ff34fd1dc"),
                "event=compiled-protocol-revision protocol-revision=6db5c3cda055ebb513e7e8233df8672ff34fd1dc"
            ),
            (.init(component: .daemon, event: .enrollmentIdentityProvider, enrollmentOrigin: .managedConfiguration, keyProvider: .rootHelper), "event=enrollment-identity-provider enrollment-origin=managed-configuration key-provider=root-helper"),
            (.init(component: .daemon, event: .policyTrustRoots, policyTrustRoots: .pinnedPolicyRoot), "event=policy-trust-roots policy-trust-roots=pinned-policy-root"),
            (.init(component: .daemon, event: .endpointUpdateAssessor, gatekeeper: .darwinSecurityAssessment, metadataReader: .xar), "event=endpoint-update-assessor gatekeeper=darwin-security-assessment metadata-reader=xar"),
            (.init(component: .daemon, event: .endpointUpdateTarget, packageIdentifier: "app.brewmdm.agent.production", developerTeamIdentifier: "ABCDE12345", agentVersion: "0.3.25", macOSVersion: "26.0.0"), "event=endpoint-update-target package-identifier=app.brewmdm.agent.production developer-team-identifier=ABCDE12345 agent-version=0.3.25 macos-version=26.0.0"),
        ]
        for (record, shape) in records {
            #expect(record.level == .info)
            #expect(record.message == shape)
        }
    }

    @Test("bounded HTTP causes reject values outside the protocol status range")
    func boundedHTTPStatus() throws {
        #expect(BrewMDMEndpointLogCause(httpStatusCode: 99) == nil)
        #expect(BrewMDMEndpointLogCause(httpStatusCode: 100) == .httpStatus(100))
        #expect(BrewMDMEndpointLogCause(httpStatusCode: 599) == .httpStatus(599))
        #expect(BrewMDMEndpointLogCause(httpStatusCode: 600) == nil)
    }

    @Test("inventory diagnostics cannot inject unbounded or non-vocabulary log content")
    func boundedInventoryDiagnostic() {
        let record = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryCollectionFailed,
            cause: .invalidInventorySourceDiagnostic(
                "LIMIT Exceeded\n@" + String(repeating: "A", count: 120)
            )
        )
        let expectedDiagnostic = "limit-exceeded--" + String(repeating: "a", count: 80)
        #expect(
            record.message
                == "event=inventory-collection-failed cause=invalid-inventory-source-\(expectedDiagnostic)"
        )
        #expect(
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .inventoryCollectionFailed,
                cause: .invalidInventorySourceDiagnostic("")
            ).message
                == "event=inventory-collection-failed cause=invalid-inventory-source-unclassified"
        )
    }

    @Test("routine root-helper completions are debug-level")
    func rootHelperRequestCompletionLevel() {
        let record = BrewMDMEndpointLogRecord(
            component: .rootHelper,
            event: .rootHelperRequestCompleted,
            disposition: .succeeded
        )

        #expect(record.level == .debug)
    }

    @Test("enrollment causes render as bounded vocabulary")
    func enrollmentCauseVocabulary() {
        let causes: [(BrewMDMEndpointLogCause, String)] = [
            (.enrollmentInvalidInput, "enrollment-invalid-input"),
            (.enrollmentTerminal, "enrollment-terminal"),
            (.enrollmentRetryablePreapproval, "enrollment-retryable-preapproval"),
            (.enrollmentRetryableCompletion, "enrollment-retryable-completion"),
            (
                .enrollmentActiveNameConflict,
                "enrollment-name-conflict-retire-existing-endpoint"
            ),
            (.enrollmentPreapprovalOutcomeUnknown, "enrollment-preapproval-outcome-unknown"),
            (.enrollmentConcurrentAction, "enrollment-concurrent-action"),
        ]

        for (cause, value) in causes {
            let record = BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .enrollmentRefused,
                cause: cause
            )
            #expect(record.message == "event=enrollment-refused cause=\(value)")
        }
    }

    @Test("a transient session retry is debug while persistent and terminal refusals are loud")
    func sessionRetrySeverityAndVocabulary() {
        let transient = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .sessionRetryScheduled,
            cause: .sessionTransient
        )
        let persistent = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .enrollmentRefused,
            cause: .sessionPersistent
        )
        let terminal = BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .enrollmentRefused,
            cause: .sessionTerminal
        )

        #expect(transient.level == .debug)
        #expect(transient.message == "event=session-retry-scheduled cause=session-transient")
        #expect(persistent.level == .error)
        #expect(persistent.message == "event=enrollment-refused cause=session-persistent")
        #expect(terminal.level == .error)
        #expect(terminal.message == "event=enrollment-refused cause=session-terminal")
    }

    @Test("catalogue causes and containment dispositions render as bounded vocabulary")
    func catalogueAndContainmentVocabulary() {
        let catalogueCauses: [(BrewMDMEndpointLogCause, String)] = [
            (.invalidOrigin, "invalid-origin"),
            (.requestTooLarge, "request-too-large"),
            (.responseTooLarge, "response-too-large"),
        ]
        let containmentDispositions: [(BrewMDMEndpointLogDisposition, String)] = [
            (.stateUnavailable, "state-unavailable"),
            (.requiredCaskInstallUnavailable, "required-cask-install-unavailable"),
            (.operationFailedClosed, "operation-failed-closed"),
        ]

        for (cause, value) in catalogueCauses {
            let record = BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .catalogueRequestFailed,
                cause: cause
            )
            #expect(record.message == "event=catalogue-request-failed cause=\(value)")
        }
        #expect(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .dependencyEdgesPublicationFailed,
            cause: .inventoryInvalidReport
        ).message == "event=dependency-edges-publication-failed cause=invalid-report")
        #expect(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .customAttributePublicationFailed,
            cause: .transportFailure
        ).message == "event=custom-attribute-publication-failed cause=transport-failure")
        for (disposition, value) in containmentDispositions {
            let record = BrewMDMEndpointLogRecord(
                component: .containment,
                event: .containmentTerminal,
                disposition: disposition
            )
            #expect(record.message == "event=containment-terminal disposition=\(value)")
        }
    }

    @Test("secret material is not representable in rendered records")
    func secretMaterialIsAbsent() throws {
        let records = [
            BrewMDMEndpointLogRecord(component: .daemon, event: .enrollmentRefused, cause: .bindingConflict),
            BrewMDMEndpointLogRecord(component: .daemon, event: .inventoryPublicationFailed, cause: .inventoryUnavailable),
            BrewMDMEndpointLogRecord(component: .daemon, event: .inventoryCollectionFailed, cause: .inventoryCommandFailed),
            BrewMDMEndpointLogRecord(component: .daemon, event: .catalogueQueryFailed, cause: .transportFailure),
            BrewMDMEndpointLogRecord(component: .containment, event: .containmentTerminal, disposition: .containmentBreach),
            BrewMDMEndpointLogRecord(component: .rootHelper, event: .rootHelperRequestRefused, cause: .invalidRequest),
        ]
        let forbidden = [
            "secret-session-token",
            "Bearer secret",
            "/run/brewmdm/credential",
            "private-key-material",
            "signature-material",
        ]

        for record in records {
            for secret in forbidden {
                #expect(!record.message.contains(secret))
            }
        }
    }
}
