import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class MachineUpdateOwnerCopyTests: XCTestCase {
    private enum Fault: Error { case stopped, inUse, wrongSignature }

    private final class Fixture {
        static let bundleName = "Remozio.app"
        let root: URL, code: URL, folder: URL
        let directory: ProtectedSetupDirectory
        let contents = Data("installed setup code".utf8)
        var checked: [String] = []
        init() throws {
            guard let path = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw JournalLeaseError.system(errno) }
            defer { free(path) }
            root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent("remozio-update-copy-" + UUID().uuidString)
            code = root.appendingPathComponent("Applications/\(Self.bundleName)/\(AdministrativeSetupConfiguration.executablePath)")
            folder = root.appendingPathComponent("RemozioUpdate")
            try FileManager.default.createDirectory(at: code.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755])
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try contents.write(to: code)
            guard chmod(code.path, 0o755) == 0 else { throw JournalLeaseError.system(errno) }
            directory = try .init(anchor: root.path, relativePath: "RemozioUpdate", owner: getuid(), createIfMissing: false)
        }
        var final: URL { folder.appendingPathComponent(MachineUpdateOwnerCopy.fileName) }
        var staging: URL { folder.appendingPathComponent(MachineUpdateOwnerCopy.stagingName) }
        func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
        /// Accepts the installed code only, as the signature requirement does.
        func copy(owner: uid_t = getuid(), check: ((String) throws -> Void)? = nil) -> MachineUpdateOwnerCopy {
            .init(directory: directory, owner: owner, checkSignature: check ?? { [unowned self] path in
                checked.append(URL(fileURLWithPath: path).lastPathComponent)
                guard try Data(contentsOf: URL(fileURLWithPath: path)) == contents else { throw Fault.wrongSignature }
            })
        }
        func install(_ copy: MachineUpdateOwnerCopy? = nil, requireUnused: () throws -> Void = {},
                     didReach: (MachineUpdateOwnerCopy.Stage) throws -> Void = { _ in }) throws {
            let source = try ReleaseDestinationLease(anchor: root.path, relativeDirectory: "Applications", owner: getuid())
            defer { source.close() }
            try (copy ?? self.copy()).install(from: source, bundleName: Self.bundleName, requireUnused: requireUnused, didReach: didReach)
        }
        func write(_ data: Data, to url: URL, mode: mode_t) throws {
            try data.write(to: url)
            guard chmod(url.path, mode) == 0 else { throw JournalLeaseError.system(errno) }
        }
        deinit { directory.close(); try? FileManager.default.removeItem(at: root) }
    }

    func testTheCopyIsCheckedBeforeItGetsItsNameAndOnlyItsOwnerCanRunIt() throws {
        let f = try Fixture()
        try f.install()
        XCTAssertEqual(f.checked, [MachineUpdateOwnerCopy.stagingName, MachineUpdateOwnerCopy.stagingName, MachineUpdateOwnerCopy.fileName])
        XCTAssertEqual(try f.names(), [MachineUpdateOwnerCopy.fileName])
        XCTAssertEqual(try Data(contentsOf: f.final), f.contents)
        var info = stat()
        XCTAssertEqual(lstat(f.final.path, &info), 0)
        XCTAssertEqual(info.st_mode, S_IFREG | 0o500)
        XCTAssertEqual(f.copy().path, f.final.path)
        // A change of the installed app does not change the copy.
        try FileManager.default.removeItem(at: f.code)
        try f.copy().requireCurrent()
    }

    func testAnInstallCanStopAtEachStageAndStartAgain() throws {
        for stop in MachineUpdateOwnerCopy.Stage.allCases {
            let f = try Fixture()
            XCTAssertThrowsError(try f.install(didReach: { if $0 == stop { throw Fault.stopped } })) {
                XCTAssertEqual($0 as? Fault, .stopped)
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: f.final.path), stop == .published, "\(stop)")
            try f.install()
            XCTAssertEqual(try f.names(), [MachineUpdateOwnerCopy.fileName], "\(stop)")
            XCTAssertEqual(try Data(contentsOf: f.final), f.contents)
        }
    }

    func testACopyWithAWrongSignatureNeverGetsItsName() throws {
        let f = try Fixture()
        XCTAssertThrowsError(try f.install(f.copy(check: { _ in throw Fault.wrongSignature }))) {
            XCTAssertEqual($0 as? Fault, .wrongSignature)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.final.path))
        var info = stat()
        XCTAssertEqual(lstat(f.staging.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o111, 0, "An unchecked copy cannot run")
    }

    func testACopyThatIsReplacedDuringTheCheckIsRefused() throws {
        let f = try Fixture()
        XCTAssertThrowsError(try f.install(f.copy(check: { path in
            try FileManager.default.removeItem(atPath: path)
            try f.write(f.contents, to: URL(fileURLWithPath: path), mode: 0o600)
        }))) { XCTAssertEqual($0 as? JournalLeaseError, .unsafeMetadata, "The checked file has no name") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.final.path))
    }

    func testAStagedFileThatIsReplacedAfterTheCheckIsRefused() throws {
        let f = try Fixture()
        XCTAssertThrowsError(try f.install(didReach: { stage in
            guard stage == .checked else { return }
            try FileManager.default.removeItem(at: f.staging)
            try f.write(f.contents, to: f.staging, mode: 0o500)
        })) { XCTAssertEqual($0 as? JournalLeaseError, .identityChanged) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.final.path))
    }

    func testAChangedCopyIsRefusedBeforeEachUse() throws {
        let changes: [(String, (Fixture) throws -> Void)] = [
            ("other code", { f in
                try FileManager.default.removeItem(at: f.final)
                try f.write(Data("other".utf8), to: f.final, mode: 0o500)
            }),
            ("others can run it", { f in XCTAssertEqual(chmod(f.final.path, 0o755), 0) }),
            ("writable", { f in XCTAssertEqual(chmod(f.final.path, 0o700), 0) }),
            ("second name", { f in try FileManager.default.linkItem(at: f.final, to: f.root.appendingPathComponent("second")) }),
            ("symbolic link", { f in
                let other = f.root.appendingPathComponent("moved")
                try FileManager.default.moveItem(at: f.final, to: other)
                try FileManager.default.createSymbolicLink(at: f.final, withDestinationURL: other)
            }),
            ("missing", { f in try FileManager.default.removeItem(at: f.final) })
        ]
        for (name, change) in changes {
            let f = try Fixture()
            try f.install()
            try change(f)
            XCTAssertThrowsError(try f.copy().requireCurrent(), name)
        }
    }

    func testAnotherOwnerIsRefused() throws {
        let f = try Fixture()
        try f.install()
        XCTAssertThrowsError(try f.copy(owner: getuid() + 1).requireCurrent()) { XCTAssertEqual($0 as? JournalLeaseError, .unsafeMetadata) }
        XCTAssertThrowsError(try f.install(f.copy(owner: getuid() + 1))) { XCTAssertEqual($0 as? JournalLeaseError, .unsafeMetadata) }
    }

    func testUnsafeInstalledCodeIsNotCopied() throws {
        let changes: [(String, (Fixture) throws -> Void)] = [
            ("symbolic link", { f in
                let other = f.root.appendingPathComponent("other")
                try FileManager.default.moveItem(at: f.code, to: other)
                try FileManager.default.createSymbolicLink(at: f.code, withDestinationURL: other)
            }),
            ("linked folder", { f in
                let folder = f.code.deletingLastPathComponent(), other = f.root.appendingPathComponent("other")
                try FileManager.default.moveItem(at: folder, to: other)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
            }),
            ("second name", { f in try FileManager.default.linkItem(at: f.code, to: f.root.appendingPathComponent("second")) }),
            ("writable for others", { f in XCTAssertEqual(chmod(f.code.path, 0o777), 0) }),
            ("writable folder", { f in XCTAssertEqual(chmod(f.code.deletingLastPathComponent().path, 0o777), 0) }),
            ("empty", { f in try Data().write(to: f.code) })
        ]
        for (name, change) in changes {
            let f = try Fixture()
            try change(f)
            XCTAssertThrowsError(try f.install(), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.final.path), name)
        }
    }

    func testACopyInUseIsNeitherReplacedNorRemoved() throws {
        let f = try Fixture()
        try f.install()
        XCTAssertThrowsError(try f.install(requireUnused: { throw Fault.inUse })) { XCTAssertEqual($0 as? Fault, .inUse) }
        XCTAssertThrowsError(try f.copy().remove(requireUnused: { throw Fault.inUse })) { XCTAssertEqual($0 as? Fault, .inUse) }
        try f.copy().requireCurrent()
    }

    func testAnUpdateThatStartsDuringTheCopyStopsThePublication() throws {
        let f = try Fixture()
        var updating = false
        XCTAssertThrowsError(try f.install(requireUnused: { if updating { throw Fault.inUse } },
            didReach: { if $0 == .checked { updating = true } })) { XCTAssertEqual($0 as? Fault, .inUse) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.final.path))
    }

    func testRemoveDeletesTheCopyAndAnUnfinishedCopyAndCanRunAgain() throws {
        let f = try Fixture()
        try f.install()
        try f.write(Data("part".utf8), to: f.staging, mode: 0o600)
        try f.copy().remove(requireUnused: {})
        XCTAssertEqual(try f.names(), [])
        try f.copy().remove(requireUnused: {})
    }

    func testRemoveRefusesAFolderWithTheNameOfTheCopy() throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(at: f.final, withIntermediateDirectories: false)
        XCTAssertThrowsError(try f.copy().remove(requireUnused: {})) { XCTAssertEqual($0 as? JournalLeaseError, .unsafeMetadata) }
        XCTAssertEqual(try f.names(), [MachineUpdateOwnerCopy.fileName])
    }

    /// `/bin/ls` is signed by Apple, so it can prove that the real check accepts only the code that the requirement names.
    func testTheSignatureCheckAcceptsOnlyTheNamedCode() throws {
        try StaticCodeValidation.validate(path: "/bin/ls", requirement: "identifier \"com.apple.ls\" and anchor apple")
        XCTAssertThrowsError(try StaticCodeValidation.validate(path: "/bin/ls", requirement: "identifier \"com.apple.cat\" and anchor apple"))
        let f = try Fixture()
        XCTAssertThrowsError(try StaticCodeValidation.validate(path: f.code.path, requirement: "anchor apple"))
    }
}
