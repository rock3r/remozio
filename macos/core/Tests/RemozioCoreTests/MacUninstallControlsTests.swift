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
        finish: @escaping @MainActor (UUID, FileHandle) async throws -> Void = { _, _ in }) -> (MacUninstallControls, Events) {
        let events = Events()
        let driver = Driver(events: events, status: status, advances: advances)
        let controls = MacUninstallControls(openChannel: { MacSetupRecoveryChannel(lane: .uninstall, driver: driver) },
            makeAuthorization: {
                .init(prepare: { events.append("authorize"); try await prepare() },
                      readForm: { events.append("export"); return Driver.form }, close: {})
            }, finishRemoval: finish)
        return (controls, events)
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

    @MainActor func testSlowApprovalStillStartsAndOneGrantCoversEveryRemovalStep() async throws {
        let pair = try UninstallFinalizerChannel.pair(), attempt = UUID()
        let (controls, events) = harness(status: try [.inactive, .inactive, .inactive, .activityQuiesced, .removalCommitted].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.pending), nil),
                       .uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.ready(attempt)), pair.driver.handle)],
            prepare: { await Task.yield() }, finish: { actual, endpoint in
                XCTAssertEqual(actual, attempt)
                XCTAssertEqual(endpoint, pair.driver.handle)
            })
        defer { controls.close() }
        await controls.refresh()
        await controls.uninstall()
        XCTAssertEqual(controls.removalResult, .completed)
        XCTAssertEqual(events.all, ["status", "status", "authorize", "status", "export", "begin", "status", "advance", "status", "advance"])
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
        XCTAssertEqual(controls.removalResult, .completed)
        XCTAssertEqual(events.all, ["status", "status", "advance"])
    }

    @MainActor func testCompletedRemovalCanReportOnceAfterSheetCloses() async throws {
        let pair = try UninstallFinalizerChannel.pair(), attempt = UUID()
        let (controls, _) = harness(status: try [.removalCommitted, .removalCommitted].map(SetupUninstallWire.status),
            advances: [.uninstallFinalizer(try SetupUninstallWire.finalizerProgress(.ready(attempt)), pair.driver.handle)])
        defer { controls.close() }
        await controls.refresh()
        XCTAssertEqual(controls.removalResult, .completed)

        var completions = 0
        controls.reportCompletionAfterDismissal { completions += 1 }
        XCTAssertEqual(completions, 0)

        controls.close()
        controls.reportCompletionAfterDismissal { completions += 1 }
        controls.reportCompletionAfterDismissal { completions += 1 }
        XCTAssertEqual(completions, 1)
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
