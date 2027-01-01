import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class UpdateAdmissionRepairTests: XCTestCase {
    private enum Fault: Error { case interrupted }
    private typealias Fixture = BoundAdmissionRegistrationFixture
    private let foreignBytes = Data("not a Remozio lock".utf8)

    private func fixture() throws -> Fixture {
        try .init(machine: UpdateCandidateStorageFixture(enable: false, admission: true), enable: false)
    }

    private func inLease<Value>(_ f: Fixture,
        _ body: (ReleaseActivityToken, ReleaseDestinationLease, ProtectedSetupDirectory) throws -> Value) throws -> Value {
        let token = try f.activity().acquireFirstUpdateAdmissionProvisioning()
        let directory = try f.directory()
        let custody = try ProtectedSetupDirectory(anchor: f.root.path, relativePath: "machine", owner: getuid(), createIfMissing: false)
        defer { custody.close(); directory.close(); token.close() }
        return try body(token, directory, custody)
    }

    @discardableResult
    private func provision(_ f: Fixture,
        stage: (UpdateAdmissionFirstRegistration.Stage) throws -> Void = { _ in }) throws -> UpdateAdmissionRegistrationRecord {
        try inLease(f) { activity, directory, custody in
            try UpdateAdmissionFirstRegistration.prepareInLease(directory: directory, custody: custody, owner: getuid(),
                activity: activity, store: f.machine.store, installedRelease: f.machine.release, policy: f.machine.policy,
                verifyCurrent: {}, didStage: stage)
        }
    }

    private func stopAfterIntent(_ f: Fixture) throws {
        XCTAssertThrowsError(try provision(f) { if case .intentRetained = $0 { throw Fault.interrupted } })
        try f.machine.reopen()
    }

    private func repair(_ f: Fixture, stage: (UpdateAdmissionRepair.Stage) throws -> Void = { _ in }) throws -> Int {
        try inLease(f) { activity, directory, custody in
            try UpdateAdmissionRepair.startInLease(directory: directory, custody: custody, owner: getuid(), activity: activity,
                store: f.machine.store, verifyHost: { try $0.compareRelease(f.machine.release) }, didStage: stage)
        }
    }

    private func start(_ f: Fixture) throws -> UpdateAdmissionFirstRegistrationRecovery.Outcome {
        try inLease(f) { activity, directory, custody in
            try UpdateAdmissionFirstRegistrationRecovery.continueInLease(directory: directory, custody: custody, owner: getuid(),
                activity: activity, store: f.machine.store, verifyHost: { try $0.compareRelease(f.machine.release) })
        }
    }

    private func path(_ f: Fixture, _ name: String) -> String { f.machinePath + "/" + name }

    private func place(_ f: Fixture, _ name: String) throws {
        try foreignBytes.write(to: URL(fileURLWithPath: path(f, name)), options: .withoutOverwriting)
    }

    private func names(_ f: Fixture) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: f.machinePath))
    }

    private func setAside(_ f: Fixture) throws -> [String] {
        let folders = try names(f).filter { $0.hasPrefix("set-aside-") }
        guard let folder = folders.first else { return [] }
        XCTAssertEqual(folders.count, 1)
        var info = stat()
        XCTAssertEqual(lstat(path(f, folder), &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        return try FileManager.default.contentsOfDirectory(atPath: path(f, folder)).sorted()
    }

    private func assertOpenForWork(_ f: Fixture, schema: Int64 = 7) throws {
        XCTAssertEqual(try f.machine.store.retainedRuntimeCompatibilityInputs().schemaVersion, schema)
        XCTAssertFalse(try names(f).contains(where: UpdateAdmissionRepairRecord.isLockName))
        XCTAssertFalse(try names(f).contains(UpdateAdmissionFirstRegistrationIntent.fileName))
        XCTAssertFalse(try names(f).contains(UpdateAdmissionRepairRecord.fileName))
        try f.activity().acquireShared().close()
        let placement = try f.directory()
        defer { placement.close() }
        let legacy = try UninstallLegacyActivity(activity: f.activity(), directory: placement, verifyStore: {})
        try XCTUnwrap(legacy.acquireQuiescence()).close()
    }

    func testAnUnknownLockFileIsKeptAndRemozioWorksAgain() throws {
        let f = try fixture()
        try stopAfterIntent(f)
        try place(f, UpdateAdmissionBarrier.fileName)
        XCTAssertThrowsError(try start(f))
        try f.machine.reopen()
        XCTAssertThrowsError(try f.activity().acquireShared())
        XCTAssertEqual(try repair(f), 1)
        XCTAssertEqual(try setAside(f), [UpdateAdmissionBarrier.fileName])
        let folder = try XCTUnwrap(names(f).first { $0.hasPrefix("set-aside-") })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path(f, folder + "/" + UpdateAdmissionBarrier.fileName))), foreignBytes)
        try assertOpenForWork(f)
        XCTAssertThrowsError(try repair(f)) { XCTAssertEqual($0 as? UpdateAdmissionRepair.Failure, .nothingToRepair) }
        try provision(f)
        XCTAssertNotNil(try f.machine.store.updateAdmissionRegistration())
    }

    func testEveryKindOfEntryWithALockNameIsMovedWithAndWithoutAnIntent() throws {
        for hasIntent in [true, false] {
            let f = try fixture()
            if hasIntent { try stopAfterIntent(f) }
            let account = try UpdateAdmissionScope.account(f.machine.account).fileName
            XCTAssertEqual(symlink("missing-file", path(f, UpdateAdmissionBarrier.fileName)), 0)
            XCTAssertEqual(mkdir(path(f, account), 0o755), 0)
            try place(f, "update-admission-x.lock")
            try place(f, "other-file")
            let linked = "update-admission-linked.lock"
            XCTAssertEqual(link(path(f, "other-file"), path(f, linked)), 0)
            let setupFile = ".remozio-setup-" + UUID().uuidString
            try place(f, setupFile)
            XCTAssertEqual(try repair(f), 4)
            XCTAssertEqual(try setAside(f), [UpdateAdmissionBarrier.fileName, account, "update-admission-x.lock", linked].sorted())
            XCTAssertTrue(try names(f).isSuperset(of: ["other-file", setupFile]))
            try assertOpenForWork(f)
        }
    }

    func testARepairKeepsTheFilesThatTheNormalAbortAccepts() throws {
        let f = try fixture()
        XCTAssertThrowsError(try provision(f) { if case .file(.published(.machine)) = $0 { throw Fault.interrupted } })
        try f.machine.reopen()
        let staged = try XCTUnwrap(names(f).first(where: UpdateAdmissionFileProvisioning.isFirstStagingName))
        XCTAssertEqual(chmod(path(f, staged), 0o644), 0)
        XCTAssertThrowsError(try start(f))
        try f.machine.reopen()
        XCTAssertEqual(try repair(f), 1)
        XCTAssertEqual(try setAside(f), [staged])
        try assertOpenForWork(f)
    }

    func testAnIntentWithOnlyExpectedFilesNeedsNoFolder() throws {
        let f = try fixture()
        try stopAfterIntent(f)
        XCTAssertEqual(try repair(f), 0)
        XCTAssertEqual(try setAside(f), [])
        try assertOpenForWork(f)
    }

    func testAnIntentThatDoesNotMatchTheInventoryIsSetAside() throws {
        let f = try fixture()
        try stopAfterIntent(f)
        try f.addAccount(Data(repeating: 96, count: 16))
        XCTAssertEqual(try start(f), .recoveryRequired)
        XCTAssertEqual(try repair(f), 3)
        XCTAssertTrue(try setAside(f).contains(UpdateAdmissionFirstRegistrationIntent.fileName))
        try assertOpenForWork(f)
    }

    /// Setup continues an interrupted repair at its next start, and normal work stays closed until then.
    func testARepairCanStopAfterEveryStep() throws {
        for damaged in [true, false] {
            func prepared() throws -> Fixture {
                let f = try fixture()
                try stopAfterIntent(f)
                if damaged { try Data("{}".utf8).write(to: URL(fileURLWithPath: path(f, UpdateAdmissionFirstRegistrationIntent.fileName))) }
                try place(f, UpdateAdmissionBarrier.fileName)
                try place(f, "update-admission-x.lock")
                return f
            }
            var stages: [UpdateAdmissionRepair.Stage] = []
            let complete = try prepared()
            let count = try repair(complete) { stages.append($0) }
            XCTAssertEqual(stages.first, .recordRetained)
            XCTAssertEqual(stages.last, .checked)
            if damaged { XCTAssertEqual(stages.dropLast().last, .moved(UpdateAdmissionFirstRegistrationIntent.fileName)) }
            else { XCTAssertEqual(stages.dropLast().last, .recovered) }
            for stop in stages.indices {
                let f = try prepared()
                var reached = 0
                XCTAssertThrowsError(try repair(f) { _ in
                    defer { reached += 1 }
                    if reached == stop { throw Fault.interrupted }
                }) { XCTAssertEqual($0 as? Fault, .interrupted) }
                XCTAssertThrowsError(try f.activity().acquireShared(), "\(stages[stop])")
                XCTAssertThrowsError(try provision(f), "\(stages[stop])")
                try f.machine.reopen()
                XCTAssertEqual(try start(f), .repaired, "\(stages[stop])")
                XCTAssertEqual(try setAside(f).count, count)
                try assertOpenForWork(f)
                XCTAssertEqual(try start(f), .absent)
            }
        }
    }

    private func isAvailable(_ f: Fixture) throws -> Bool {
        let directory = try f.directory()
        defer { directory.close() }
        return try UpdateAdmissionRepair.isAvailable(directory: directory, macID: f.machine.mac, owner: getuid()) {
            try InstallationStorageLease(anchor: f.root.path, relativeDirectory: "machine", owner: getuid(), fileAccess: .readOnlySnapshot)
        }
    }

    func testARepairIsOfferedOnlyWhileItCanWork() throws {
        let f = try fixture()
        XCTAssertFalse(try isAvailable(f))
        try stopAfterIntent(f)
        XCTAssertTrue(try isAvailable(f))
        XCTAssertEqual(try repair(f), 0)
        XCTAssertFalse(try isAvailable(f))
        try place(f, "update-admission-x.lock")
        XCTAssertTrue(try isAvailable(f))
        XCTAssertThrowsError(try repair(f) { if case .moved = $0 { throw Fault.interrupted } })
        try f.machine.reopen()
        XCTAssertTrue(try isAvailable(f))
        XCTAssertEqual(try start(f), .repaired)
        XCTAssertFalse(try isAvailable(f))
        try provision(f)
        XCTAssertFalse(try isAvailable(f))
    }

    /// Returns whether the service would offer a repair. It does not offer one when the check fails.
    private func isOffered(_ f: Fixture) -> Bool { (try? isAvailable(f)) ?? false }

    func testAnInterruptedRepairIsOfferedOnlyWhileItsRecordAndFilesAreUsable() throws {
        func interrupted(after stage: UpdateAdmissionRepair.Stage) throws -> Fixture {
            let f = try fixture()
            try stopAfterIntent(f)
            try place(f, UpdateAdmissionBarrier.fileName)
            try place(f, "update-admission-x.lock")
            XCTAssertThrowsError(try repair(f) { if $0 == stage { throw Fault.interrupted } })
            try f.machine.reopen()
            return f
        }
        // The files move in the order of their names, so the machine lock is still in its place.
        let moved = UpdateAdmissionRepair.Stage.moved("update-admission-x.lock")
        for stage in [.recordRetained, moved, .recovered, .checked] {
            let f = try interrupted(after: stage)
            XCTAssertTrue(isOffered(f), "\(stage)")
            XCTAssertEqual(try repair(f), 2, "\(stage)")
            try assertOpenForWork(f)
        }
        let damages: [(String, (Fixture) throws -> Void)] = [
            ("record", { try Data("{}".utf8).write(to: URL(fileURLWithPath: self.path($0, UpdateAdmissionRepairRecord.fileName))) }),
            ("inventory", { try $0.addAccount(Data(repeating: 96, count: 16)) }),
            ("changed file", { try $0.replace(self.path($0, UpdateAdmissionBarrier.fileName)) }),
            ("missing file", { try FileManager.default.removeItem(atPath: self.path($0, UpdateAdmissionBarrier.fileName)) }),
            ("moved file came back", { try self.place($0, "update-admission-x.lock") }),
            ("folder", { f in
                let folder = try XCTUnwrap(self.names(f).first { $0.hasPrefix("set-aside-") })
                XCTAssertEqual(chmod(self.path(f, folder), 0o755), 0)
            })]
        for (name, damage) in damages {
            let f = try interrupted(after: moved)
            try damage(f)
            XCTAssertFalse(isOffered(f), name)
            XCTAssertThrowsError(try repair(f), name)
            XCTAssertThrowsError(try f.activity().acquireShared(), name)
        }
    }

    func testACommittedRegistrationIsNeverRepaired() throws {
        let f = try fixture()
        try provision(f)
        try f.replace(try f.path(.machine))
        let before = try names(f)
        XCTAssertThrowsError(try repair(f)) { XCTAssertEqual($0 as? UpdateAdmissionRepair.Failure, .notRepairable) }
        XCTAssertEqual(try names(f), before)
    }

    func testARepairRefusesDuringAnUninstallOrOnAnotherHost() throws {
        let f = try fixture()
        try place(f, UpdateAdmissionBarrier.fileName)
        let record = UninstallDrainRecord.Phase.admissionClosed.fileName
        try place(f, record)
        var before = try names(f)
        XCTAssertThrowsError(try repair(f))
        XCTAssertEqual(try names(f), before)
        try FileManager.default.removeItem(atPath: path(f, record))
        before = try names(f)
        XCTAssertThrowsError(try inLease(f) { activity, directory, custody in
            try UpdateAdmissionRepair.startInLease(directory: directory, custody: custody, owner: getuid(), activity: activity,
                store: f.machine.store, verifyHost: { _ in throw Fault.interrupted })
        }) { XCTAssertEqual($0 as? Fault, .interrupted) }
        XCTAssertEqual(try names(f), before)
    }

    func testAnEntryThatChangesDuringTheRepairIsNotMoved() throws {
        let f = try fixture()
        let lock = UpdateAdmissionBarrier.fileName
        try place(f, lock)
        XCTAssertThrowsError(try repair(f) { if $0 == .recordRetained { try f.replace(self.path(f, lock)) } }) {
            XCTAssertEqual($0 as? JournalLeaseError, .identityChanged)
        }
        XCTAssertTrue(try names(f).contains(lock))
        XCTAssertEqual(try setAside(f), [])
        XCTAssertThrowsError(try f.activity().acquireShared())
    }

    func testOnlyLockAndStagedNamesCanBeMoved() throws {
        let staged = ".remozio-first-admission-" + UUID().uuidString
        for name in ["update-admission.lock", "update-admission-x.lock", staged + "-0", staged + "-12"] {
            XCTAssertTrue(UpdateAdmissionRepairRecord.isLockName(name), name)
        }
        for name in ["activity.lock", "update-admission.lock.old", UpdateAdmissionFirstRegistrationIntent.fileName, UpdateAdmissionRepairRecord.fileName,
            staged, staged + "-", staged + "-1x", staged + "x1", ".remozio-first-admission-1", ".remozio-setup-" + UUID().uuidString] {
            XCTAssertFalse(UpdateAdmissionRepairRecord.isLockName(name), name)
        }
        let f = try fixture()
        try place(f, "activity-copy")
        let inventory = try XCTUnwrap(f.machine.store.inventory())
        let directory = try f.directory()
        defer { directory.close() }
        let object = try XCTUnwrap(directory.withDirectory { try UninstallRecoveryFiles.named($0, "activity-copy") })
        for names in [["activity-copy"], [UpdateAdmissionFirstRegistrationIntent.fileName, "update-admission.lock"],
            ["update-admission.lock", "update-admission.lock"], []] {
            XCTAssertThrowsError(try UpdateAdmissionRepairRecord(folder: UUID(), schema: 7, inventory: inventory,
                entries: names.map { .init(name: $0, object: object) }), "\(names)")
        }
    }
}
