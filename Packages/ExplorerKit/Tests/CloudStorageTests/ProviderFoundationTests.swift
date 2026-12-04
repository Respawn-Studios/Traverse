@testable import CloudStorage
import Foundation
import Testing

@Suite("ProviderFoundation")
struct ProviderFoundationTests {
    private enum TestFailure: Error, Equatable, Sendable {
        case busy, closed, lostCustody, overlapping, capacityReached, unavailable, preflightRejected
    }

    private struct TestIntent: PrivateProviderIntent {
        static let maximumBytes = 4 << 10
        let id: UUID
        let account: Data
        let target: String

        var recordName: String { "test-intent-\(id.uuidString).json" }

        func validate() throws {
            guard account.count == 32, !target.isEmpty else { throw TestFailure.unavailable }
        }

        func overlaps(_ other: Self) -> Bool { target == other.target }
    }

    private actor SlotHarness {
        private var slot = ProviderSessionSlot()

        func run<Value: Sendable>(
            deliveringSettlement: Bool = false,
            _ work: @escaping @Sendable () async throws -> Value
        ) async throws -> Value {
            let lease = try slot.start(busyError: TestFailure.busy, work)
            defer { slot.finish(id: lease.id) }
            let value = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
            guard slot.generation == lease.expectedGeneration else { throw TestFailure.closed }
            return value
        }

        func disconnect() async {
            let stopping = slot.invalidate()
            await stopping?.drain()
            slot.finishDrain(stopping)
        }

        var isBusy: Bool { slot.isBusy }
    }

    private actor Counter {
        var submits = 0
        var verifies = 0
        func incrementSubmits() { submits += 1 }
        func incrementVerifies() { verifies += 1 }
    }

    private func makeJournal(in directory: URL) -> ProviderIntentJournal<TestIntent, TestFailure> {
        ProviderIntentJournal(
            stateDirectory: directory,
            namespace: .init(
                leaf: "provider-foundation-tests",
                marker: ".traverse-foundation-test-v1",
                markerBytes: Data("Traverse foundation test v1\n".utf8)
            ),
            overlapping: .overlapping,
            capacityReached: .capacityReached,
            unavailable: .unavailable
        )
    }

    @Test("ProviderSessionSlot rejects concurrent work and drains on disconnect")
    func sessionSlotSingleFlightAndDisconnect() async throws {
        let harness = SlotHarness()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        let first = Task {
            try await harness.run {
                started.continuation.yield()
                for await _ in release.stream { break }
                return 42
            }
        }
        for await _ in started.stream { break }
        #expect(await harness.isBusy)

        await #expect(throws: TestFailure.busy) {
            _ = try await harness.run { 99 }
        }

        release.continuation.finish()
        let result = try await first.value
        #expect(result == 42)
        #expect(await !harness.isBusy)

        // Verify disconnect rotates generation and drains in-flight task.
        let started2 = AsyncStream<Void>.makeStream()
        let second = Task {
            try await harness.run {
                started2.continuation.yield()
                try await Task.sleep(for: .seconds(5))
                return 7
            }
        }
        for await _ in started2.stream { break }
        await harness.disconnect()
        #expect(await !harness.isBusy)
        await #expect(throws: (any Error).self) {
            _ = try await second.value
        }
    }

    @Test("ProviderIntentJournal rejects overlapping intents")
    func journalRejectsOverlappingIntents() async throws {
        let dir = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: dir) }
        let journal = makeJournal(in: dir)
        let account = Data(repeating: 0xAB, count: 32)
        let first = TestIntent(id: UUID(), account: account, target: "doc.txt")
        let second = TestIntent(id: UUID(), account: account, target: "doc.txt")

        let held = try await journal.add(first)
        defer { withExtendedLifetime(held) {} }

        await #expect(throws: TestFailure.overlapping) {
            _ = try await journal.add(second)
        }
        #expect(await journal.retireSettled(held))
        #expect(try await journal.pending(account: account).isEmpty)
    }

    @Test("executeCustodiedWrite aborts before submission when custody is lost or preflight fails")
    func custodiedWritePreSubmissionPaths() async throws {
        let dir = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: dir) }
        let journal = makeJournal(in: dir)
        let account = Data(repeating: 0x11, count: 32)
        let counter = Counter()

        // Custody lost immediately.
        let intent1 = TestIntent(id: UUID(), account: account, target: "a.txt")
        let outcome1: ProviderWriteSettlement<String, TestIntent> = try await journal.executeCustodiedWrite(
            intent1,
            confirming: { false },
            submit: { _ in await counter.incrementSubmits(); return .acknowledged(()) },
            verify: { _, _ in await counter.incrementVerifies(); return "ok" }
        )
        if case .notSubmitted(let retained) = outcome1 {
            #expect(!retained)
        } else {
            Issue.record("Expected notSubmitted when custody is false")
        }
        #expect(await counter.submits == 0)
        #expect(try await journal.pending(account: account).isEmpty)

        // Preflight throws -> retires record and rethrows without submitting.
        let intent2 = TestIntent(id: UUID(), account: account, target: "b.txt")
        await #expect(throws: TestFailure.preflightRejected) {
            let _: ProviderWriteSettlement<String, TestIntent> = try await journal.executeCustodiedWrite(
                intent2,
                confirming: { true },
                preflight: { _ in throw TestFailure.preflightRejected },
                submit: { _ in await counter.incrementSubmits(); return .acknowledged(()) },
                verify: { _, _ in "ok" }
            )
        }
        #expect(await counter.submits == 0)
        #expect(try await journal.pending(account: account).isEmpty)
    }

    @Test("executeCustodiedWrite handles declined, verified, and uncertain outcomes with cold readback")
    func custodiedWriteSettlementAndColdReadback() async throws {
        let dir = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: dir) }
        let journal = makeJournal(in: dir)
        let account = Data(repeating: 0x22, count: 32)
        let counter = Counter()

        // Declined -> retires record without verify.
        let declinedIntent = TestIntent(id: UUID(), account: account, target: "declined.txt")
        let declinedOutcome: ProviderWriteSettlement<String, TestIntent> = try await journal.executeCustodiedWrite(
            declinedIntent,
            confirming: { true },
            submit: { _ -> ProviderWriteSubmission<Void> in await counter.incrementSubmits(); return .declined },
            verify: { _, _ in await counter.incrementVerifies(); return "never" }
        )
        if case .declined(let retained) = declinedOutcome {
            #expect(!retained)
        } else {
            Issue.record("Expected declined outcome")
        }
        #expect(await counter.submits == 1)
        #expect(await counter.verifies == 0)
        #expect(try await journal.pending(account: account).isEmpty)

        // Acknowledged + verified -> retires record.
        let verifiedIntent = TestIntent(id: UUID(), account: account, target: "verified.txt")
        let verifiedOutcome: ProviderWriteSettlement<String, TestIntent> = try await journal.executeCustodiedWrite(
            verifiedIntent,
            confirming: { true },
            submit: { _ in await counter.incrementSubmits(); return .acknowledged("ack") },
            verify: { _, ack in await counter.incrementVerifies(); return ack + "-verified" }
        )
        if case .verified(let value, let retained) = verifiedOutcome {
            #expect(value == "ack-verified")
            #expect(!retained)
        } else {
            Issue.record("Expected verified outcome")
        }
        #expect(try await journal.pending(account: account).isEmpty)

        // Acknowledged + verify returns nil -> retains record without replaying write.
        let uncertainIntent = TestIntent(id: UUID(), account: account, target: "uncertain.txt")
        let uncertainOutcome: ProviderWriteSettlement<String, TestIntent> = try await journal.executeCustodiedWrite(
            uncertainIntent,
            confirming: { true },
            submit: { _ in await counter.incrementSubmits(); return .acknowledged(()) },
            verify: { _, _ in nil }
        )
        if case .needsReview(let retainedIntent) = uncertainOutcome {
            #expect(retainedIntent == uncertainIntent)
        } else {
            Issue.record("Expected needsReview outcome")
        }
        let pending = try await journal.pending(account: account)
        #expect(pending == [uncertainIntent])

        // Cold readback: unsettled state keeps record.
        let stillPending = try await journal.readBackPending(
            uncertainIntent,
            confirming: { true },
            lostCustodyError: TestFailure.lostCustody,
            observe: { _ in false },
            shouldRetire: { $0 }
        )
        #expect(!stillPending)
        #expect(try await journal.pending(account: account) == [uncertainIntent])

        // Cold readback: settled state retires record without replaying submit.
        let settled = try await journal.readBackPending(
            uncertainIntent,
            confirming: { true },
            lostCustodyError: TestFailure.lostCustody,
            observe: { _ in true },
            shouldRetire: { $0 }
        )
        #expect(settled)
        #expect(try await journal.pending(account: account).isEmpty)
        #expect(await counter.submits == 3)
    }
}
