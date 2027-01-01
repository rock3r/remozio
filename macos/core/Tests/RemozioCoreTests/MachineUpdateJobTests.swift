import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class MachineUpdateJobTests: XCTestCase {
    private enum Fault: Error { case stopped, wrongSignature }
    private typealias Stage = MachineUpdateJobFiles.Stage
    private typealias Removal = MachineUpdateJobFiles.Removal

    /// Real folders with a job that exists only in memory.
    private final class Fixture {
        let root: URL
        let parent: ProtectedSetupDirectory, jobs: ProtectedSetupDirectory, machine: ReleaseDestinationLease
        var loaded = MachineUpdateJob.Observation.absent
        var bootouts = 0, unloads = true, loads = true
        let code = Data("installed setup code".utf8)

        init() throws {
            guard let path = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw JournalLeaseError.system(errno) }
            defer { free(path) }
            root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent("remozio-update-job-" + UUID().uuidString)
            for (name, mode) in [("", 0o755), ("Support", 0o755), ("Jobs", 0o755), ("Machine", 0o700),
                                 ("Applications/Remozio.app/" + (AdministrativeSetupConfiguration.executablePath as NSString).deletingLastPathComponent, 0o755)] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: mode])
            }
            let executable = root.appendingPathComponent("Applications/Remozio.app/" + AdministrativeSetupConfiguration.executablePath)
            try code.write(to: executable); XCTAssertEqual(chmod(executable.path, 0o755), 0)
            parent = try .init(anchor: root.path, relativePath: "Support", owner: getuid(), visibility: .sharedMetadata, createIfMissing: false)
            jobs = try .init(anchor: root.path, relativePath: "Jobs", owner: getuid(), visibility: .sharedMetadata, createIfMissing: false)
            machine = try .init(anchor: root.path, relativeDirectory: "Machine", owner: getuid())
        }
        deinit { parent.close(); jobs.close(); machine.close(); try? FileManager.default.removeItem(at: root) }

        var folder: URL { root.appendingPathComponent("Support/" + MachineUpdateOwnerCopy.folderName) }
        var copy: URL { folder.appendingPathComponent(MachineUpdateOwnerCopy.fileName) }
        var job: URL { root.appendingPathComponent("Jobs/" + MachineUpdateJob.fileName) }
        var record: URL { root.appendingPathComponent("Machine/" + MachineUpdateRecord.fileName) }
        func exists(_ url: URL) -> Bool { var info = stat(); return lstat(url.path, &info) == 0 }
        /// Copy, job file, record, job.
        var left: [Bool] { [exists(copy), exists(job), exists(record), loaded != .absent] }
        var isEmpty: Bool { !exists(folder) && !exists(job) && loaded == .absent }

        func files() -> MachineUpdateJobFiles {
            .init(parent: parent, jobs: jobs, machine: machine, owner: getuid(), observe: { [unowned self] in loaded },
                bootstrap: { [unowned self] in if loads { loaded = .matching } },
                bootout: { [unowned self] in bootouts += 1; if unloads { loaded = .absent } }, pause: {})
        }
        func check(_ path: String) throws {
            guard try Data(contentsOf: URL(fileURLWithPath: path)) == code else { throw Fault.wrongSignature }
        }
        func start(createRecord: (() throws -> Void)? = nil, didReach: (Stage) throws -> Void = { _ in }) throws {
            try files().start(installCopy: { requireUnused in
                let directory = try ProtectedSetupDirectory(anchor: parent.path, relativePath: MachineUpdateOwnerCopy.folderName, owner: getuid())
                defer { directory.close() }
                let source = try ReleaseDestinationLease(anchor: root.path, relativeDirectory: "Applications", owner: getuid())
                defer { source.close() }
                try MachineUpdateOwnerCopy(directory: directory, owner: getuid(), checkSignature: check)
                    .install(from: source, bundleName: "Remozio.app", requireUnused: requireUnused)
            }, checkSignature: { [unowned self] in try check($0) }, createRecord: createRecord ?? writeRecord, didReach: didReach)
        }
        func writeRecord() throws { try put(Data("record".utf8), record, 0o600) }
        func put(_ data: Data, _ url: URL, _ mode: mode_t) throws {
            try data.write(to: url)
            guard chmod(url.path, mode) == 0 else { throw JournalLeaseError.system(errno) }
        }
        /// An ended update: the job removed its record and ended, and launchd still holds the job.
        func ended() throws { try start(); try FileManager.default.removeItem(at: record) }
    }

    // MARK: Job

    func testTheJobFileIsExactAndCannotLoopFast() throws {
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: MachineUpdateJob.bytes, format: nil) as? [String: Any])
        let expected: [String: Any] = [
            "Label": "dev.sebastiano.remozio.macos.update",
            "Program": "/Library/Application Support/RemozioUpdate/RemozioSetup",
            "ProgramArguments": ["/Library/Application Support/RemozioUpdate/RemozioSetup", "--continue-update"],
            "UserName": "root", "GroupName": "wheel", "RunAtLoad": true, "KeepAlive": ["SuccessfulExit": false], "ThrottleInterval": 60
        ]
        XCTAssertEqual(plist as NSDictionary, expected as NSDictionary)
        XCTAssertEqual(MachineUpdateJob.path, "/Library/LaunchDaemons/dev.sebastiano.remozio.macos.update.plist")
        // A cleanup by a later release needs the same bytes.
        XCTAssertEqual(MachineUpdateActivationRecord.digest(MachineUpdateJob.bytes).map { String(format: "%02x", $0) }.joined(),
            "94df2a613935be63b14a35391531629a08a724b4bfc2792c614c504e84574a92")
        XCTAssertNotEqual(MachineUpdateJob.label, AdministrativeSetupConfiguration.serviceName)
    }

    /// The format that launchctl printed for other system jobs without Mach services.
    private let printed = """
        system/dev.sebastiano.remozio.macos.update = {
        \tactive count = 0
        \tpath = /Library/LaunchDaemons/dev.sebastiano.remozio.macos.update.plist
        \ttype = LaunchDaemon
        \tstate = not running

        \tprogram = /Library/Application Support/RemozioUpdate/RemozioSetup
        \targuments = {
        \t\t/Library/Application Support/RemozioUpdate/RemozioSetup
        \t\t--continue-update
        \t}

        \tdomain = system
        \tusername = root
        \tgroup = wheel
        \tminimum runtime = 60
        \truns = 1
        \tlast exit code = 0

        \tsemaphores = {
        \t\tsuccessful exit => 0
        \t}

        \tproperties = runatload
        }

        """
    private func classify(_ text: String, code: Int32 = 0, error: String = "") throws -> MachineUpdateJob.Observation {
        try MachineUpdateJob.classify(.init(exitCode: code, output: Data(text.utf8), errorOutput: Data(error.utf8)))
    }

    func testOnlyTheExactLoadedJobMatches() throws {
        XCTAssertEqual(try classify(printed), .matching)
        XCTAssertEqual(try classify("", code: 113, error: "Bad request.\nCould not find service \"\(MachineUpdateJob.label)\" in domain for system\n"), .absent)
        for (old, new) in [("\tpath = /Library/LaunchDaemons", "\tpath = /private/tmp"), ("\tprogram = /Library", "\tprogram = /private"),
                           ("\t\t--continue-update", "\t\t--other"), ("username = root", "username = nobody"), ("group = wheel", "group = staff"),
                           ("type = LaunchDaemon", "type = LaunchAgent"), ("properties = runatload", "properties = keepalive | runatload"),
                           ("properties = runatload", "properties = inferred program")] {
            let changed = printed.replacingOccurrences(of: old, with: new)
            XCTAssertNotEqual(changed, printed)
            XCTAssertEqual(try classify(changed), .conflicting, new)
        }
        XCTAssertThrowsError(try classify(printed, code: 1))
        XCTAssertThrowsError(try classify(printed, error: "x"))
        XCTAssertThrowsError(try classify("", code: 113, error: "other"))
    }

    func testEachCallerMustSayWhetherAJobHasMachServices() throws {
        let target = "system/" + MachineUpdateJob.label
        let endpoint = "\tendpoints = {\n\t\t\"x\" = {\n\t\t\tmanaged = 1\n\t\t\treset = 0\n\t\t\thide = 0\n\t\t}\n\t}\n}\n"
        let withService = String(printed.dropLast(2)) + endpoint, withEmpty = String(printed.dropLast(2)) + "\tendpoints = {\n\t}\n}\n"
        // The existing jobs use the default, and it still refuses a job without the block.
        XCTAssertThrowsError(try LaunchdJobObservation.decode(Data(printed.utf8), target: target))
        XCTAssertEqual(try LaunchdJobObservation.decode(Data(withService.utf8), target: target).endpoints, ["x"])
        XCTAssertEqual(try LaunchdJobObservation.decode(Data(printed.utf8), target: target, hasMachServices: false).endpoints, [])
        for other in [withService, withEmpty] { XCTAssertThrowsError(try classify(other)) }
    }

    // MARK: Start

    func testEachStopOfTheStartLeavesWhatTheTableSaysAndCanBeCleaned() throws {
        let expected: [Stage: [Bool]] = [.copied: [true, false, false, false], .described: [true, true, false, false],
                                         .recorded: [true, true, true, false], .registered: [true, true, true, true]]
        for stop in Stage.allCases {
            let f = try Fixture()
            XCTAssertThrowsError(try f.start(didReach: { if $0 == stop { throw Fault.stopped } })) { XCTAssertEqual($0 as? Fault, .stopped) }
            XCTAssertEqual(f.left, expected[stop], "\(stop)")
            if f.exists(f.record) {
                // Nothing is removed while the update is open.
                XCTAssertThrowsError(try f.files().clean()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
                XCTAssertThrowsError(try f.files().inspect())
                XCTAssertThrowsError(try f.start()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
                XCTAssertEqual(f.left, expected[stop], "\(stop)")
                try FileManager.default.removeItem(at: f.record)
            } else {
                // A new start replaces the leftovers.
                try f.start()
                XCTAssertEqual(f.left, [true, true, true, true])
                try FileManager.default.removeItem(at: f.record)
            }
            XCTAssertTrue(try f.files().inspect())
            try f.files().clean()
            XCTAssertTrue(f.isEmpty, "\(stop)")
            XCTAssertFalse(try f.files().inspect())
        }
    }

    func testTheRecordComesAfterTheCheckedCopyAndTheJobFile() throws {
        let f = try Fixture()
        try f.start(createRecord: {
            XCTAssertEqual(f.left, [true, true, false, false])
            XCTAssertEqual(try Data(contentsOf: f.job), MachineUpdateJob.bytes)
            try f.writeRecord()
        })
        var info = stat()
        XCTAssertEqual(lstat(f.job.path, &info), 0); XCTAssertEqual(info.st_mode, S_IFREG | 0o644)
    }

    func testAStartWithoutARecordOrWithChangedCodeLoadsNoJob() throws {
        let none = try Fixture()
        XCTAssertThrowsError(try none.start(createRecord: {})) { XCTAssertEqual($0 as? PreparationStoreError, .invalidTransition) }
        XCTAssertEqual(none.loaded, .absent)
        let changed = try Fixture()
        XCTAssertThrowsError(try changed.start(createRecord: {
            try changed.writeRecord()
            try FileManager.default.removeItem(at: changed.copy)
            try changed.put(Data("other".utf8), changed.copy, 0o500)
        })) { XCTAssertEqual($0 as? Fault, .wrongSignature) }
        XCTAssertEqual(changed.loaded, .absent)
        let refused = try Fixture()
        refused.loads = false
        XCTAssertThrowsError(try refused.start())
        XCTAssertEqual(refused.left, [true, true, true, false], "The next restart loads the job")
    }

    func testAnUpdateDoesNotStartDuringAnUninstall() throws {
        let f = try Fixture()
        try f.put(Data("x".utf8), f.root.appendingPathComponent("Machine/" + UninstallDrainRecord.Phase.admissionClosed.fileName), 0o600)
        XCTAssertThrowsError(try f.start()) { XCTAssertEqual($0 as? UpdateAdmissionBarrierError, .busy) }
        XCTAssertTrue(f.isEmpty)
    }

    // MARK: Cleanup

    func testEachStopOfTheCleanupCanContinue() throws {
        let expected: [Removal: [Bool]] = [.unloaded: [true, true, false, false], .settled: [true, true, false, false],
                                           .fileRemoved: [true, false, false, false], .copyRemoved: [false, false, false, false]]
        for stop in Removal.allCases {
            let f = try Fixture()
            try f.ended()
            XCTAssertThrowsError(try f.files().clean(didReach: { if $0 == stop { throw Fault.stopped } })) { XCTAssertEqual($0 as? Fault, .stopped) }
            XCTAssertEqual(f.left, expected[stop], "\(stop)")
            XCTAssertTrue(f.exists(f.folder))
            XCTAssertTrue(try f.files().haveFiles())
            // macOS loads the job again at boot while its file exists.
            if f.exists(f.job) { f.loaded = .matching }
            try f.files().clean()
            XCTAssertTrue(f.isEmpty, "\(stop)")
        }
    }

    func testTheStoreIsSettledWhileTheJobFileStillShowsTheWork() throws {
        let f = try Fixture()
        try f.ended()
        XCTAssertThrowsError(try f.files().clean(settle: {
            XCTAssertEqual(f.left, [true, true, false, false])
            throw Fault.stopped
        }))
        XCTAssertTrue(f.exists(f.job))
        var settled = 0
        try f.files().clean(settle: { settled += 1 })
        try f.files().clean(settle: { settled += 1 })
        XCTAssertEqual(settled, 1, "Without leftovers the cleanup does nothing")
        XCTAssertEqual(f.bootouts, 1)
    }

    func testFilesStayWhileTheJobIsLoaded() throws {
        let f = try Fixture()
        try f.ended()
        f.unloads = false
        XCTAssertThrowsError(try f.files().clean()) { XCTAssertEqual($0 as? JournalLeaseError, .busy) }
        XCTAssertEqual(f.bootouts, 1)
        XCTAssertEqual(f.left, [true, true, false, true])
    }

    func testAnUnfinishedCopyOfAnOlderReleaseIsRemoved() throws {
        let f = try Fixture()
        try f.ended()
        try FileManager.default.removeItem(at: f.copy)
        try f.put(Data("older code".utf8), f.copy, 0o500)
        try f.put(Data("part".utf8), f.folder.appendingPathComponent(MachineUpdateOwnerCopy.stagingName), 0o600)
        try f.files().clean()
        XCTAssertTrue(f.isEmpty)
    }

    func testAnythingUnknownStopsTheCleanupBeforeItChangesSomething() throws {
        let changes: [(String, (Fixture) throws -> Void)] = [
            ("another loaded job", { $0.loaded = .conflicting }),
            ("other bytes", { try $0.put(Data("other".utf8), $0.job, 0o644) }),
            ("mode of the job file", { XCTAssertEqual(chmod($0.job.path, 0o666), 0) }),
            ("link as job file", { f in
                try FileManager.default.moveItem(at: f.job, to: f.root.appendingPathComponent("moved"))
                try FileManager.default.createSymbolicLink(at: f.job, withDestinationURL: f.root.appendingPathComponent("moved"))
            }),
            ("unknown file", { try $0.put(Data(), $0.folder.appendingPathComponent("other"), 0o600) }),
            ("mode of the copy", { XCTAssertEqual(chmod($0.copy.path, 0o755), 0) }),
            ("mode of the folder", { XCTAssertEqual(chmod($0.folder.path, 0o755), 0) }),
            ("second name of the copy", { try FileManager.default.linkItem(at: $0.copy, to: $0.root.appendingPathComponent("second")) }),
            ("link as copy", { f in
                try FileManager.default.moveItem(at: f.copy, to: f.root.appendingPathComponent("moved"))
                try FileManager.default.createSymbolicLink(at: f.copy, withDestinationURL: f.root.appendingPathComponent("moved"))
            }),
            ("link as folder", { f in
                try FileManager.default.moveItem(at: f.folder, to: f.root.appendingPathComponent("moved"))
                try FileManager.default.createSymbolicLink(at: f.folder, withDestinationURL: f.root.appendingPathComponent("moved"))
            })
        ]
        for (name, change) in changes {
            let f = try Fixture()
            try f.ended()
            try change(f)
            let before = f.left
            XCTAssertThrowsError(try f.files().inspect(), name)
            XCTAssertThrowsError(try f.files().clean(), name)
            XCTAssertEqual(f.left, before, name); XCTAssertEqual(f.bootouts, 0, name)
        }
        let f = try Fixture()
        try f.ended()
        let other = MachineUpdateJobFiles(parent: f.parent, jobs: f.jobs, machine: f.machine, owner: getuid() + 1, observe: { .absent },
            bootstrap: {}, bootout: {})
        XCTAssertThrowsError(try other.clean())
        XCTAssertTrue(f.exists(f.copy)); XCTAssertTrue(f.exists(f.job))
    }

    func testTheRecoveryPackageRefusesWhileAFolderIsLeft() throws {
        let f = try Fixture()
        try f.parent.withSharedDirectory { try UninstallPackageRecovery.requireFoldersAbsent($0) }
        for name in ["Remozio", MachineUpdateOwnerCopy.folderName] {
            let url = f.root.appendingPathComponent("Support/" + name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            XCTAssertThrowsError(try f.parent.withSharedDirectory { try UninstallPackageRecovery.requireFoldersAbsent($0) }, name)
            try FileManager.default.removeItem(at: url)
        }
    }
}
