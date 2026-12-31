import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class UpdateAdmissionFirstRegistrationRecoveryTests: XCTestCase {
    private enum Fault: Error { case interrupted }

    private func fixture() throws -> BoundAdmissionRegistrationFixture {
        try .init(machine: UpdateCandidateStorageFixture(enable: false, admission: true), enable: false)
    }

    private func provision(_ f: BoundAdmissionRegistrationFixture,
        stage: (UpdateAdmissionFirstRegistration.Stage) throws -> Void = { _ in }) throws -> UpdateAdmissionRegistrationRecord {
        try withRecoveryScope(f) { activity, directory, custody in
            try UpdateAdmissionFirstRegistration.prepareInLease(directory: directory, custody: custody, owner: getuid(),
                activity: activity, store: f.machine.store, installedRelease: f.machine.release, policy: f.machine.policy,
                verifyCurrent: {}, didStage: stage)
        }
    }

    private func recover(_ f: BoundAdmissionRegistrationFixture, didRemove: (UpdateAdmissionScope) throws -> Void = { _ in }) throws
        -> UpdateAdmissionFirstRegistrationRecovery.Outcome {
        try withRecoveryScope(f) { activity, directory, custody in
            try UpdateAdmissionFirstRegistrationRecovery.recoverInLease(directory: directory, custody: custody, owner: getuid(),
                activity: activity, store: f.machine.store, verifyHost: { try $0.compareRelease(f.machine.release) }, didRemove: didRemove)
        }
    }

    private func withRecoveryScope<Value>(_ f: BoundAdmissionRegistrationFixture,
        _ body: (ReleaseActivityToken, ReleaseDestinationLease, ProtectedSetupDirectory) throws -> Value) throws -> Value {
        let token = try f.activity().acquireFirstUpdateAdmissionProvisioning()
        let directory = try f.directory()
        let custody = try ProtectedSetupDirectory(anchor: f.root.path, relativePath: "machine", owner: getuid(), createIfMissing: false)
        defer { custody.close(); directory.close(); token.close() }
        return try body(token, directory, custody)
    }

    private func hasIntent(_ f: BoundAdmissionRegistrationFixture) throws -> Bool {
        let directory = try f.directory()
        defer { directory.close() }
        return try UpdateAdmissionFirstRegistrationRecovery.isPending(in: directory)
    }

    private func uninstallRegistration(_ f: BoundAdmissionRegistrationFixture, inventory: InstallationInventory,
        placement: ReleaseDestinationLease) throws -> UpdateAdmissionRegistrationRecord? {
        let lease = try InstallationStorageLease(anchor: f.root.path, relativeDirectory: "machine", owner: getuid(), fileAccess: .readOnlySnapshot)
        let store = try PreparationIntentStore(lease: lease, macID: inventory.macID, maximumRecords: 64,
            initialize: false, opening: .retainedPolicyVerification)
        defer { try? store.close() }
        return try store.uninstallAdmissionRegistration(in: placement, installationID: inventory.installationID,
            releaseDigest: inventory.releaseDigest)
    }

    private func assertLegacyUninstall(_ f: BoundAdmissionRegistrationFixture, inventory: InstallationInventory) throws {
        let placement = try f.directory()
        defer { placement.close() }
        let activity = try f.activity()
        let legacy = try UninstallLegacyActivity(activity: activity, directory: placement, verifyStore: {
            guard try self.uninstallRegistration(f, inventory: inventory, placement: placement) == nil else {
                throw UninstallDrainError.wrongInstallation
            }
        })
        let token = try XCTUnwrap(legacy.acquireQuiescence())
        token.close()
    }

    func testStartupAfterInterruptedPublicationRestoresSharedActivityAndLegacyUninstall() throws {
        for partial in [false, true] {
            let f = try fixture()
            let inventory = try XCTUnwrap(f.machine.store.inventory())
            try assertLegacyUninstall(f, inventory: inventory)
            XCTAssertThrowsError(try provision(f) { stage in
                if case .intentRetained = stage, !partial { throw Fault.interrupted }
                if case .file(.published(.machine)) = stage, partial { throw Fault.interrupted }
            }) { XCTAssertEqual($0 as? Fault, .interrupted) }
            XCTAssertThrowsError(try f.activity().acquireShared())
            XCTAssertThrowsError(try assertLegacyUninstall(f, inventory: inventory))
            try f.machine.reopen()
            let activity = try f.activity()
            let result = try AdministrativeSetupService.openOwnedStartup(activity, verify: { inventory }, hasRecovery: { _ in
                try hasIntent(f)
            }, recover: { verified in
                XCTAssertEqual(verified, inventory)
                XCTAssertEqual(try recover(f), .aborted)
            }, makePending: { verified in
                let shared = try activity.acquireShared()
                defer { shared.close() }
                return verified
            })
            XCTAssertEqual(result, inventory)
            XCTAssertEqual(try f.machine.store.retainedRuntimeCompatibilityInputs().schemaVersion, 7)
            XCTAssertNil(try f.machine.store.updateAdmissionRegistration())
            XCTAssertFalse(try hasIntent(f))
            XCTAssertFalse(FileManager.default.fileExists(atPath: try f.path(.machine)))
            try assertLegacyUninstall(f, inventory: inventory)
        }
    }

    func testAbortCanResumeAfterItsFirstOwnedRemoval() throws {
        let f = try fixture()
        XCTAssertThrowsError(try provision(f) { stage in
            if case .file(.published(.machine)) = stage { throw Fault.interrupted }
        })
        XCTAssertThrowsError(try recover(f) { scope in
            if scope == .machine { throw Fault.interrupted }
        }) { XCTAssertEqual($0 as? Fault, .interrupted) }
        XCTAssertTrue(try hasIntent(f))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try f.path(.machine)))
        XCTAssertThrowsError(try f.activity().acquireShared())
        try f.machine.reopen()
        XCTAssertEqual(try recover(f), .aborted)
        let ordinary = try f.activity().acquireShared()
        ordinary.close()
    }

    func testAbortPreservesEveryFileWhenAStagedIdentityWasReplaced() throws {
        let f = try fixture()
        XCTAssertThrowsError(try provision(f) { stage in
            if case .file(.published(.machine)) = stage { throw Fault.interrupted }
        })
        let path = f.machinePath + "/" + UpdateAdmissionFirstRegistrationIntent.fileName
        let intent = try UpdateAdmissionFirstRegistrationIntent.decode(Data(contentsOf: URL(fileURLWithPath: path)))
        let registration = try intent.checkedRegistration()
        let staged = f.machinePath + "/.remozio-first-admission-\(registration.revision.uuidString)-1"
        try f.replace(staged)
        XCTAssertThrowsError(try recover(f)) { XCTAssertEqual($0 as? JournalLeaseError, .identityChanged) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: try f.path(.machine)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged))
        XCTAssertTrue(try hasIntent(f))
    }

    func testStartupCompletesAnExactCommittedIntentWithoutChangingTheRegisteredBoundary() throws {
        let f = try fixture()
        try f.machine.reopen(hook: { throw Fault.interrupted })
        XCTAssertThrowsError(try provision(f))
        try f.machine.reopen()
        let registration = try XCTUnwrap(f.machine.store.updateAdmissionRegistration())
        let inventory = try XCTUnwrap(f.machine.store.inventory())
        let activity = try f.activity()
        let placement = try f.directory()
        defer { placement.close() }
        XCTAssertThrowsError(try activity.acquireShared())
        XCTAssertThrowsError(try uninstallRegistration(f, inventory: inventory, placement: placement))
        let result = try AdministrativeSetupService.openOwnedStartup(activity, verify: { inventory }, hasRecovery: { _ in
            try hasIntent(f)
        }, recover: { _ in
            XCTAssertEqual(try recover(f), .reconciled)
        }, makePending: { _ in
            let shared = try activity.acquireShared()
            defer { shared.close() }
            return try uninstallRegistration(f, inventory: inventory, placement: placement)
        })
        XCTAssertEqual(result, registration)
        XCTAssertEqual(try f.machine.store.updateAdmissionRegistration(), registration)
        XCTAssertEqual(try f.machine.store.retainedRuntimeCompatibilityInputs().schemaVersion, 16)
        XCTAssertFalse(try hasIntent(f))
        for (scope, identity) in [(UpdateAdmissionScope.machine, registration.machine)] + registration.accounts.map({ (.account($0.accountID), $0.identity) }) {
            let file = Darwin.open(try f.path(scope), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { throw JournalLeaseError.system(errno) }
            defer { _ = Darwin.close(file) }
            XCTAssertEqual(try UpdateAdmissionLockIdentity.read(from: file), identity)
        }
    }

    func testChangedInventoryStaysClosedForRecovery() throws {
        let changed = try fixture()
        XCTAssertThrowsError(try provision(changed) { stage in
            if case .intentRetained = stage { throw Fault.interrupted }
        })
        try changed.addAccount(Data(repeating: 96, count: 16))
        XCTAssertEqual(try recover(changed), .recoveryRequired)
        XCTAssertThrowsError(try changed.activity().acquireShared())
    }

    func testRecoveryWaitsForAServiceThatHoldsTheActivityLockForAMoment() throws {
        let f = try fixture()
        XCTAssertThrowsError(try provision(f) { if case .intentRetained = $0 { throw Fault.interrupted } })
        try f.machine.reopen()
        let service = try f.activity(), setup = try f.activity()
        let held = try service.acquireSetupStartupInspection()
        defer { held.close() }
        var waits = 0
        XCTAssertThrowsError(try UpdateAdmissionFirstRegistrationRecovery.acquireActivity(setup, attempts: 3, wait: { waits += 1 })) {
            XCTAssertEqual($0 as? ReleaseActivityError, .busy)
        }
        XCTAssertEqual(waits, 2)
        XCTAssertTrue(try hasIntent(f))
        waits = 0
        let token = try UpdateAdmissionFirstRegistrationRecovery.acquireActivity(setup, wait: {
            waits += 1
            if waits == 2 { held.close() }
        })
        XCTAssertEqual(waits, 2)
        token.close()
        XCTAssertEqual(try recover(f), .aborted)
        XCTAssertFalse(try hasIntent(f))
    }

    func testNoAttemptLeavesStartupWithoutARegistrationOrALock() throws {
        let f = try fixture()
        XCTAssertEqual(try recover(f), .absent)
        XCTAssertEqual(try f.machine.store.retainedRuntimeCompatibilityInputs().schemaVersion, 7)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try f.path(.machine)))
    }

    func testProductionHasNoStandaloneCandidateStorageEnableCaller() throws {
        let core = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roots = [core.appendingPathComponent("Sources"), core.deletingLastPathComponent().appendingPathComponent("app")]
        let reference = try NSRegularExpression(pattern: #"\bUpdateSchedulingCurrentCandidate\s*\.\s*enableStorage(?:InLease)?\b"#)
        for root in roots {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                XCTAssertNil(reference.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)), file.lastPathComponent)
            }
        }
    }

}
