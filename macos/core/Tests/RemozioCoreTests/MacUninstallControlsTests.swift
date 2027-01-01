import Foundation
import Security
import Synchronization
import XCTest
@testable import RemozioCore

final class MacUninstallControlsTests: XCTestCase {
    private final class Events: Sendable {
        private let storage = Mutex<[String]>([])
        func append(_ event: String) { storage.withLock { $0.append(event) } }
        var all: [String] { storage.withLock { $0 } }
    }

    private final class Driver: MacSetupRecoveryChannelDriver, Sendable {
        let events: Events
        static let form = Data(repeating: 3, count: MemoryLayout<AuthorizationExternalForm>.size)
        private let status: Mutex<[Data]>
        private let advances: Mutex<[SetupClientReply]>

        init(events: Events, status: [Data], advances: [SetupClientReply] = []) {
            self.events = events; self.status = Mutex(status); self.advances = Mutex(advances)
        }
        func activate(onClose: @escaping @Sendable () -> Void) {}
        func peer() throws -> XPCPeerCredentials { .init(processID: 45, userID: 0, auditSessionID: 55) }
        func close() {}
        func send(_ call: MacSetupRecoveryCall, reply: @escaping @Sendable (SetupClientReply) -> Void) {
            guard case .uninstall(let operation) = call else { reply(.failed); return }
            switch operation {
            case .status:
                events.append("status")
                reply(status.withLock { $0.isEmpty ? .failed : .progress($0.removeFirst()) })
            case .begin(let authorization):
                events.append("begin")
                XCTAssertEqual(authorization, Self.form)
                reply(.progress(try? SetupUninstallWire.status(.admissionClosed)))
            case .advance:
                events.append("advance")
                reply(advances.withLock { $0.isEmpty ? .failed : $0.removeFirst() })
            case .repair(let authorization):
                events.append("repair")
                XCTAssertEqual(authorization, Self.form)
                reply(advances.withLock { $0.isEmpty ? .failed : $0.removeFirst() })
            }
        }
    }

    @MainActor private func harness(status: [Data], advances: [SetupClientReply] = [],
        prepare: @escaping @MainActor () async throws -> Void = {},
        finish: @escaping @MainActor (UUID, FileHandle) async throws -> Bool = { _, _ in true }) -> (MacUninstallControls, Events) {
        let events = Events()
        let driver = Driver(events: events, status: status, advances: advances)
        let controls = MacUninstallControls(openChannel: { MacSetupRecoveryChannel(lane: .uninstall, driver: driver) },
            makeAuthorization: {
                .init(prepare: { events.append("authorize"); try await prepare() },
                      readForm: { events.append("export"); return Driver.form }, close: {})
            }, finishRemoval: finish)
        return (controls, events)
    }

    /// Answers each read in turn, and ends the watch after the last one. A nil answer means that the service cannot be reached.
    @MainActor private func watch(_ answers: [Data?]) async -> (MacUnfinishedUninstall, seen: [Bool], reads: Int, Events) {
        let events = Events()
        var answers = answers, seen: [Bool] = [], reads = 0
        var observe: @MainActor () -> Void = {}
        let unfinished = MacUnfinishedUninstall(openChannel: {
            reads += 1
            guard let answer = answers.removeFirst() else { throw AdministrativeSetupChannelError.closed }
            return MacSetupRecoveryChannel(lane: .uninstall, driver: Driver(events: events, status: [answer]))
        }, pause: {
            observe()
            if answers.isEmpty { throw CancellationError() }
        })
        observe = { seen.append(unfinished.found) }
        await unfinished.watch()
        return (unfinished, seen, reads, events)
    }

    @MainActor func testTheMainWindowOnlyReadsAnUnfinishedUninstall() async throws {
        for (status, expected): (UninstallDrainStatus, Bool) in [(.admissionClosed, true), (.activityQuiesced, true), (.removalCommitted, true),
            (.inactive, false), (.activityTimedOut, false), (.recoveryRequired, false), (.cancelOnly, false), (.repairRequired, false), (.repairAvailable, false)] {
            let (unfinished, _, _, events) = await watch([try SetupUninstallWire.status(status)])
            XCTAssertEqual(unfinished.found, expected, "\(status)")
            XCTAssertEqual(unfinished.needsRepair, status == .repairRequired || status == .repairAvailable, "\(status)")
            XCTAssertEqual(unfinished.canRepair, status == .repairAvailable, "\(status)")
            XCTAssertEqual(events.all, ["status"])
        }
    }

    @MainActor func testAReadableSetupEndsAnEarlierRepairAnswer() async throws {
        let (unfinished, _, _, _) = await watch([try SetupUninstallWire.status(.repairAvailable)])
        XCTAssertTrue(unfinished.needsRepair)
        XCTAssertTrue(unfinished.canRepair)
        unfinished.setupCouldBeRead()
        XCTAssertFalse(unfinished.needsRepair)
        XCTAssertFalse(unfinished.canRepair)
    }

    @MainActor private func repair(status: [UninstallDrainStatus], reply: Data? = nil, denied: Bool = false) async throws -> (MacRepairControls, [String]) {
        let events = Events()
        let driver = Driver(events: events, status: try status.map { try SetupUninstallWire.status($0) }, advances: reply.map { [.progress($0)] } ?? [])
        let controls = MacRepairControls(openChannel: { MacSetupRecoveryChannel(lane: .uninstall, driver: driver) }, makeAuthorization: {
            .init(prepare: {
                events.append("authorize")
                if denied { throw SetupAdministratorAuthorizationError.denied(errAuthorizationCanceled) }
            }, readForm: { events.append("export"); return Driver.form }, close: { events.append("release") })
        })
        XCTAssertTrue(controls.canStart)
        await controls.repair()
        return (controls, events.all)
    }

    @MainActor func testARepairChecksTheServiceBeforeAndAfterTheAdministratorPrompt() async throws {
        let (controls, events) = try await repair(status: [.repairAvailable, .repairAvailable], reply: SetupUninstallWire.repaired(2))
        XCTAssertEqual(controls.state, .repaired(2))
        XCTAssertFalse(controls.canStart)
        XCTAssertEqual(events, ["status", "authorize", "status", "export", "repair", "release"])
    }

    @MainActor func testARepairThatCannotStartAsksForNoPassword() async throws {
        for (status, problem, again): (UninstallDrainStatus, SetupUninstallReplyError, Bool) in [
            (.retry, .repairBusy, true), (.repairRequired, .notRepairable, false), (.inactive, .notRepairable, false)] {
            let (controls, events) = try await repair(status: [status])
            XCTAssertEqual(controls.state, .failed(problem), "\(status)")
            XCTAssertEqual(controls.canStart, again, "\(status)")
            XCTAssertEqual(events, ["status"])
        }
    }

    @MainActor func testADeniedOrBusyRepairCanBeTriedAgain() async throws {
        let (denied, events) = try await repair(status: [.repairAvailable], denied: true)
        XCTAssertEqual(denied.state, .failed(.authorizationDenied))
        XCTAssertTrue(denied.canStart)
        XCTAssertEqual(events, ["status", "authorize", "release"])
        let (busy, _) = try await repair(status: [.repairAvailable, .repairAvailable], reply: SetupUninstallWire.failure(.repairBusy))
        XCTAssertEqual(busy.state, .failed(.repairBusy))
        XCTAssertTrue(busy.canStart)
    }

    /// The repair can succeed while its reply is lost. Then another try finds nothing that needs a repair.
    @MainActor func testALostReplyOfASuccessfulRepairIsNotReportedAsAFailure() async throws {
        for (next, expected): ([UninstallDrainStatus], MacRepairControls.State) in [([.inactive], .repaired(0)), ([.repairAvailable, .inactive], .repaired(0)),
            ([.repairRequired], .failed(.notRepairable)), ([.retry], .failed(.repairBusy))] {
            let (controls, _) = try await repair(status: [.repairAvailable, .repairAvailable] + next)
            guard case .failed = controls.state else { return XCTFail("\(controls.state)") }
            XCTAssertTrue(controls.canStart)
            await controls.repair()
            XCTAssertEqual(controls.state, expected, "\(next)")
        }
    }

    @MainActor func testTheWatchWaitsForAServiceThatIsNotReadyAfterARestart() async throws {
        let (unfinished, seen, reads, _) = await watch([nil, nil, nil, nil, SetupUninstallWire.failure(.unavailable),
            try SetupUninstallWire.status(.retry), try SetupUninstallWire.status(.removalCommitted)])
        XCTAssertTrue(unfinished.found)
        XCTAssertEqual(reads, 7)
        XCTAssertEqual(seen, [false, false, false, false, false, false, true])
    }

    /// Until then, the main window says that it is checking and not that Remozio stopped.
    @MainActor func testABusyServiceIsNotAnAnswerButABrokenOneIs() async throws {
        let busy = try SetupUninstallWire.status(.retry)
        for (answers, checked): ([Data?], Bool) in [([busy, busy, busy, busy], false), ([nil, nil], false), ([nil, nil, busy, nil, nil], false),
            ([nil, nil, nil], true), ([busy, try SetupUninstallWire.status(.inactive)], true), ([try SetupUninstallWire.status(.admissionClosed)], true)] {
            let (unfinished, _, _, _) = await watch(answers)
            XCTAssertEqual(unfinished.checked, checked, "\(answers.map { $0 != nil })")
        }
    }

    @MainActor func testAnUninstallThatTheServiceGivesUpIsNoLongerUnfinished() async throws {
        for end: UninstallDrainStatus in [.activityTimedOut, .inactive, .recoveryRequired, .repairRequired] {
            // A read that fails in between says nothing new.
            let (unfinished, seen, reads, _) = await watch([try SetupUninstallWire.status(.admissionClosed), nil,
                try SetupUninstallWire.status(end), try SetupUninstallWire.status(.admissionClosed)])
            XCTAssertFalse(unfinished.found, "\(end)")
            XCTAssertEqual(seen, [true, true])
            XCTAssertEqual(reads, 3)
        }
    }

    @MainActor func testASavedStateThatNeedsARepairCannotBeUninstalled() async throws {
        let (controls, events) = harness(status: [try SetupUninstallWire.status(.repairRequired)])
        defer { controls.close() }
        await controls.refresh()
        await controls.uninstall()
        XCTAssertEqual(controls.status, .repairRequired)
        XCTAssertNil(controls.failure)
        XCTAssertFalse(controls.canStart)
        XCTAssertTrue(controls.canCancel)
        XCTAssertEqual(events.all, ["status"])
    }

    @MainActor func testFullDiskAccessPreflightDoesNotAskForAdministratorApproval() async throws {
        let (controls, events) = harness(status: [SetupUninstallWire.failure(.fullDiskAccessDenied)])
        defer { controls.close() }
        await controls.refresh()
        await controls.uninstall()
        XCTAssertEqual(controls.failure, .fullDiskAccessDenied)
        XCTAssertFalse(controls.canStart)
        XCTAssertEqual(events.all, ["status"])
    }

    @MainActor func testANewCheckKeepsTheLastFailureAndCanBeLeft() async throws {
        let events = Events()
        let denied = Driver(events: events, status: [SetupUninstallWire.failure(.fullDiskAccessDenied)])
        let allowed = Driver(events: events, status: [try SetupUninstallWire.status(.inactive)])
        var opened = 0, seen: [(SetupUninstallReplyError?, Bool, Bool)] = []
        var observe: @MainActor () -> Void = {}
        let controls = MacUninstallControls(openChannel: {
            opened += 1
            observe()
            return MacSetupRecoveryChannel(lane: .uninstall, driver: opened == 1 ? denied : allowed)
        }, makeAuthorization: {
            observe()
            throw SetupUninstallReplyError.authorizationDenied
        })
        defer { controls.close() }
        observe = { seen.append((controls.failure, controls.busy, controls.canCancel)) }

        await controls.refresh()
        await controls.refresh()

        XCTAssertEqual(seen.map(\.0), [nil, .fullDiskAccessDenied])
        XCTAssertTrue(seen.allSatisfy { $0.1 && $0.2 })
        XCTAssertNil(controls.failure)
        XCTAssertTrue(controls.canStart)

        await controls.uninstall()
        XCTAssertEqual(seen.last?.2, false)
        XCTAssertTrue(controls.canCancel)
    }

    @MainActor func testSlowApprovalStillStartsAndOneGrantCoversEveryRemovalStep() async throws {
        let pair = try UninstallFinalizerChannel.pair(), attempt = UUID()
        let (controls, events) = harness(status: try [.inactive, .inactive, .inactive, .activityQuiesced, .removalCommitted].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.pending), nil),
                       .uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.ready(attempt)), pair.driver.handle)],
            prepare: { await Task.yield() }, finish: { actual, endpoint in
                XCTAssertEqual(actual, attempt)
                XCTAssertEqual(endpoint, pair.driver.handle)
                return true
            })
        defer { controls.close() }
        await controls.refresh()
        await controls.uninstall()
        XCTAssertEqual(controls.removalResult, .completed(fullDiskAccessReset: true))
        XCTAssertEqual(events.all, ["status", "status", "authorize", "status", "export", "begin", "status", "advance", "status", "advance"])
    }

    @MainActor func testUninstallRetriesBusyStatusAndAdvancesWhenActivityQuiesces() async throws {
        let pair = try UninstallFinalizerChannel.pair()
        let attempt = UUID()
        let (controls, events) = harness(
            status: try [.inactive, .inactive, .inactive, .retry, .activityQuiesced].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.ready(attempt)), pair.driver.handle)])
        defer { controls.close() }

        await controls.refresh()
        await controls.uninstall()

        XCTAssertEqual(controls.removalResult, .completed(fullDiskAccessReset: true))
        XCTAssertNil(controls.failure)
        XCTAssertEqual(events.all, ["status", "status", "authorize", "status", "export", "begin", "status", "status", "advance"])
    }

    @MainActor func testClosingBothIdleChannelsStillBeginsUninstallOnce() async throws {
        let events = Events()
        let inactive = try SetupUninstallWire.status(.inactive)
        let timedOut = try SetupUninstallWire.status(.activityTimedOut)
        let confirmation = MacSetupRecoveryChannel(lane: .uninstall, driver: Driver(events: events, status: [inactive]))
        let preflight = MacSetupRecoveryChannel(lane: .uninstall, driver: Driver(events: events, status: [inactive]))
        let removal = MacSetupRecoveryChannel(lane: .uninstall, driver: Driver(events: events, status: [inactive, timedOut]))
        var channels = [confirmation, preflight, removal]
        let controls = MacUninstallControls(openChannel: {
            guard !channels.isEmpty else { throw AdministrativeSetupChannelError.closed }
            return channels.removeFirst()
        }, makeAuthorization: {
            .init(prepare: {
                events.append("authorize")
                await preflight.close()
            }, readForm: { events.append("export"); return Driver.form }, close: {})
        })
        defer { controls.close() }

        await controls.refresh()
        await confirmation.close()
        XCTAssertTrue(controls.canStart)
        await controls.uninstall()

        XCTAssertTrue(channels.isEmpty)
        XCTAssertEqual(controls.failure, .activityTimedOut)
        XCTAssertEqual(events.all, ["status", "status", "authorize", "status", "export", "begin", "status"])
    }

    @MainActor func testTimeoutNeverRequestsAFinalizerWhileWorkRemains() async throws {
        let (controls, events) = harness(status: try [.inactive, .inactive, .inactive, .activityTimedOut].map(SetupUninstallWire.status))
        defer { controls.close() }
        await controls.refresh()
        await controls.uninstall()
        XCTAssertEqual(controls.failure, .activityTimedOut)
        XCTAssertEqual(events.all, ["status", "status", "authorize", "status", "export", "begin", "status"])
    }

    @MainActor func testReopenedSheetContinuesCommittedOperationWithoutAnotherGrant() async throws {
        let pair = try UninstallFinalizerChannel.pair(), attempt = UUID()
        let (controls, events) = harness(status: try [.removalCommitted, .removalCommitted].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.ready(attempt)), pair.driver.handle)])
        defer { controls.close() }
        await controls.refresh()
        XCTAssertEqual(controls.removalResult, .completed(fullDiskAccessReset: true))
        XCTAssertEqual(events.all, ["status", "status", "advance"])
    }

    @MainActor func testCompletedRemovalReportsResetFailureOnceAfterSheetCloses() async throws {
        let pair = try UninstallFinalizerChannel.pair(), attempt = UUID()
        let (controls, _) = harness(status: try [.removalCommitted, .removalCommitted].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.ready(attempt)), pair.driver.handle)],
            finish: { _, _ in false })
        defer { controls.close() }
        await controls.refresh()
        XCTAssertEqual(controls.removalResult, .completed(fullDiskAccessReset: false))

        var completions: [Bool] = []
        controls.reportCompletionAfterDismissal { completions.append($0) }
        XCTAssertTrue(completions.isEmpty)

        controls.close()
        controls.reportCompletionAfterDismissal { completions.append($0) }
        controls.reportCompletionAfterDismissal { completions.append($0) }
        XCTAssertEqual(completions, [false])
    }

    @MainActor func testUnexpectedDescriptorIsClosedBeforeReportingFailure() async throws {
        let pair = try UninstallFinalizerChannel.pair()
        let (controls, _) = harness(status: try [.activityQuiesced, .activityQuiesced].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.pending), pair.driver.handle)])
        defer { controls.close() }
        await controls.refresh()
        XCTAssertEqual(controls.failure, .unavailable)
        XCTAssertThrowsError(try pair.child.receive(until: .now + .seconds(1)))
    }
}
