import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class AdministrativeSetupUpdateHoldTests: XCTestCase {
    private enum Fault: Error { case unreadable }

    private func updating(_ files: ReleaseActivityFixture) throws -> Bool {
        let directory = try ReleaseDestinationLease(anchor: files.root.path, relativeDirectory: "Machine", owner: getuid())
        defer { directory.close() }
        return try directory.withDirectory { try MachineUpdateRecord.isPresent(parent: $0) }
    }

    func testWithoutARecordSetupStartsAtOnce() async throws {
        let files = try ReleaseActivityFixture()
        let waited = try await AdministrativeSetupUpdateHold.wait(isUpdating: { try updating(files) },
            answer: { XCTFail("There is no update"); return {} }, sleep: { XCTFail("There is no update") })
        XCTAssertFalse(waited)
    }

    func testAnUnreadableRecordHoldsSetupUntilItIsGone() async throws {
        let files = try ReleaseActivityFixture()
        let record = files.directory.appendingPathComponent(MachineUpdateRecord.fileName)
        try Data("damaged".utf8).write(to: record)
        var events: [String] = []
        let waited = try await AdministrativeSetupUpdateHold.wait(isUpdating: { try updating(files) },
            answer: { events.append("answer"); return { events.append("close") } },
            sleep: {
                events.append("sleep")
                if events.count == 4 { try FileManager.default.removeItem(at: record) }
            })
        XCTAssertTrue(waited)
        XCTAssertEqual(events, ["answer", "sleep", "sleep", "sleep", "close"])
    }

    func testAnErrorBeforeTheHoldStopsTheStartAndAnErrorDuringTheHoldDoesNotEndIt() async throws {
        do {
            _ = try await AdministrativeSetupUpdateHold.wait(isUpdating: { throw Fault.unreadable },
                answer: { XCTFail("The state is unknown"); return {} }, sleep: {})
            XCTFail("Setup cannot start")
        } catch { XCTAssertEqual(error as? Fault, .unreadable) }
        var reads = 0, sleeps = 0
        let waited = try await AdministrativeSetupUpdateHold.wait(isUpdating: {
            reads += 1
            if reads == 2 { throw Fault.unreadable }
            return reads < 4
        }, answer: { {} }, sleep: { sleeps += 1 })
        XCTAssertTrue(waited)
        XCTAssertEqual(sleeps, 3)
    }

    func testAStopDuringTheHoldClosesTheListener() async throws {
        var closed = false
        do {
            _ = try await AdministrativeSetupUpdateHold.wait(isUpdating: { true }, answer: { { closed = true } },
                sleep: { throw CancellationError() })
            XCTFail("The hold was stopped")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(closed)
    }

    func testTheHoldRequiresRoot() async throws {
        guard getuid() != 0 else { throw XCTSkip("Ordinary owner") }
        do {
            _ = try await AdministrativeSetupUpdateHold.waitWhileUpdating(report: { _ in })
            XCTFail("Only root can hold")
        } catch { XCTAssertEqual(error as? JournalLeaseError, .rootRequired) }
    }

    private final class Harness {
        var opened = 0, invalidated = 0
        lazy var facade = AdministrativeSetupConnectionFacade(
            verify: { XPCPeerCredentials(processID: 45, userID: 501, auditSessionID: 55) }, select: { _ in true },
            openNormal: { [unowned self] _ in opened += 1; throw AdministrativeSetupError.unavailable },
            status: { _ in .unavailable }, uninstall: AdministrativeSetupUpdateHold.Uninstall(), updating: true,
            invalidate: { [unowned self] in invalidated += 1 })
    }

    func testEveryHelloSaysThatAnUpdateRunsAndOpensNothing() throws {
        XCTAssertFalse(AdministrativeSetupInterface.supportedVersions.contains(AdministrativeSetupInterface.updatingAnswer))
        let h = Harness()
        var answers: [UInt64] = []
        let hellos: [(@escaping @Sendable (UInt64) -> Void) -> Void] = [
            { h.facade.hello(reply: $0) }, { h.facade.enrollmentHello(reply: $0) }, { h.facade.serviceAccountsHello(reply: $0) },
            { h.facade.runtimeHello(reply: $0) }, { h.facade.activationHello(reply: $0) }, { h.facade.setupRunHello(reply: $0) },
            { h.facade.retainedActivationHello(reply: $0) }, { h.facade.portableImportHello(reply: $0) },
            { h.facade.portableImportRecoveryHello(reply: $0) }
        ]
        for hello in hellos {
            let answer = UncheckedBox()
            hello { answer.value = $0 }
            answers.append(answer.value ?? 0)
        }
        XCTAssertEqual(answers, Array(repeating: AdministrativeSetupInterface.updatingAnswer, count: hellos.count))
        XCTAssertEqual(h.opened, 0)
        XCTAssertEqual(h.invalidated, 0, "The answer must reach the client before the connection ends")
        h.facade.offerSetupRun(Data()) { XCTAssertFalse($0) }
        XCTAssertEqual(h.opened, 0)
    }

    func testTheUninstallWindowGetsABusyAnswerAndCannotChangeAnything() throws {
        let h = Harness()
        let expected = try SetupUninstallWire.status(.retry)
        h.facade.uninstallStatus { XCTAssertEqual($0, expected) }
        h.facade.uninstallAdvance { data, endpoint in
            XCTAssertEqual(try? SetupUninstallReplyError.decode(data), .repairBusy)
            XCTAssertNil(endpoint)
        }
        let lane = AdministrativeSetupUpdateHold.Uninstall()
        XCTAssertThrowsError(try lane.begin(authorization: Data())) { XCTAssertEqual(SetupUninstallReplyError($0), .repairBusy) }
        XCTAssertThrowsError(try lane.repair(authorization: Data())) { XCTAssertEqual(SetupUninstallReplyError($0), .repairBusy) }
    }

    func testSetupWorkIsRefusedWhileARecordExistsAndLeavesNoLock() throws {
        let files = try ReleaseActivityFixture(), barrier = try files.open(), update = try files.open()
        let work = try barrier.acquireSetupWork()
        // Work that started before the record holds back the update.
        let record = files.directory.appendingPathComponent(MachineUpdateRecord.fileName)
        try Data("damaged".utf8).write(to: record)
        XCTAssertThrowsError(try update.acquireExclusive()) { XCTAssertEqual($0 as? ReleaseActivityError, .busy) }
        XCTAssertThrowsError(try barrier.acquireSetupWork()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
        work.close()
        try update.acquireExclusive().close()
        try FileManager.default.removeItem(at: record)
        try barrier.acquireSetupWork().close()
    }

    private final class UncheckedBox: @unchecked Sendable { var value: UInt64? }
}
