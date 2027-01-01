import Darwin
import Foundation
import RemozioProtocol
import Synchronization
import XCTest
@testable import RemozioCore

final class UninstallLegacyActivityTests: XCTestCase {
    private enum Fault: Error { case interrupted }

    private func fresh() throws -> (AccountPreparationFixture, InstallationInventory) {
        guard getuid() > 0, getuid() == geteuid() else { throw XCTSkip("Ordinary-owner fixture") }
        let fixture = try AccountPreparationFixture()
        let writer = try fixture.open(initialize: true)
        let inventory = try XCTUnwrap(writer.inventory())
        try writer.close()
        return (fixture, inventory)
    }

    private func activity(_ fixture: AccountPreparationFixture) throws -> ReleaseActivityBarrier {
        try .init(directory: .init(anchor: fixture.root.path, relativeDirectory: "machine", owner: getuid()), owner: getuid())
    }

    private func machinePath(_ fixture: AccountPreparationFixture, _ name: String) -> URL {
        fixture.root.appendingPathComponent("machine").appendingPathComponent(name)
    }

    private func preview(_ inventory: InstallationInventory, account: AccountPreparationIntent? = nil) -> UninstallPreview {
        let accounts: [UninstallPreview.Account]
        if let account {
            accounts = [.init(accountID: account.accountID, ownerUID: account.ownerUID, ownerDirectoryID: account.directoryID, enrolled: true)]
        } else {
            accounts = []
        }
        return .init(macID: inventory.macID, installationID: inventory.installationID,
            inventoryRevision: inventory.revision, releaseDigest: inventory.releaseDigest,
            bundlePath: MachineBootstrap.bundlePath, bundleIdentity: .init(testVolume: 1, fileID: 20),
            protectedRootPath: "/synthetic/remozio", applicationEntryIdentity: nil, accounts: accounts,
            dedicatedAccounts: [], recordedJobs: [])
    }

    private func coordinator(_ fixture: AccountPreparationFixture, inventory: InstallationInventory,
                             account: AccountPreparationIntent? = nil, releaseDigest: Data? = nil) throws -> UninstallDrainCoordinator {
        let expected = preview(inventory, account: account)
        return try .openLegacyOwned(anchor: fixture.root.path, relativeDirectory: "machine", macID: inventory.macID,
            installationID: inventory.installationID, releaseDigest: releaseDigest ?? inventory.releaseDigest, capture: { expected })
    }

    private func caller() -> UninstallDrainCoordinator.Caller {
        .init(peer: .init(processID: 456, userID: 501, auditSessionID: 9),
            incarnation: UUID(), consoleUID: 501, directoryID: UUID())
    }

    func testFreshSchemaTwoHasExactVMTableSetAndReadOnlyPreflight() throws {
        let (fixture, inventory) = try fresh()
        let query = """
            SELECT group_concat(name, ',') = 'installation_identity_v1,installation_inventory_v1,preparation_intents_v1'
            FROM (SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name)
            """
        XCTAssertEqual(try fixture.sql("PRAGMA user_version"), 2)
        XCTAssertEqual(try fixture.sql(query), 1)
        let host = try coordinator(fixture, inventory: inventory)
        XCTAssertEqual(try host.statusOwned(), .inactive)
        XCTAssertEqual(try fixture.sql(query), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: machinePath(fixture, UninstallDrainJournal.fenceLockName).path))
    }

    func testBusyWorkDrainsAndAnEnrolledAccountSurvivesCancellation() throws {
        guard getuid() > 0, getuid() == geteuid() else { throw XCTSkip("Ordinary-owner fixture") }
        let runtime = try RuntimeActivationFixture()
        let initial = try XCTUnwrap(runtime.machine.inventory())
        let inventory = try runtime.machine.writeInventory(runtime.plan.enrolledInventory(initial), expectedRevision: initial.revision)
        try runtime.machine.close()
        let fixture = runtime.f
        XCTAssertEqual(try fixture.sql("PRAGMA user_version"), 6)
        let existing = try activity(fixture).acquireShared()
        let host = try coordinator(fixture, inventory: inventory, account: runtime.account)
        let peer = caller()
        let session = try host.beginOwned(observe: { peer }) {}
        XCTAssertEqual(try session.poll(), .waitingForActivity)
        XCTAssertThrowsError(try activity(fixture).acquireShared())
        XCTAssertNoThrow(try existing.validate())
        existing.close()
        XCTAssertEqual(try session.poll(), .activityQuiesced)
        try session.cancelOwned(observe: { peer })
        let reopened = try activity(fixture).acquireShared()
        reopened.close()
        let reader = try fixture.open()
        XCTAssertEqual(try reader.inventory(), inventory)
        try reader.close()
    }

    func testInterruptedBeginLeavesNoRecordAndTheWinnerRejectsTheDuplicate() throws {
        let (fixture, inventory) = try fresh()
        let first = try coordinator(fixture, inventory: inventory)
        let competing = try coordinator(fixture, inventory: inventory)
        let peer = caller()
        XCTAssertThrowsError(try first.beginOwned(observe: { peer }) { throw Fault.interrupted })
        XCTAssertNil(try first.resume())
        let session = try competing.beginOwned(observe: { peer }) {}
        defer { session.close() }
        XCTAssertThrowsError(try first.beginOwned(observe: { peer }) { XCTFail("Authorized a duplicate") }) {
            XCTAssertEqual($0 as? UninstallDrainError, .alreadyStarted)
        }
    }

    func testRestartJoinsTheSameActivityBoundaryAndPreservesTheFenceOnInterruptedCancel() throws {
        let (fixture, inventory) = try fresh()
        let peer = caller()
        do {
            let host = try coordinator(fixture, inventory: inventory)

            let session = try host.beginOwned(observe: { peer }) {}
            session.close()
        }
        let host = try coordinator(fixture, inventory: inventory)
        XCTAssertEqual(try host.statusOwned(), .admissionClosed)
        XCTAssertThrowsError(try activity(fixture).acquireShared())
        let recovered = try XCTUnwrap(host.resume())
        XCTAssertEqual(try recovered.poll(), .activityQuiesced)
        XCTAssertThrowsError(try recovered.cancelOwned(observe: { peer }, authorizeRecovery: {}, afterQuiescedRemoval: {
            XCTAssertThrowsError(try self.activity(fixture).acquireShared())
            throw Fault.interrupted
        }))
        XCTAssertThrowsError(try activity(fixture).acquireShared())
        recovered.close()
        let restarted = try coordinator(fixture, inventory: inventory)
        let cancellation = try XCTUnwrap(restarted.resumeForCancellation())
        try cancellation.cancelOwned(observe: { peer }, authorizeRecovery: {})
        let released = try activity(fixture).acquireShared()
        released.close()
    }

    func testRefusesUnexpectedStoreAndReleasePreparation() throws {
        let (fixture, inventory) = try fresh()
        XCTAssertThrowsError(try coordinator(fixture, inventory: inventory, releaseDigest: Data(repeating: 0, count: 32)))
        let writer = try fixture.open()
        _ = try writer.begin(parent: "/synthetic/staged-release", ancestry: [.init(testVolume: 1, fileID: 2)])
        try writer.close()
        XCTAssertThrowsError(try coordinator(fixture, inventory: inventory))
        let (damaged, damagedInventory) = try fresh()
        _ = try damaged.sql("DROP TABLE preparation_intents_v1")
        XCTAssertThrowsError(try coordinator(damaged, inventory: damagedInventory))
    }

    func testRefusesSchemaFifteenAndSixteenWithoutRegistration() throws {
        guard getuid() > 0, getuid() == geteuid() else { throw XCTSkip("Ordinary-owner fixture") }
        let runtime = try RuntimeActivationFixture()
        let inventory = try XCTUnwrap(runtime.machine.inventory())
        try runtime.machine.upgradeUpdateCandidateStorage(expectedInstalledReleaseDigest: inventory.releaseDigest)
        try runtime.machine.close()
        XCTAssertEqual(try runtime.f.sql("PRAGMA user_version"), 15)
        XCTAssertThrowsError(try coordinator(runtime.f, inventory: inventory))
        let writer = try runtime.f.open()
        try writer.upgradeUpdateAdmissionStorage(expectedInstalledReleaseDigest: inventory.releaseDigest)
        try writer.close()
        XCTAssertEqual(try runtime.f.sql("PRAGMA user_version"), 16)
        XCTAssertThrowsError(try coordinator(runtime.f, inventory: inventory))
    }

    func testRefusesUpdateFilesAndActivityReplacementBeforeAuthorization() throws {
        let (fixture, inventory) = try fresh()
        for name in [UpdateAdmissionBarrier.fileName, try UpdateAdmissionScope.account(Data(repeating: 1, count: 16)).fileName] {
            let path = machinePath(fixture, name)
            XCTAssertEqual(symlink("missing-file", path.path), 0)
            XCTAssertThrowsError(try coordinator(fixture, inventory: inventory))
            try FileManager.default.removeItem(at: path)
        }
        let host = try coordinator(fixture, inventory: inventory)
        let peer = caller()
        let lock = machinePath(fixture, ReleaseActivityBarrier.fileName)
        try FileManager.default.moveItem(at: lock, to: lock.appendingPathExtension("original"))
        try Data().write(to: lock)
        XCTAssertEqual(chmod(lock.path, 0o600), 0)
        XCTAssertThrowsError(try host.beginOwned(observe: { peer }) { XCTFail("Changed activity lock must refuse") })
        XCTAssertEqual(try host.statusOwned(), .recoveryRequired)
    }

    /// Setup keeps the coordinator open after a good read, so a later failed read is its answer and not an error.
    func testAnOpenCoordinatorAsksForARepairOnlyWithoutAnUninstallRecord() throws {
        let (fixture, inventory) = try fresh()
        let machine = fixture.root.appendingPathComponent("machine").path
        let service = try SetupUninstallServiceOwner.openOwned(coordinator: coordinator(fixture, inventory: inventory),
            requireFenceAbsent: {
                let parent = open(machine, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard parent >= 0 else { throw JournalLeaseError.system(errno) }
                defer { Darwin.close(parent) }
                try UninstallDrainJournal.requireAbsent(parent: parent)
            })
        defer { service.close() }
        XCTAssertEqual(try service.statusOwned(), .inactive)
        let foreign = machinePath(fixture, UpdateAdmissionBarrier.fileName)
        XCTAssertEqual(symlink("missing-file", foreign.path), 0)
        XCTAssertEqual(try service.statusOwned(), .repairRequired)
        let record = machinePath(fixture, UninstallDrainRecord.Phase.admissionClosed.fileName)
        try Data([0]).write(to: record)
        XCTAssertEqual(try service.statusOwned(), .recoveryRequired)
        try FileManager.default.removeItem(at: record)
        try FileManager.default.removeItem(at: foreign)
        XCTAssertEqual(try service.statusOwned(), .inactive)
    }

    func testARepairNeedsApprovalAndNoUninstallRecordAndThenReopensNormalWork() throws {
        enum Denied: Error { case denied }
        let (fixture, inventory) = try fresh()
        let machine = fixture.root.appendingPathComponent("machine").path
        let foreign = machinePath(fixture, UpdateAdmissionBarrier.fileName)
        let failure = Mutex<(any Error)?>(nil), repairs = Mutex(0), reopened = Mutex(0), available = Mutex(true)
        let service = try SetupUninstallServiceOwner.openOwned(coordinator: coordinator(fixture, inventory: inventory),
            requireFenceAbsent: {
                let parent = open(machine, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard parent >= 0 else { throw JournalLeaseError.system(errno) }
                defer { Darwin.close(parent) }
                try UninstallDrainJournal.requireAbsent(parent: parent)
            }, repair: .init(isAvailable: { available.withLock { $0 } }, perform: {
                repairs.withLock { $0 += 1 }
                if let error = failure.withLock({ $0 }) { throw error }
                try FileManager.default.removeItem(at: foreign)
                return 1
            }), admissionReopened: { reopened.withLock { $0 += 1 } })
        defer { service.close() }
        XCTAssertEqual(symlink("missing-file", foreign.path), 0)
        XCTAssertEqual(try service.statusOwned(), .repairAvailable)
        available.withLock { $0 = false }
        XCTAssertEqual(try service.statusOwned(), .repairRequired)
        XCTAssertThrowsError(try service.repairOwned(authorize: { throw Denied.denied })) { XCTAssertTrue($0 is Denied) }
        XCTAssertEqual(repairs.withLock { $0 }, 0)
        for (error, expected): (any Error, SetupRepairError) in [(ReleaseActivityError.busy, .busy), (JournalLeaseError.busy, .busy),
            (UpdateAdmissionBarrierError.busy, .busy), (UpdateAdmissionRepair.Failure.notRepairable, .notRepairable),
            (UpdateAdmissionRepair.Failure.nothingToRepair, .notRepairable)] {
            failure.withLock { $0 = error }
            XCTAssertThrowsError(try service.repairOwned(authorize: {})) { XCTAssertEqual($0 as? SetupRepairError, expected, "\(error)") }
        }
        failure.withLock { $0 = nil }
        let record = machinePath(fixture, UninstallDrainRecord.Phase.admissionClosed.fileName)
        try Data([0]).write(to: record)
        XCTAssertThrowsError(try service.repairOwned(authorize: { XCTFail("An uninstall record must refuse first") }))
        try FileManager.default.removeItem(at: record)
        XCTAssertEqual(reopened.withLock { $0 }, 0)
        XCTAssertEqual(try service.repairOwned(authorize: {}), 1)
        XCTAssertEqual(reopened.withLock { $0 }, 1)
        XCTAssertEqual(try service.statusOwned(), .inactive)
    }

    func testCommittedLegacyRemovalResumesTheRetainedMissingReceiptIntent() throws {
        let (fixture, inventory) = try fresh()
        let peer = caller()
        let root = try ProtectedSetupDirectory(anchor: fixture.root.path, relativePath: "machine", owner: getuid(), createIfMissing: false)
        let journal = UninstallRemovalJournal(directory: root, owner: getuid())
        let plan: UninstallRemovalPlan
        do {
            let host = try coordinator(fixture, inventory: inventory)

            let session = try host.beginOwned(observe: { peer }) {}
            defer { session.close() }
            XCTAssertEqual(try session.poll(), .activityQuiesced)
            plan = try session.commitRemovalOwned(observe: { peer })
            for index in 0..<2 {
                try journal.retainIntent(for: plan, at: index, verify: {})
                try journal.retainCompletion(for: plan, at: index, verify: {})
            }
            try journal.retainIntent(for: plan, at: 2, verify: {})
        }

        let reopened = try coordinator(fixture, inventory: inventory)
        XCTAssertEqual(try reopened.statusOwned(), .removalCommitted)
        let session = try XCTUnwrap(reopened.resume())
        defer { session.close() }
        XCTAssertEqual(try session.poll(), .activityQuiesced)
        let retained = try session.commitRemovalOwned(observe: { peer })
        XCTAssertEqual(retained, plan)
        XCTAssertEqual(try journal.position(for: retained), .init(next: 2, hasIntent: true))

        let receipt = try XCTUnwrap(plan.preview.receiptIdentifiers.first)
        var stages: [SetupUninstallDiagnostics.Stage] = []
        let worker = UninstallRemovalExecution(journal: journal, verify: {}, requirePermission: {
            XCTFail("An absent receipt must not request permission for a mutation")
        }, inspect: { effect, _ in
            XCTAssertEqual(effect, .forgetReceipt(receipt))
            return try UninstallNativeReceipts.classifyQuery(.init(exitCode: 1, output: Data(), errorOutput: Data()),
                identifier: receipt)
        }, perform: { _, _ in
            XCTFail("An absent receipt must not be forgotten")
        })
        XCTAssertEqual(try worker.advance(retained) { stages.append($0) }, .advanced(2))
        XCTAssertEqual(stages, [.effectIntent, .effectInspect, .effectVerify, .effectCompletion])
        XCTAssertEqual(try journal.position(for: retained), .init(next: 3, hasIntent: false))
        XCTAssertThrowsError(try activity(fixture).acquireShared())
    }

    func testLegacyPlanReachesFinalizerAndPackageRecoveryWithExactBytes() throws {
        let (fixture, inventory) = try fresh()
        let host = try coordinator(fixture, inventory: inventory)
        let peer = caller()
        let session = try host.beginOwned(observe: { peer }) {}
        XCTAssertEqual(try session.poll(), .activityQuiesced)
        let plan = try session.commitRemovalOwned(observe: { peer })
        guard case .legacyActivity(let legacy) = plan.drain.boundary else { return XCTFail("Expected legacy activity") }
        let placement = try ReleaseDestinationLease(anchor: fixture.root.path, relativeDirectory: "machine", owner: getuid())
        XCTAssertEqual(try activity(fixture).uninstallActivityIdentity(in: placement), legacy)
        let persistent = try UpdateAdmissionLockIdentity(volumeBytes: Data(repeating: 3, count: 16), fileID: legacy.fileID)
        let registered = try UninstallDrainRecord(phase: plan.drain.phase, preview: plan.preview,
            admission: persistent, initiatingOwner: plan.drain.initiatingOwner)
        let limits = try CBORLimits(maxBytes: 512, maxDepth: 1, maxItems: 21)
        guard case .map(var fields) = try DeterministicCBOR.decode(plan.drain.bytes, limits: limits) else {
            return XCTFail("Expected a versioned map")
        }
        XCTAssertEqual(fields[0], .unsigned(6))
        XCTAssertEqual(fields[6], .bytes(legacy.volumeBytes))
        for version in [UInt64(1), 2, 3, 5] {
            fields[0] = .unsigned(version)
            XCTAssertThrowsError(try UninstallDrainRecord.decode(DeterministicCBOR.encode(.map(fields), limits: limits)))
        }
        fields[6] = .unsigned(1)
        for version in [UninstallDrainRecord.persistentVersion, 6] {
            fields[0] = .unsigned(version)
            XCTAssertThrowsError(try UninstallDrainRecord.decode(DeterministicCBOR.encode(.map(fields), limits: limits)))
        }
        fields[0] = .unsigned(UninstallDrainRecord.persistentVersion)
        fields[6] = .bytes(persistent.volumeBytes)
        XCTAssertEqual(try DeterministicCBOR.encode(.map(fields), limits: limits), try registered.bytes)
        XCTAssertEqual(try UninstallDrainRecord.decode(registered.bytes), registered)
        fields[0] = .unsigned(3)
        XCTAssertThrowsError(try UninstallDrainRecord.decode(DeterministicCBOR.encode(.map(fields), limits: limits)))
        let source = try ProtectedSetupDirectory(anchor: fixture.root.path, relativePath: "machine", owner: getuid(), createIfMissing: false)
        let sourceJournal = UninstallRemovalJournal(directory: source, owner: getuid())
        let stop = try XCTUnwrap(plan.effects.firstIndex(of: .unregisterSetup))
        for index in 0..<stop {
            try sourceJournal.retainIntent(for: plan, at: index, verify: {})
            try sourceJournal.retainCompletion(for: plan, at: index, verify: {})
        }
        let custody = try ProtectedSetupDirectory(anchor: fixture.root.path, relativePath: "Finalizer", owner: getuid())
        let binding = UninstallFinalizerBinding(attempt: UUID(), planDigest: try plan.digest,
            protectedRoot: legacy, daemonPID: 456)
        let finalizer = UninstallFinalizerJournal(directory: custody, owner: getuid())
        try finalizer.prepare(plan, binding: binding, source: sourceJournal, verify: {})
        let authority = UninstallRecoveryAuthority(planDigest: try plan.digest, teamID: "ABCDEFGHIJ", identifier: "setup", floor: 1)
        try UninstallRecoveryJournal(directory: custody, owner: getuid()).publish(authority, as: .authority, verify: {})
        let (restored, restoredAuthority) = try UninstallPackageRecovery.retainedPlan(directory: custody,
            installation: LowercaseHexadecimal.encode(inventory.installationID), owner: getuid())
        XCTAssertEqual(try restored.bytes, try plan.bytes)
        XCTAssertEqual(restoredAuthority, authority)
        XCTAssertEqual(try finalizer.phase(restored, binding: binding), .unregisterIntent)
        XCTAssertThrowsError(try session.cancelOwned(observe: { peer }))
    }
}
