import Darwin
import Foundation
import Security

/// The code that will run an in-place update. The update exchanges the whole app, so its code must be outside the app.
/// Root copies the setup executable from the installed app into a private folder and checks the signature of the copy.
/// `MachineUpdateJob` runs it. Nothing in production makes this copy yet.
struct MachineUpdateOwnerCopy {
    enum Stage: CaseIterable { case cleared, copied, checked, published }

    static let folderName = "RemozioUpdate"
    static let folderPath = "/Library/Application Support/" + folderName
    static let fileName = "RemozioSetup"
    static let stagingName = "RemozioSetup.new"
    static let maximumBytes: off_t = 512 * 1024 * 1024

    let directory: ProtectedSetupDirectory
    let owner: uid_t
    /// Receives the path of a copy. It must accept only the setup executable of the installed release.
    let checkSignature: (String) throws -> Void

    var path: String { directory.path + "/" + Self.fileName }

    /// Copies from the installed app at its fixed path. `requireUnused` must prove that no job can run an older copy.
    static func install(configuration: AdministrativeSetupConfiguration, requireUnused: () throws -> Void) throws {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        let bundle = URL(fileURLWithPath: MachineBootstrap.bundlePath)
        let app = configuration.codePolicy.entries.first { $0.role == .app }!
        let source = try ReleaseDestinationLease.acquire(path: bundle.deletingLastPathComponent().path)
        defer { source.close() }
        _ = try source.inspectInstalledApplication(name: bundle.lastPathComponent)
        try configuration.validate(release: SignedReleaseInspection.inspect(bundle, teamID: app.teamID, appIdentifier: app.identifier))
        let requirement = try configuration.setupCodeRequirement()
        let directory = try ProtectedSetupDirectory.createOrOpen(path: folderPath)
        defer { directory.close() }
        try Self(directory: directory, owner: 0, checkSignature: { try StaticCodeValidation.validate(path: $0, requirement: requirement) })
            .install(from: source, bundleName: bundle.lastPathComponent, requireUnused: {
                let machine = try ReleaseDestinationLease.acquire(path: configuration.machineDirectory)
                defer { machine.close() }
                try machine.withDirectory { try MachineUpdateRecord.requireAbsent(parent: $0) }
                try requireUnused()
            })
    }

    /// Replaces what an earlier attempt left. The copy gets its final name and can run only after the signature check.
    func install(from source: ReleaseDestinationLease, bundleName: String, requireUnused: () throws -> Void,
                 didReach: (Stage) throws -> Void = { _ in }) throws {
        try remove(requireUnused: requireUnused)
        try didReach(.cleared)
        try directory.withPrivateDirectory { parent in
            let staged = openat(parent, Self.stagingName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard staged >= 0 else { throw JournalLeaseError.system(errno) }
            defer { _ = Darwin.close(staged) }
            guard let acl = acl_init(0) else { throw JournalLeaseError.system(errno) }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            guard acl_set_fd(staged, acl) == 0, fchmod(staged, 0o600) == 0 else { throw JournalLeaseError.system(errno) }
            try Self.withExecutable(in: source, bundleName: bundleName, owner: owner) { original in
                let before = try File(original)
                guard before.size > 0, before.size <= Self.maximumBytes else { throw JournalLeaseError.unsafeMetadata }
                guard fcopyfile(original, staged, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, fsync(staged) == 0 else {
                    throw JournalLeaseError.system(errno)
                }
                guard try File(original) == before, try File(staged).size == before.size else { throw JournalLeaseError.identityChanged }
            }
            try didReach(.copied)
            try check(Self.stagingName, parent: parent, mode: 0o600, held: staged)
            try didReach(.checked)
            guard fchmod(staged, 0o500) == 0, fsync(staged) == 0 else { throw JournalLeaseError.system(errno) }
            try requireUnused()
            try check(Self.stagingName, parent: parent, mode: 0o500, held: staged)
            guard renameatx_np(parent, Self.stagingName, parent, Self.fileName, UInt32(RENAME_EXCL)) == 0,
                  fsync(parent) == 0 else { throw JournalLeaseError.system(errno) }
        }
        try didReach(.published)
        try requireCurrent()
    }

    /// Call this directly before each use of the copy.
    func requireCurrent() throws {
        try directory.withPrivateDirectory { try check(Self.fileName, parent: $0, mode: 0o500) }
    }

    /// Deletes the copy and an unfinished copy. It leaves the folder.
    func remove(requireUnused: () throws -> Void) throws {
        try requireUnused()
        try directory.withPrivateDirectory { parent in
            for name in [Self.stagingName, Self.fileName] {
                guard let object = try UninstallRecoveryFiles.named(parent, name) else { continue }
                guard object.kind == S_IFREG else { throw JournalLeaseError.unsafeMetadata }
                try UninstallRecoveryFiles.remove(parent, name, expected: object, verify: requireUnused)
            }
        }
    }

    /// Checks that `remove` can delete everything in the folder. It does not check the signature, because a finished
    /// update leaves the code of the older release here.
    func requireRemovable() throws {
        try directory.withPrivateDirectory { parent in
            for name in try UninstallFinalizerJobAbsence.readDirectory(parent) {
                let modes: Set<mode_t>
                switch name {
                case Self.fileName: modes = [0o500]
                case Self.stagingName: modes = [0o600, 0o500]
                default: throw JournalLeaseError.unsafeMetadata
                }
                let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw JournalLeaseError.system(errno) }
                defer { _ = Darwin.close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw JournalLeaseError.system(errno) }
                try ProtectedStorageMetadata.validate(fd, info, directory: false, privateObject: false, owner: owner, ancestorOwner: owner)
                guard modes.contains(info.st_mode & 0o7777) else { throw JournalLeaseError.unsafeMetadata }
            }
        }
    }

    /// The signature check reads the file by path. So the name must lead to the same unchanged file before and after it.
    private func check(_ name: String, parent: Int32, mode: mode_t, held: Int32? = nil) throws {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw JournalLeaseError.system(errno) }
        defer { _ = Darwin.close(fd) }
        func current() throws -> File {
            var info = stat(), named = stat()
            guard fstat(fd, &info) == 0, fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw JournalLeaseError.system(errno)
            }
            try ProtectedStorageMetadata.validate(fd, info, directory: false, privateObject: false, owner: owner, ancestorOwner: owner)
            guard info.st_mode & 0o7777 == mode else { throw JournalLeaseError.unsafeMetadata }
            guard File(info) == File(named) else { throw JournalLeaseError.identityChanged }
            return File(info)
        }
        let before = try current()
        if let held { guard try File(held) == before else { throw JournalLeaseError.identityChanged } }
        try checkSignature(directory.path + "/" + name)
        guard try current() == before else { throw JournalLeaseError.identityChanged }
    }

    /// Follows no symbolic link between the app folder and the executable.
    private static func withExecutable(in source: ReleaseDestinationLease, bundleName: String, owner: uid_t,
                                       _ body: (Int32) throws -> Void) throws {
        let parts = [bundleName] + AdministrativeSetupConfiguration.executablePath.split(separator: "/").map(String.init)
        try source.withDirectory { root in
            var opened: [Int32] = []
            defer { for fd in opened.reversed() { _ = Darwin.close(fd) } }
            for (index, part) in parts.enumerated() {
                let isDirectory = index < parts.count - 1
                let fd = openat(opened.last ?? root, part,
                    O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (isDirectory ? O_DIRECTORY : 0))
                guard fd >= 0 else { throw JournalLeaseError.system(errno) }
                opened.append(fd)
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw JournalLeaseError.system(errno) }
                try ProtectedStorageMetadata.validate(fd, info, directory: isDirectory, privateObject: false,
                    owner: owner, ancestorOwner: owner)
            }
            try body(opened.last!)
        }
    }

    private struct File: Equatable {
        let device: dev_t, inode: ino_t, size: off_t
        let changed: [Int]

        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            changed = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
        init(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw JournalLeaseError.system(errno) }
            self.init(info)
        }
    }
}

/// Checks a signed file that does not run yet. The caller supplies a requirement from protected policy.
enum StaticCodeValidation {
    static func validate(path: String, requirement expression: String) throws {
        func checked(_ status: OSStatus) throws {
            guard status == errSecSuccess else { throw DynamicCodeValidation.Failure.security(status) }
        }
        var requirement: SecRequirement?, code: SecStaticCode?
        try checked(SecRequirementCreateWithString(expression as CFString, [], &requirement))
        guard let requirement else { throw DynamicCodeValidation.Failure.invalidRequirement }
        try checked(SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code))
        guard let code else { throw DynamicCodeValidation.Failure.unavailable }
        try checked(SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement))
    }
}
