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

    @MainActor func testTheMainWindowOnlyReadsAnUnfinishedUninstall() async throws {
        for (status, expected): (UninstallDrainStatus, Bool) in [(.admissionClosed, true), (.activityQuiesced, true), (.removalCommitted, true),
            (.inactive, false), (.activityTimedOut, false), (.recoveryRequired, false), (.cancelOnly, false)] {
            let events = Events()
            let driver = Driver(events: events, status: [try SetupUninstallWire.status(status)])
            let unfinished = MacUnfinishedUninstall(openChannel: { MacSetupRecoveryChannel(lane: .uninstall, driver: driver) }, pause: {})
            await unfinished.check()
            XCTAssertEqual(unfinished.found, expected, "\(status)")
            XCTAssertEqual(events.all, ["status"])
        }
    }

    @MainActor func testTheCheckForAnUnfinishedUninstallTriesAgainAFewTimes() async throws {
        let events = Events()
        var answers = [SetupUninstallWire.failure(.unavailable), try SetupUninstallWire.status(.retry), try SetupUninstallWire.status(.removalCommitted)]
        var pauses = 0
        let unfinished = MacUnfinishedUninstall(openChannel: {
            MacSetupRecoveryChannel(lane: .uninstall, driver: Driver(events: events, status: [answers.removeFirst()]))
        }, pause: { pauses += 1 })
        await unfinished.check()
        XCTAssertTrue(unfinished.found)
        XCTAssertEqual(pauses, 2)

        var opened = 0
        let unreachable = MacUnfinishedUninstall(openChannel: { opened += 1; throw AdministrativeSetupChannelError.closed }, pause: {})
        await unreachable.check()
        XCTAssertFalse(unreachable.found)
        XCTAssertEqual(opened, 3)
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
