import Synchronization
import Testing

@testable import BrewMDMDaemon

@Suite("synthetic machine reader binding observations")
struct ReaderBindingMachineRecordTests {
    private typealias Receiver = ReaderBindingMachineReceiver

    private static let fields = [
        "instanceId": "00112233-4455-6677-8899-aabbccddeeff",
        "deviceId": "22334455-6677-8899-aabb-ccddeeff0011",
        "enrolmentId": "55667788-99aa-4bcc-8dee-ff0011223344",
        "authenticationGeneration": "66778899-aabb-4cdd-8eff-001122334455",
    ]
    private static let context = Receiver.Context(
        reservedInstanceID: "00112233-4455-6677-8899-aabbccddeeff",
        reservedDeviceID: "22334455-6677-8899-aabb-ccddeeff0011",
        reservedKeyID: "33445566-7788-99aa-bbcc-ddeeff001122",
        enrolmentID: "55667788-99aa-4bcc-8dee-ff0011223344",
        authenticationGeneration: "66778899-aabb-4cdd-8eff-001122334455"
    )
    private static let otherID = "778899aa-bbcc-4dee-8011-223344556677"

    @Test("requires the exact reserved subject and consumes the read once")
    func matchesOnlyExactReservedSubject() async throws {
        let receiver = Receiver { Self.machine(Self.fields) }
        let read = try #require(await receiver.begin(matching: Self.context))
        #expect(await receiver.finishLocalCheck(read, matching: Self.context))
        #expect(!(await receiver.finishLocalCheck(read, matching: Self.context)))

        for field in Self.fields.keys.sorted() {
            let different = Self.fields.merging([field: Self.otherID]) { _, other in other }
            let wrongSubject = Receiver { Self.machine(different) }
            #expect(await wrongSubject.begin(matching: Self.context) == nil, "mismatched \(field)")
        }

        let superseded = try #require(await receiver.begin(matching: Self.context))
        let nextRead = try #require(await receiver.begin(matching: Self.context))
        #expect(!(await receiver.finishLocalCheck(superseded, matching: Self.context)))
        let replacedKey = Receiver.Context(
            reservedInstanceID: Self.context.reservedInstanceID,
            reservedDeviceID: Self.context.reservedDeviceID,
            reservedKeyID: Self.otherID,
            enrolmentID: Self.context.enrolmentID,
            authenticationGeneration: Self.context.authenticationGeneration
        )
        #expect(!(await receiver.finishLocalCheck(nextRead, matching: replacedKey)))
        #expect(!(await receiver.finishLocalCheck(nextRead, matching: Self.context)))
    }

    @Test("refuses non-machine sources and open or non-canonical dictionaries")
    func rejectsNonMachineAndMalformedObservations() async {
        let fields = Self.fields
        let observations: [(String, Receiver.Observation?)] = [
            ("absent", nil),
            ("ordinary default", .init(fields, scope: .machine, forced: false)),
            ("forced user scope", .init(fields, scope: .user, forced: true)),
            ("force alone", .init(fields, scope: .unknown, forced: true)),
            ("ordinary enrolment dictionary", Self.machine(["origin": "https://agent.example", "token": "fixture"])),
            ("extra key ID", Self.machine(fields.merging(["keyId": Self.context.reservedKeyID]) { first, _ in first })),
            ("missing generation", Self.machine(fields.filter { $0.key != "authenticationGeneration" })),
            ("non-string", Self.machine(fields.mapValues { $0 as Any }.merging(["deviceId": 7]) { _, other in other })),
        ]
        for (label, observation) in observations {
            let receiver = Receiver { observation }
            #expect(await receiver.begin(matching: Self.context) == nil, "\(label)")
        }
    }

    @Test("non-canonical coordinates refuse even when the expected text agrees", arguments: [
        "66778899-AABB-4CDD-8EFF-001122334455",
        "00000000-0000-0000-0000-000000000000",
    ])
    func rejectsMatchingNonCanonicalUUID(_ generation: String) async {
        let fields = Self.fields.merging(["authenticationGeneration": generation]) { _, other in other }
        let matching = Receiver.Context(
            reservedInstanceID: Self.context.reservedInstanceID,
            reservedDeviceID: Self.context.reservedDeviceID,
            reservedKeyID: Self.context.reservedKeyID,
            enrolmentID: Self.context.enrolmentID,
            authenticationGeneration: generation
        )
        let receiver = Receiver { Self.machine(fields) }
        #expect(await receiver.begin(matching: matching) == nil)
    }

    enum HeldReadChange: CaseIterable, Equatable, Sendable {
        case unchanged
        case removed
        case replaced
        case replacedWithMatchingContext
    }

    @Test("a held read is checked against the current source, not its first sample", arguments: HeldReadChange.allCases)
    func rechecksHeldReadAfterRemovalOrReplacement(_ change: HeldReadChange) async throws {
        let initial = Self.machine(Self.fields)
        let observation = Mutex<Receiver.Observation?>(initial)
        let receiver = Receiver { observation.withLock { $0 } }
        let read = try #require(await receiver.begin(matching: Self.context))
        let completionContext = Receiver.Context(
            reservedInstanceID: Self.context.reservedInstanceID,
            reservedDeviceID: Self.context.reservedDeviceID,
            reservedKeyID: Self.context.reservedKeyID,
            enrolmentID: Self.context.enrolmentID,
            authenticationGeneration: change == .replacedWithMatchingContext ? Self.otherID : Self.context.authenticationGeneration
        )
        let (result, release) = AsyncStream<Void>.makeStream()
        let pending = Task {
            for await _ in result {
                return await receiver.finishLocalCheck(read, matching: completionContext)
            }
            return false
        }

        observation.withLock {
            switch change {
            case .unchanged: break
            case .removed: $0 = nil
            case .replaced, .replacedWithMatchingContext:
                $0 = Self.machine(Self.fields.merging(["authenticationGeneration": Self.otherID]) { _, other in other })
            }
        }
        // Release exactly the same completion signal in each arm. It is not a
        // transport reply, a signature, or evidence about macOS preferences.
        release.yield(())
        release.finish()
        #expect(await pending.value == (change == .unchanged))

        if change == .replacedWithMatchingContext {
            // The new inputs match each other, but not the context that started the held read.
            let freshRead = try #require(await receiver.begin(matching: completionContext))
            #expect(await receiver.finishLocalCheck(freshRead, matching: completionContext))
        }
        observation.withLock { $0 = initial }
        #expect(!(await receiver.finishLocalCheck(read, matching: Self.context)))
    }

    @Test("a restarted receiver cannot consume an old read")
    func restartAndInvalidationDiscardPendingRead() async throws {
        let initial = Self.machine(Self.fields)
        let observation = Mutex<Receiver.Observation?>(initial)
        let receiver = Receiver { observation.withLock { $0 } }
        let read = try #require(await receiver.begin(matching: Self.context))
        observation.withLock { $0 = nil }
        await receiver.invalidate()

        let restarted = Receiver { observation.withLock { $0 } }
        #expect(await restarted.begin(matching: Self.context) == nil)
        #expect(!(await restarted.finishLocalCheck(read, matching: Self.context)))

        observation.withLock { $0 = initial }
        #expect(!(await receiver.finishLocalCheck(read, matching: Self.context)))
        let freshRead = try #require(await restarted.begin(matching: Self.context))
        #expect(!(await restarted.finishLocalCheck(read, matching: Self.context)))
        #expect(await restarted.finishLocalCheck(freshRead, matching: Self.context))
    }

    private static func machine(_ value: Any) -> Receiver.Observation {
        .init(value, scope: .machine, forced: true)
    }
}
