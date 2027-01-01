import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class MachineUpdateRecordTests: XCTestCase {
    private enum Fault: Error { case stopped }
    private typealias Phase = MachineUpdateRecord.Phase
    private typealias Layout = MachineUpdateInterruption.Layout

    private static let account = Data(repeating: 3, count: 16)
    private static let services: [MachineUpdateRecord.Service] = [
        .init(label: "dev.sebastiano.remozio.macos.authority", role: AuthorityCodeRole.authority.rawValue, accountID: account, wasOn: true),
        .init(label: "dev.sebastiano.remozio.macos.bridge", role: AuthorityCodeRole.bridgeEndpoint.rawValue, accountID: nil, wasOn: false)
    ]
    private static let allowed: [Phase: Set<Phase>] = [
        .staged: [.closing], .closing: [.stopping], .stopping: [.swapping], .swapping: [.checking, .goingBack],
        .checking: [.saved, .goingBack], .saved: [.starting], .starting: [.done], .goingBack: [], .done: []
    ]

    private static func record(old: UpdateAdmissionLockIdentity = .init(testVolume: 1, fileID: 10),
        new: UpdateAdmissionLockIdentity = .init(testVolume: 1, fileID: 11),
        installed: MachineUpdateRecord.Place = .init(parent: "/Applications", ancestry: [.init(testVolume: 1, fileID: 2)], name: "Remozio.app"),
        prepared: MachineUpdateRecord.Place = .init(parent: "/Library/Remozio", ancestry: [.init(testVolume: 1, fileID: 3)], name: "Next.app"),
        accounts: [MachineUpdateRecord.Account] = [.init(accountID: account, policyDigest: Data(repeating: 8, count: 32))],
        generation: UInt64 = 8) throws -> MachineUpdateRecord {
        try .init(macID: Data(repeating: 1, count: 16), installationID: Data(repeating: 2, count: 16),
            inventoryDigest: Data(repeating: 4, count: 32), registrationDigest: Data(repeating: 5, count: 32), accounts: accounts,
            previous: .init(digest: Data(repeating: 6, count: 32), generation: 7, bundle: old),
            candidate: .init(digest: Data(repeating: 7, count: 32), generation: generation, bundle: new),
            installed: installed, prepared: prepared)
    }
    private static func route(to phase: Phase) -> [Phase] {
        switch phase {
        case .goingBack: [.closing, .stopping, .swapping, .checking, .goingBack]
        default: Array([Phase.closing, .stopping, .swapping, .checking, .saved, .starting, .done]
            .prefix([Phase.staged, .closing, .stopping, .swapping, .checking, .saved, .starting, .done].firstIndex(of: phase)!))
        }
    }
    private static func record(in phase: Phase, from start: MachineUpdateRecord? = nil) throws -> MachineUpdateRecord {
        try route(to: phase).reduce(start ?? record()) { try $0.advancing(to: $1, services: $1 == .stopping ? services : nil) }
    }

    private final class Folder {
        let files: ReleaseActivityFixture
        let directory: ProtectedSetupDirectory
        let journal: MachineUpdateJournal
        var url: URL { files.directory.appendingPathComponent(MachineUpdateRecord.fileName) }
        init(_ files: ReleaseActivityFixture? = nil) throws {
            self.files = try files ?? .init()
            directory = try .init(anchor: self.files.root.path, relativePath: "Machine", owner: getuid(), createIfMissing: false)
            journal = .init(directory: directory, owner: getuid())
        }
        func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: files.directory.path)) }
        deinit { directory.close() }
    }

    // MARK: Record

    func testOnlyTheAgreedTransitionsAreAllowed() throws {
        for from in Phase.allCases {
            let record = try Self.record(in: from)
            XCTAssertEqual(record.phase, from)
            XCTAssertEqual(try MachineUpdateRecord.decode(record.encoded), record)
            for to in Phase.allCases {
                let services = to == .stopping ? Self.services : nil
                if Self.allowed[from]!.contains(to) {
                    let next = try record.advancing(to: to, services: services)
                    XCTAssertEqual(next.phase, to)
                    XCTAssertEqual(next.attemptID, record.attemptID)
                } else {
                    XCTAssertThrowsError(try record.advancing(to: to, services: services), "\(from) -> \(to)") {
                        XCTAssertEqual($0 as? PreparationStoreError, .invalidTransition)
                    }
                }
            }
        }
    }

    func testAReleaseMustDeclareThatItReadsTheRecord() throws {
        let hash = Data(repeating: 7, count: 20), roles = [AuthorityCodeRole.authority, .setupController]
        func validate(versions: Set<UInt64>, in declaring: [AuthorityCodeRole]) throws {
            let components = try roles.map { role in
                try ReleaseComponent(role: role, identifier: "dev.remozio.component.\(role.rawValue)", generation: 1,
                    relativePath: "Contents/MacOS/Component\(role.rawValue)", codeDirectoryHash: hash, build: "1", teamID: "ABCDEFGHIJ",
                    formats: declaring.contains(role)
                        ? [.init(name: MachineUpdateRecord.formatName, readers: versions, writers: versions)] : [])
            }
            let app = try ReleaseComponent(role: .app, identifier: "dev.remozio.app", generation: 1, relativePath: "Contents/MacOS/Remozio",
                codeDirectoryHash: nil, build: "1", teamID: "ABCDEFGHIJ", formats: [])
            let all = [app] + components
            let evidence = try SignedReleaseEvidence(manifest: .init(release: "1", build: "1", components: all),
                codeDirectoryHashes: Dictionary(uniqueKeysWithValues: all.map { ($0.role, hash) }))
            let policy = try AuthorityCodePolicy(entries: all.map {
                try AuthorityCodeEntry(role: $0.role, teamID: "ABCDEFGHIJ", identifier: $0.identifier, installedGeneration: 1, minimumGeneration: 1,
                    codeDirectoryHash: hash, active: true)
            })
            try MachineUpdateRecord.validateReaders(evidence, policy: policy)
        }
        try validate(versions: [MachineUpdateRecord.version], in: roles)
        for role in roles {
            XCTAssertThrowsError(try validate(versions: [MachineUpdateRecord.version], in: roles.filter { $0 != role }), "\(role)")
        }
        XCTAssertThrowsError(try validate(versions: [MachineUpdateRecord.version + 1], in: roles))
    }

    func testTheServiceListIsSetOnceAndKept() throws {
        let closing = try Self.record(in: .closing)
        XCTAssertNil(closing.services)
        XCTAssertThrowsError(try closing.advancing(to: .stopping))
        for invalid in [[], [Self.services[0], Self.services[0]],
                        [.init(label: "x", role: 999, accountID: nil, wasOn: true)],
                        [.init(label: "x", role: 2, accountID: Data(repeating: 9, count: 16), wasOn: true)]] {
            XCTAssertThrowsError(try closing.advancing(to: .stopping, services: invalid))
        }
        let stopping = try closing.advancing(to: .stopping, services: Self.services)
        XCTAssertThrowsError(try stopping.advancing(to: .swapping, services: Self.services))
        XCTAssertEqual(try Self.record(in: .goingBack).services, Self.services)
        XCTAssertEqual(try Self.record(in: .done).services, Self.services)
    }

    func testInvalidScopesAreRefused() throws {
        let old = UpdateAdmissionLockIdentity(testVolume: 1, fileID: 10)
        XCTAssertThrowsError(try Self.record(new: old))
        XCTAssertThrowsError(try Self.record(new: .init(testVolume: 2, fileID: 11)))
        XCTAssertThrowsError(try Self.record(generation: 6))
        XCTAssertThrowsError(try Self.record(accounts: []))
        let account = MachineUpdateRecord.Account(accountID: Self.account, policyDigest: Data(repeating: 8, count: 32))
        XCTAssertThrowsError(try Self.record(accounts: [account, account]))
        let ancestry = [UpdateAdmissionLockIdentity(testVolume: 1, fileID: 2)]
        for place in [MachineUpdateRecord.Place(parent: "Applications", ancestry: ancestry, name: "Remozio.app"),
                      .init(parent: "/Applications/..", ancestry: ancestry, name: "Remozio.app"),
                      .init(parent: "/Applications", ancestry: ancestry, name: "a/Remozio.app"),
                      .init(parent: "/Applications", ancestry: [], name: "Remozio.app"),
                      .init(parent: "/Library/Remozio", ancestry: ancestry, name: "Next.app")] {
            XCTAssertThrowsError(try Self.record(installed: place))
        }
    }

    /// macOS can give a volume another device number at a restart, so a record with one is refused.
    func testDeviceNumbersAreNeverStored() throws {
        let historical = UpdateAdmissionLockIdentity(historicalDevice: 5, fileID: 10)
        XCTAssertThrowsError(try Self.record(old: historical))
        XCTAssertThrowsError(try Self.record(installed: .init(parent: "/Applications", ancestry: [historical], name: "Remozio.app")))
        let text = try XCTUnwrap(String(data: Self.record(in: .stopping).encoded, encoding: .utf8))
        XCTAssertFalse(text.contains("\"device\"")); XCTAssertFalse(text.contains("\"inode\""))
    }

    func testOnlyTheExactCanonicalBytesAreRead() throws {
        let bytes = try Self.record(in: .stopping).encoded
        let text = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        for changed in ["", "{}", text + "\n", text.replacingOccurrences(of: "\"formatVersion\":1", with: "\"formatVersion\":2"),
                        text.replacingOccurrences(of: "\"stopping\"", with: "\"other\""),
                        text.replacingOccurrences(of: "\"stopping\"", with: "\"staged\""),
                        "{\"extra\":1," + text.dropFirst(), String(repeating: " ", count: MachineUpdateRecord.maximumBytes + 1)] {
            XCTAssertThrowsError(try MachineUpdateRecord.decode(Data(changed.utf8))) {
                XCTAssertEqual($0 as? PreparationStoreError, .corruptRecord)
            }
        }
    }

    // MARK: Comparison with the disk

    func testEveryPhaseAndLayoutHasOneNextAction() {
        let expected: [Phase: [Layout: MachineUpdateInterruption.Action]] = [
            .staged: [.old: .discardCopy, .oldOnly: .discardCopy],
            .closing: [.old: .openAdmission, .oldOnly: .openAdmission],
            .stopping: [.old: .turnOnServices, .oldOnly: .turnOnServices],
            .swapping: [.old: .goBack, .new: .goBack],
            .checking: [.old: .goBack, .new: .goBack],
            .goingBack: [.old: .continueGoingBack, .oldOnly: .continueGoingBack, .new: .continueGoingBack],
            .saved: [.new: .goForward], .starting: [.new: .goForward], .done: [.new: .goForward, .newOnly: .goForward]
        ]
        for phase in Phase.allCases {
            for layout in Layout.allCases {
                XCTAssertEqual(MachineUpdateInterruption.action(phase, layout: layout), expected[phase]![layout] ?? .stop, "\(phase) \(layout)")
            }
        }
    }

    func testTheLayoutComesFromBothIdentities() throws {
        let record = try Self.record(), old = record.previous.bundle, new = record.candidate.bundle
        let other = UpdateAdmissionLockIdentity(testVolume: 1, fileID: 99), moved = UpdateAdmissionLockIdentity(testVolume: 2, fileID: 10)
        func layout(_ a: UpdateAdmissionLockIdentity?, _ b: UpdateAdmissionLockIdentity?) -> Layout {
            MachineUpdateInterruption.layout(record, installed: a, prepared: b)
        }
        XCTAssertEqual(layout(old, new), .old); XCTAssertEqual(layout(old, nil), .oldOnly)
        XCTAssertEqual(layout(new, old), .new); XCTAssertEqual(layout(new, nil), .newOnly)
        for (a, b) in [(nil, nil), (nil, old), (nil, new), (old, old), (new, new), (other, new), (old, other), (new, other), (moved, new)] {
            XCTAssertEqual(layout(a, b), .neither)
        }
    }

    /// Takes the real steps on two folders and stops before and after each of them.
    func testAStopBeforeOrAfterEachStepSelectsTheAgreedAction() throws {
        let f = try Folder(), manager = FileManager.default
        for name in ["Apps", "Next"] {
            try manager.createDirectory(at: f.files.root.appendingPathComponent(name), withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o755])
        }
        let apps = f.files.root.appendingPathComponent("Apps/Remozio.app"), next = f.files.root.appendingPathComponent("Next/Next.app")
        for app in [apps, next] {
            try manager.createDirectory(at: app, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        }
        func lease(_ name: String) throws -> ReleaseDestinationLease {
            try .init(anchor: f.files.root.path, relativeDirectory: name, owner: getuid())
        }
        let installed = try lease("Apps"), prepared = try lease("Next")
        defer { installed.close(); prepared.close() }
        func exchange() throws {
            guard renamex_np(apps.path, next.path, UInt32(RENAME_SWAP)) == 0 else { throw JournalLeaseError.system(errno) }
        }
        var record = try Self.record(old: installed.storedCopyIdentity(name: "Remozio.app"), new: prepared.storedCopyIdentity(name: "Next.app"),
            installed: .init(parent: installed.path, ancestry: installed.storedAncestry(), name: "Remozio.app"),
            prepared: .init(parent: prepared.path, ancestry: prepared.storedAncestry(), name: "Next.app"))
        // A new process knows only the file and the two folders.
        func action() throws -> MachineUpdateInterruption.Action {
            let retained = try XCTUnwrap(f.journal.read()), a = try lease("Apps"), b = try lease("Next")
            defer { a.close(); b.close() }
            return try MachineUpdateInterruption.action(retained.phase, layout: MachineUpdateInterruption.layout(retained, installed: a, prepared: b))
        }
        func layout() throws -> MachineUpdateInterruption.Layout {
            try MachineUpdateInterruption.layout(record, installed: installed, prepared: prepared)
        }
        try f.journal.create(record)
        XCTAssertEqual(try action(), .discardCopy)
        record = try f.journal.advance(record, to: .closing)
        XCTAssertEqual(try action(), .openAdmission)
        record = try f.journal.advance(record, to: .stopping, services: Self.services)
        XCTAssertEqual(try action(), .turnOnServices)
        record = try f.journal.advance(record, to: .swapping)
        XCTAssertEqual(try action(), .goBack)
        try exchange()
        XCTAssertEqual(try action(), .goBack)
        let swapped = record
        record = try f.journal.advance(record, to: .checking)
        XCTAssertEqual(try action(), .goBack)

        // Going back: before and after the apps are exchanged again, and after the copy is deleted.
        record = try f.journal.advance(record, to: .goingBack)
        XCTAssertEqual(try action(), .continueGoingBack)
        // The new app is still installed.
        XCTAssertThrowsError(try f.journal.remove(record, layout: layout))
        XCTAssertEqual(try f.journal.read(), record)
        try exchange()
        XCTAssertEqual(try action(), .continueGoingBack)
        try manager.moveItem(at: next, to: f.files.root.appendingPathComponent("kept"))
        XCTAssertEqual(try action(), .continueGoingBack)
        try manager.moveItem(at: f.files.root.appendingPathComponent("kept"), to: next)
        try f.journal.remove(record, layout: layout)
        XCTAssertNil(try f.journal.read())

        // Forward, with the same apps.
        try exchange()
        record = try Self.record(in: .swapping, from: Self.record(old: swapped.previous.bundle, new: swapped.candidate.bundle,
            installed: swapped.installed, prepared: swapped.prepared))
        try record.encoded.write(to: f.url); XCTAssertEqual(chmod(f.url.path, 0o600), 0)
        for phase in [Phase.checking, .saved, .starting, .done] {
            record = try f.journal.advance(record, to: phase)
            XCTAssertEqual(try action(), phase == .checking ? .goBack : .goForward)
        }
        try manager.removeItem(at: next)
        XCTAssertEqual(try action(), .goForward)

        // An unknown app at the old place, and another folder at a recorded path.
        try manager.createDirectory(at: next, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(try action(), .stop)
        try manager.removeItem(at: next)
        let folder = f.files.root.appendingPathComponent("Next")
        try manager.moveItem(at: folder, to: f.files.root.appendingPathComponent("Next.old"))
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(try action(), .stop)
    }

    // MARK: File

    func testAnInterruptedWriteLeavesTheOldOrTheNewPhase() throws {
        for stopAt in [AdministrativeSetupPublication.Stage.staged, .published] {
            let f = try Folder(), first = try Self.record()
            XCTAssertThrowsError(try f.journal.create(first, didStage: { if $0 == stopAt { throw Fault.stopped } }))
            XCTAssertEqual(try f.journal.read(), stopAt == .published ? first : nil)
            try f.journal.create(first)
            XCTAssertThrowsError(try f.journal.advance(first, to: .closing, didStage: { if $0 == stopAt { throw Fault.stopped } }))
            XCTAssertEqual(try f.journal.read()?.phase, stopAt == .published ? .closing : .staged)
            // The same write again finishes it and leaves no other file.
            let closing = try f.journal.advance(first, to: .closing)
            XCTAssertEqual(try f.journal.read(), closing)
            XCTAssertEqual(try f.names(), [ReleaseActivityBarrier.fileName, MachineUpdateRecord.fileName])
        }
    }

    func testAnotherAttemptCannotReplaceOrRemoveTheRecord() throws {
        let f = try Folder(), record = try Self.record(), other = try Self.record()
        try f.journal.create(record)
        XCTAssertThrowsError(try f.journal.create(other))
        XCTAssertThrowsError(try f.journal.advance(other, to: .closing))
        XCTAssertThrowsError(try f.journal.remove(other, layout: { .old }))
        XCTAssertEqual(try f.journal.read(), record)
        XCTAssertThrowsError(try f.journal.create(Self.record(in: .closing)))
        try f.journal.remove(record, layout: { .old })
        try f.journal.remove(record, layout: { .old })
        XCTAssertNil(try f.journal.read())
    }

    func testARecordIsRemovedOnlyWhenTheDiskShowsTheEnd() throws {
        for phase in Phase.allCases {
            for layout in MachineUpdateInterruption.Layout.allCases {
                let f = try Folder(), record = try Self.record(in: phase)
                try record.encoded.write(to: f.url); XCTAssertEqual(chmod(f.url.path, 0o600), 0)
                let allowed: Bool = switch phase {
                case .staged, .closing, .stopping, .goingBack: [.old, .oldOnly].contains(layout)
                case .done: [.new, .newOnly].contains(layout)
                case .swapping, .checking, .saved, .starting: false
                }
                if allowed {
                    try f.journal.remove(record, layout: { layout })
                    XCTAssertNil(try f.journal.read())
                } else {
                    XCTAssertThrowsError(try f.journal.remove(record, layout: { layout })) {
                        XCTAssertEqual($0 as? PreparationStoreError, .invalidTransition)
                    }
                    XCTAssertEqual(try f.journal.read(), record)
                }
            }
        }
    }

    func testTheDiskIsCheckedAgainBeforeTheRecordIsDeleted() throws {
        let f = try Folder(), record = try Self.record(in: .goingBack)
        try record.encoded.write(to: f.url); XCTAssertEqual(chmod(f.url.path, 0o600), 0)
        var reads = 0
        XCTAssertThrowsError(try f.journal.remove(record, layout: { reads += 1; return reads == 1 ? .old : .new }))
        XCTAssertGreaterThan(reads, 1)
        XCTAssertEqual(try f.journal.read(), record)
    }

    func testAnUpdateCannotStartDuringAnUninstallOrAFirstRegistration() throws {
        for name in [UninstallDrainRecord.Phase.admissionClosed.fileName, UpdateAdmissionFirstRegistrationIntent.fileName] {
            let f = try Folder()
            try Data("x".utf8).write(to: f.files.directory.appendingPathComponent(name))
            XCTAssertThrowsError(try f.journal.create(Self.record())) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
            XCTAssertNil(try f.journal.read())
        }
    }

    /// Each way to make the file unreadable, with the same name.
    private static let damage: [(String, @Sendable (URL) throws -> Void)] = [
        ("malformed", { try Data("x".utf8).write(to: $0); chmod($0.path, 0o600) }),
        ("empty", { try Data().write(to: $0); chmod($0.path, 0o600) }),
        ("too large", { try Data(repeating: 32, count: MachineUpdateRecord.maximumBytes + 1).write(to: $0); chmod($0.path, 0o600) }),
        ("mode", { try record().encoded.write(to: $0); chmod($0.path, 0o644) }),
        ("symbolic link", {
            let target = $0.deletingLastPathComponent().appendingPathComponent("target")
            try record().encoded.write(to: target); chmod(target.path, 0o600)
            guard symlink("target", $0.path) == 0 else { throw JournalLeaseError.system(errno) }
        }),
        ("hard link", {
            try record().encoded.write(to: $0); chmod($0.path, 0o600)
            guard link($0.path, $0.path + ".link") == 0 else { throw JournalLeaseError.system(errno) }
        }),
        ("folder", { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) })
    ]

    func testAnUnreadableFileIsRefusedAndStillCountsAsPresent() throws {
        for (name, damage) in Self.damage {
            let f = try Folder()
            try damage(f.url)
            XCTAssertThrowsError(try f.journal.read(), name)
            XCTAssertTrue(try f.directory.withDirectory { try MachineUpdateRecord.isPresent(parent: $0) }, name)
        }
        let f = try Folder(), record = try Self.record()
        try f.journal.create(record)
        // A file of another owner. The test user cannot create one, so the reader expects another owner.
        XCTAssertThrowsError(try ProtectedServiceConfiguration.readOptionalPrivate(anchor: f.directory.path,
            relativePath: MachineUpdateRecord.fileName, owner: getuid() + 1))
    }

    // MARK: The three blocks

    private func bound(registered: Bool = true) throws -> BoundAdmissionRegistrationFixture {
        try .init(machine: UpdateCandidateStorageFixture(enable: registered, admission: true), enable: registered)
    }
    private func file(_ f: BoundAdmissionRegistrationFixture) -> URL {
        URL(fileURLWithPath: f.machinePath + "/" + MachineUpdateRecord.fileName)
    }
    /// A good record, and one that no version can read.
    private static let contents: [Data] = [(try? record().encoded) ?? Data(), Data("x".utf8)]

    private func put(_ bytes: Data, _ url: URL) throws {
        XCTAssertFalse(bytes.isEmpty)
        try bytes.write(to: url); XCTAssertEqual(chmod(url.path, 0o600), 0)
    }

    func testTheStoreRefusesWritesOnlyWhileTheFileExists() throws {
        let f = try bound()
        let inventory = try XCTUnwrap(f.machine.store.inventory())
        for bytes in Self.contents {
            try put(bytes, file(f))
            XCTAssertThrowsError(try f.addAccount(Data(repeating: 91, count: 16))) {
                XCTAssertEqual($0 as? PreparationStoreError, .invalidTransition)
            }
            // The store stays usable, and reading still works.
            XCTAssertEqual(try f.machine.store.inventory(), inventory)
            XCTAssertThrowsError(try f.prepare()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: try f.path(.machine)))
            try FileManager.default.removeItem(at: file(f))
        }
        _ = try f.prepare()
        try f.addAccount(Data(repeating: 91, count: 16))
    }

    func testFirstRegistrationAndRepairDoNotRunDuringAnUpdate() throws {
        let f = try bound(registered: false)
        try put(Self.contents[0], file(f))
        let token = try f.activity().acquireFirstUpdateAdmissionProvisioning(), directory = try f.directory()
        let custody = try ProtectedSetupDirectory(anchor: f.root.path, relativePath: "machine", owner: getuid(), createIfMissing: false)
        defer { custody.close(); directory.close(); token.close() }
        func busy(_ body: () throws -> Void) {
            XCTAssertThrowsError(try body()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
        }
        busy { _ = try UpdateAdmissionFirstRegistration.prepareInLease(directory: directory, custody: custody, owner: getuid(),
            activity: token, store: f.machine.store, installedRelease: f.machine.release, policy: f.machine.policy, verifyCurrent: {}) }
        busy { _ = try UpdateAdmissionFirstRegistrationRecovery.recoverInLease(directory: directory, custody: custody, owner: getuid(),
            activity: token, store: f.machine.store, verifyHost: { _ in }) }
        // A lock file without a registration would allow a repair.
        try Data("x".utf8).write(to: URL(fileURLWithPath: f.path(.machine)))
        busy { _ = try UpdateAdmissionRepair.startInLease(directory: directory, custody: custody, owner: getuid(),
            activity: token, store: f.machine.store, verifyHost: { _ in }) }
        XCTAssertFalse(try UpdateAdmissionRepair.isAvailable(directory: directory, macID: f.machine.mac, owner: getuid(), openLease: {
            XCTFail("The open update must decide first"); throw JournalLeaseError.invalidated
        }))
    }

    func testARestartedServiceKeepsAdmissionClosedWhileTheFileExists() throws {
        let f = try bound()
        let registration = try f.prepare()
        func start() throws -> AuthorityUpdateAdmissionStartup {
            let store = f.machine.store
            return try XCTUnwrap(.capture(machine: store, macID: f.machine.mac,
                installationID: XCTUnwrap(store.inventory()).installationID, accountID: f.machine.account, activity: f.activity(),
                readCurrent: { [snapshot = try store.updateAdmissionState()] in snapshot }, openBarrier: { scope, identity in
                    try UpdateAdmissionBarrier(directory: f.directory(), owner: getuid(), expected: identity, scope: scope)
                }))
        }
        for bytes in Self.contents {
            try put(bytes, file(f))
            XCTAssertTrue(try f.machine.store.updateAdmissionState().blocksAdmission)
            XCTAssertThrowsError(try start().boundary.acquireAdmission()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
            // Work that is already open can still end.
            try f.activity().acquireShared().close()
            try FileManager.default.removeItem(at: file(f))
            XCTAssertFalse(try f.machine.store.updateAdmissionState().blocksAdmission)
            try start().boundary.acquireAdmission().close()
        }
        XCTAssertEqual(try f.machine.store.updateAdmissionRegistration(), registration)
    }

    private final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private var state: MachineUpdateAdmissionState
        init(_ state: MachineUpdateAdmissionState) { self.state = state }
        var value: MachineUpdateAdmissionState {
            get { lock.withLock { state } }
            set { lock.withLock { state = newValue } }
        }
    }

    /// The update runs in its own process, so it has its own barriers. A service must never keep the lock from it.
    func testARestartedServiceLeavesTheMachineLockToTheUpdate() throws {
        let f = try bound()
        let registration = try f.prepare(), store = f.machine.store
        func barrier(_ scope: UpdateAdmissionScope, _ identity: UpdateAdmissionLockIdentity) throws -> UpdateAdmissionBarrier {
            try UpdateAdmissionBarrier(directory: f.directory(), owner: getuid(), expected: identity, scope: scope)
        }
        try put(Self.contents[0], file(f))
        let current = try Current(store.updateAdmissionState())
        let service = try XCTUnwrap(AuthorityUpdateAdmissionStartup.capture(machine: store, macID: f.machine.mac,
            installationID: XCTUnwrap(store.inventory()).installationID, accountID: f.machine.account, activity: f.activity(),
            readCurrent: { current.value }, openBarrier: barrier))
        XCTAssertThrowsError(try service.boundary.acquireAdmission()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }

        let update = try UpdateActivationAdmission(activity: f.activity(), admission: barrier(.machine, registration.machine))
        let drain = try update.beginDrain()
        XCTAssertThrowsError(try service.boundary.acquireAdmission()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
        drain.close()

        // The next request works at once. No other service has to give a lock back first.
        try FileManager.default.removeItem(at: file(f))
        current.value = try store.updateAdmissionState()
        try service.boundary.acquireAdmission().close()
    }

    func testAServiceWithoutARegistrationDoesNotStartDuringAnUpdate() throws {
        let f = try bound(registered: false), store = f.machine.store
        let inventory = try XCTUnwrap(store.inventory())
        func capture() throws -> AuthorityUpdateAdmissionStartup? {
            let snapshot = try store.updateAdmissionState()
            return try .capture(machine: store, macID: f.machine.mac, installationID: inventory.installationID,
                accountID: f.machine.account, activity: f.activity(), readCurrent: { snapshot }, openBarrier: { _, _ in throw Fault.stopped })
        }
        XCTAssertNil(try capture())
        try put(Self.contents[1], file(f))
        XCTAssertThrowsError(try capture()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
    }

    func testAnUninstallDoesNotStartWhileTheFileExists() throws {
        let f = try UpdateAdmissionTestFixture(), url = f.activity.directory.appendingPathComponent(MachineUpdateRecord.fileName)
        let preview = UninstallPreview(macID: Data(repeating: 1, count: 16), installationID: Data(repeating: 2, count: 16),
            inventoryRevision: Data(repeating: 3, count: 16), releaseDigest: Data(repeating: 4, count: 32),
            bundlePath: MachineBootstrap.bundlePath, bundleIdentity: .init(testVolume: 1, fileID: 20),
            protectedRootPath: "/synthetic/remozio", applicationEntryIdentity: nil, accounts: [], dedicatedAccounts: [], recordedJobs: [])
        let peer = UninstallDrainCoordinator.Caller(peer: .init(processID: 456, userID: 501, auditSessionID: 9), incarnation: UUID(),
            consoleUID: 501, directoryID: UUID())
        var duringCapture: (() throws -> Void)?
        // Opened before the update, as the running Setup service does.
        let host = try UninstallDrainCoordinator.openOwned(anchor: f.activity.root.path, relativeDirectory: "Machine",
            expected: f.identity, capture: { try duringCapture?(); return preview })
        func refused(authorize: () throws -> Void, line: UInt = #line) {
            XCTAssertThrowsError(try host.beginOwned(observe: { peer }, authorize: authorize), line: line) {
                XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy, line: line)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.activity.directory.appendingPathComponent(
                UninstallDrainRecord.Phase.admissionClosed.fileName).path), line: line)
        }
        for bytes in Self.contents {
            try put(bytes, url)
            refused { XCTFail("The person must not authorize an uninstall that cannot start") }
            try FileManager.default.removeItem(at: url)
            // An update that starts between the first check and the record.
            duringCapture = { try self.put(bytes, url) }
            refused {}
            duringCapture = nil
            try FileManager.default.removeItem(at: url)
        }
        try f.open().acquireAdmission().close()
        let session = try host.beginOwned(observe: { peer }) {}
        try session.cancelOwned(observe: { peer })
        session.close()
    }

    func testUninstallStatusAsksToTryAgainInsteadOfReportingDamage() throws {
        let f = try bound()
        _ = try f.prepare()
        let inventory = try XCTUnwrap(f.machine.store.inventory()), placement = try f.directory()
        defer { placement.close() }
        try f.machine.store.close()
        func read() throws -> UpdateAdmissionRegistrationRecord? {
            let store = try PreparationIntentStore(lease: .init(anchor: f.root.path, relativeDirectory: "machine", owner: getuid(),
                fileAccess: .readOnlySnapshot), macID: f.machine.mac, maximumRecords: 64, initialize: false, opening: .retainedPolicyVerification)
            defer { try? store.close() }
            return try store.uninstallAdmissionRegistration(in: placement, installationID: inventory.installationID,
                releaseDigest: inventory.releaseDigest)
        }
        XCTAssertNotNil(try read())
        try put(Self.contents[1], file(f))
        XCTAssertThrowsError(try read()) { XCTAssertEqual(UninstallDrainStatus.readFailure($0), .retry) }
        XCTAssertThrowsError(try UninstallLegacyActivity(activity: f.activity(), directory: placement, verifyStore: {})) {
            XCTAssertEqual(UninstallDrainStatus.readFailure($0), .retry)
        }
    }

    func testTheFinalRemovalDeletesTheFileWithItsFolder() throws {
        for (name, damage) in Self.damage {
            let f = try Folder()
            try damage(f.url)
            try f.directory.withDirectory { parent in
                try UninstallRecoveryFiles.emptyTree(parent, volume: UpdateAdmissionLockIdentity.read(from: parent).volumeUUID,
                    deadline: .now + .seconds(10), verify: {})
            }
            XCTAssertEqual(try f.names(), [], name)
        }
    }
}
