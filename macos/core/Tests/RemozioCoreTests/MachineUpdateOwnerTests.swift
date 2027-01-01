import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class MachineUpdateOwnerTests: XCTestCase {
    private enum Fault: Error { case stopped }
    private typealias Phase = MachineUpdateRecord.Phase

    /// A real store with a selected copy, real locks and an installed app folder.
    private final class Fixture {
        let bound: BoundAdmissionRegistrationFixture
        let directory: ProtectedSetupDirectory
        let journal: MachineUpdateJournal
        let inventory: InstallationInventory
        let copy: PreparationIntentRecord
        var record: MachineUpdateRecord
        var machine: UpdateCandidateStorageFixture { bound.machine }
        var copyURL: URL { URL(fileURLWithPath: copy.parent).appendingPathComponent(copy.bundleName) }
        var recordURL: URL { URL(fileURLWithPath: bound.machinePath).appendingPathComponent(MachineUpdateRecord.fileName) }

        init() throws {
            bound = try .init(machine: .init(admission: true, ownedInstalledBundle: true))
            let registration = try bound.prepare(), machine = bound.machine
            inventory = try XCTUnwrap(machine.store.inventory())
            copy = try machine.copy()
            _ = try machine.select(copy)
            let app = URL(fileURLWithPath: inventory.bundlePath)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            let root = bound.root.path
            let installed = try ReleaseDestinationLease(anchor: root, relativeDirectory: app.deletingLastPathComponent().lastPathComponent, owner: getuid())
            defer { installed.close() }
            record = try .init(macID: machine.mac, installationID: inventory.installationID,
                inventoryDigest: MachineUpdateActivationRecord.digest(inventory.canonicalBytes),
                registrationDigest: MachineUpdateActivationRecord.digest(registration.encoded),
                accounts: [.init(accountID: machine.account, policyDigest: Data(repeating: 8, count: 32))],
                previous: .init(digest: inventory.releaseDigest, generation: 1, bundle: installed.storedCopyIdentity(name: app.lastPathComponent)),
                candidate: .init(digest: XCTUnwrap(copy.copyDigest), generation: 2, bundle: XCTUnwrap(copy.copyIdentity)),
                installed: .init(parent: installed.path, ancestry: installed.storedAncestry(), name: app.lastPathComponent),
                prepared: .init(parent: copy.parent, ancestry: copy.ancestry, name: copy.bundleName))
            directory = try .init(anchor: root, relativePath: "machine", owner: getuid(), createIfMissing: false)
            journal = .init(directory: directory, owner: getuid())
        }
        deinit { directory.close() }

        func open(_ phase: Phase = .staged) throws {
            try journal.create(record)
            let services = [MachineUpdateRecord.Service(label: "x", role: AuthorityCodeRole.setupController.rawValue, accountID: nil, wasOn: true)]
            for next in [Phase.closing, .stopping, .swapping, .checking, .saved, .starting, .done] where record.phase != phase {
                record = try journal.advance(record, to: next, services: next == .stopping ? services : nil)
            }
        }
        func owner(macID: Data? = nil, releaseDigest: Data? = nil, application: String? = nil) -> MachineUpdateOwner {
            let root = bound.root.path
            return .init(journal: journal, macID: macID ?? machine.mac, installationID: inventory.installationID,
                releaseDigest: releaseDigest ?? inventory.releaseDigest, application: application ?? inventory.bundlePath,
                openFolder: { try Self.folder($0, root: root) }, withStore: { [machine] in try $0(machine.store) },
                openAdmission: { try .init(anchor: root, relativeDirectory: "machine", owner: getuid(), expected: $0) })
        }
        static func folder(_ path: String, root: String) throws -> ReleaseDestinationLease {
            guard path.hasPrefix(root + "/") else { throw JournalLeaseError.invalidPath }
            return try .init(anchor: root, relativeDirectory: String(path.dropFirst(root.count + 1)), owner: getuid())
        }
        func forget() throws {
            let root = bound.root.path
            try MachineUpdateCleanup.forgetMissingCopies(in: machine.store) { try Self.folder($0, root: root) }
        }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    }

    func testAnUpdateThatDidNotStartIsUndone() throws {
        for phase in [Phase.staged, .closing] {
            let f = try Fixture()
            XCTAssertEqual(try f.owner().run(), .noUpdate)
            try f.open(phase)
            XCTAssertEqual(try f.owner().run(), .undone, "\(phase)")
            XCTAssertFalse(f.exists(f.copyURL)); XCTAssertFalse(f.exists(f.recordURL))
            XCTAssertTrue(f.exists(URL(fileURLWithPath: f.inventory.bundlePath)))
            // The locks are free again.
            try f.bound.activity().acquireExclusive().close()
            // The store still names the copy. The setup service forgets it.
            XCTAssertEqual(try f.machine.store.records().map(\.phase), [.copyRecorded])
            XCTAssertEqual(try f.machine.store.updateCandidate()?.selected, true)
            try f.forget()
            XCTAssertEqual(try f.machine.store.records(), [])
            XCTAssertEqual(try f.machine.store.updateCandidate()?.selected, false)
            try f.forget()
            XCTAssertEqual(try f.owner().run(), .noUpdate)
        }
    }

    func testACopyThatExistsIsNotForgotten() throws {
        let f = try Fixture()
        try f.forget()
        XCTAssertEqual(try f.machine.store.records(), [f.copy])
        XCTAssertEqual(try f.machine.store.updateCandidate()?.selected, true)
        // Another folder at the same path does not prove that the copy is gone.
        let folder = URL(fileURLWithPath: f.copy.parent)
        try FileManager.default.moveItem(at: folder, to: folder.appendingPathExtension("old"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try f.forget()
        XCTAssertEqual(try f.machine.store.records(), [f.copy])
    }

    func testEachStopContinuesAtTheNextRun() throws {
        for stop in MachineUpdateOwner.Stage.allCases {
            let f = try Fixture()
            try f.open()
            XCTAssertThrowsError(try f.owner().run(didReach: { if $0 == stop { throw Fault.stopped } })) { XCTAssertEqual($0 as? Fault, .stopped) }
            XCTAssertEqual(f.exists(f.copyURL), stop == .copyEmptied, "\(stop)")
            XCTAssertEqual(f.exists(f.recordURL), stop != .recordRemoved, "\(stop)")
            XCTAssertEqual(try f.owner().run(), stop == .recordRemoved ? .noUpdate : .undone)
            XCTAssertFalse(f.exists(f.copyURL)); XCTAssertFalse(f.exists(f.recordURL))
        }
    }

    func testEveryOtherPhaseLeavesTheRecordAndTheCopy() throws {
        let expected: [Phase: MachineUpdateInterruption.Action] = [.stopping: .turnOnServices, .swapping: .goBack, .checking: .goBack,
                                                                   .saved: .stop, .starting: .stop, .done: .stop]
        for (phase, action) in expected {
            let f = try Fixture()
            try f.open(phase)
            let bytes = try Data(contentsOf: f.recordURL)
            XCTAssertEqual(try f.owner().run(), .left(phase, action))
            XCTAssertEqual(try Data(contentsOf: f.recordURL), bytes); XCTAssertTrue(f.exists(f.copyURL))
        }
    }

    func testAnotherAppAtAKnownPlaceLeavesTheRecord() throws {
        for replaceInstalled in [true, false] {
            let f = try Fixture()
            try f.open()
            let url = replaceInstalled ? URL(fileURLWithPath: f.inventory.bundlePath) : f.copyURL
            try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("old"))
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            XCTAssertEqual(try f.owner().run(), .left(.staged, .stop))
            XCTAssertTrue(f.exists(url)); XCTAssertTrue(f.exists(f.recordURL))
        }
    }

    func testARecordOfAnotherInstallationOrADamagedRecordChangesNothing() throws {
        let f = try Fixture()
        try f.open()
        for owner in [f.owner(macID: Data(repeating: 99, count: 16)), f.owner(releaseDigest: Data(repeating: 99, count: 32)),
                      f.owner(application: "/Applications/Other.app")] {
            XCTAssertThrowsError(try owner.run()) { XCTAssertFalse(MachineUpdateOwnerEntry.isTemporary($0)) }
        }
        XCTAssertTrue(f.exists(f.copyURL))
        try FileManager.default.removeItem(at: f.recordURL)
        try Data("x".utf8).write(to: f.recordURL); XCTAssertEqual(chmod(f.recordURL.path, 0o600), 0)
        XCTAssertThrowsError(try f.owner().run()) { XCTAssertFalse(MachineUpdateOwnerEntry.isTemporary($0)) }
        XCTAssertTrue(f.exists(f.copyURL)); XCTAssertTrue(f.exists(f.recordURL))
    }

    func testAnInventoryThatChangedAfterTheRecordChangesNothing() throws {
        let f = try Fixture()
        try f.bound.addAccount(Data(repeating: 91, count: 16))
        try f.open()
        XCTAssertThrowsError(try f.owner().run()) { XCTAssertEqual($0 as? RuntimePreparationError, .changedScope) }
        XCTAssertTrue(f.exists(f.copyURL)); XCTAssertTrue(f.exists(f.recordURL))
    }

    func testTheJobWaitsForOpenWorkWithoutAChange() throws {
        let f = try Fixture()
        try f.open()
        let work = try f.bound.activity().acquireShared()
        XCTAssertThrowsError(try f.owner().run()) { XCTAssertTrue(MachineUpdateOwnerEntry.isTemporary($0)) }
        XCTAssertTrue(f.exists(f.copyURL)); XCTAssertTrue(f.exists(f.recordURL))
        work.close()
        var late = f.owner()
        late.timeLimit = .zero
        XCTAssertThrowsError(try late.run()) { XCTAssertTrue(MachineUpdateOwnerEntry.isTemporary($0)) }
        XCTAssertTrue(f.exists(f.copyURL))
        XCTAssertEqual(try f.owner().run(), .undone)
    }

    func testOnlyATemporaryProblemAsksForAnotherRun() throws {
        func status(_ run: () throws -> MachineUpdateOwner.Outcome) -> (Int32, [String]) {
            var lines: [String] = []
            return (MachineUpdateOwnerEntry.status(report: { lines.append($0) }, run), lines)
        }
        for outcome in [MachineUpdateOwner.Outcome.noUpdate, .undone, .left(.swapping, .goBack)] {
            let (code, lines) = status { outcome }
            XCTAssertEqual(code, EX_OK); XCTAssertEqual(lines.count, 1)
        }
        XCTAssertEqual(status { .left(.swapping, .goBack) }.1,
            ["The update job cannot continue this update. Nothing changed. phase=swapping action=goBack"])
        for error in [JournalLeaseError.busy, ReleaseActivityError.busy, UpdateAdmissionBarrierError.busy] as [any Error] {
            XCTAssertEqual(status { throw error }.0, EX_TEMPFAIL, "\(error)")
        }
        for error in [PreparationStoreError.corruptRecord, JournalLeaseError.unsafeMetadata, RuntimePreparationError.changedScope,
                      DynamicCodeValidation.Failure.unavailable] as [any Error] {
            XCTAssertEqual(status { throw error }.0, EX_OK, "\(error)")
        }
        if getuid() != 0 { XCTAssertEqual(MachineUpdateOwnerEntry.run(report: { _ in XCTFail("No message") }), EX_NOPERM) }
    }
}
