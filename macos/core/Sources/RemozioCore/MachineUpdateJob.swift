import Darwin
import Foundation

/// The system job that runs the update code from outside the app. It exists only while an update is open.
///
/// macOS loads every file in the jobs folder at boot, so the job starts again after a power cut without more work.
/// It ends with status 0 when it has nothing more to do before the next restart. Any other end starts it again after
/// the throttle interval. So neither a busy lock nor a crash can become a fast loop.
enum MachineUpdateJob {
    enum Observation: Equatable { case absent, matching, conflicting }

    static let label = "dev.sebastiano.remozio.macos.update"
    static let mode = "--continue-update"
    static let fileName = label + ".plist"
    static let path = InstalledAccountJobManifest.directory + "/" + fileName
    static let program = MachineUpdateOwnerCopy.folderPath + "/" + MachineUpdateOwnerCopy.fileName
    static let arguments = [program, mode]
    static let throttleSeconds = 60

    /// The cleanup of a later release removes only a file with exactly these bytes. A change here needs a cleanup that
    /// also knows the older bytes.
    static let bytes = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(label)</string>
        <key>Program</key><string>\(program)</string>
        <key>ProgramArguments</key><array><string>\(program)</string><string>\(mode)</string></array>
        <key>UserName</key><string>root</string>
        <key>GroupName</key><string>wheel</string>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
        <key>ThrottleInterval</key><integer>\(throttleSeconds)</integer>
        </dict></plist>

        """.utf8)

    static func observe() throws -> Observation {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        return try classify(BoundedNativeCommand.run(executable: "/bin/launchctl", arguments: ["print", "system/" + label]))
    }

    static func classify(_ result: BoundedNativeCommand.Result) throws -> Observation {
        if RuntimeJobStopSession.isExactAbsence(result, label: label) { return .absent }
        guard result.exitCode == 0, result.errorOutput.isEmpty else { throw RuntimeActivationError.unavailable }
        let loaded = try LaunchdJobObservation.decode(result.output, target: "system/" + label, hasMachServices: false)
        // launchctl shows a conditional KeepAlive as a semaphore. The "keepalive" property means a job that always runs.
        let matches = loaded.kind == "LaunchDaemon" && loaded.path == path && loaded.program == program
            && loaded.arguments == arguments && (loaded.userName ?? "root") == "root" && (loaded.groupName ?? "wheel") == "wheel"
            && loaded.properties.contains("runatload") && !loaded.properties.contains("keepalive")
        return matches ? .matching : .conflicting
    }

    fileprivate static func command(_ arguments: [String]) throws {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        _ = try BoundedNativeCommand.run(executable: "/bin/launchctl", arguments: arguments)
    }

    /// The start of an update, up to the running job. Nothing in production calls it yet. `createRecord` holds the
    /// machine lock and the store lease, and must close both before it returns. Otherwise the job finds them busy.
    static func start(configuration: AdministrativeSetupConfiguration, createRecord: () throws -> Void) throws {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        let requirement = try configuration.setupCodeRequirement()
        try MachineUpdateJobFiles.withNative { files in
            try files.start(installCopy: {
                try MachineUpdateOwnerCopy.install(configuration: configuration, requireUnused: $0)
            }, checkSignature: { try StaticCodeValidation.validate(path: $0, requirement: requirement) },
            settle: { try MachineUpdateCleanup.settle(configuration, machine: files.machine) }, createRecord: createRecord)
        }
    }
}

/// Everything that an update puts outside the protected folder: the job, its file and the copy of the code.
///
/// The start makes the copy, the job file, the record and the job, in this order. At the end the job removes the record
/// and ends. It cannot wait for its own unload, and it must not delete its own code. So the setup service removes the
/// rest. That service is another root process, it starts again after the record is gone, and it starts at each boot.
///
/// | The Mac stops after | What is left | What happens at the next start of the Mac |
/// | --- | --- | --- |
/// | The copy | Copy | The setup service removes it |
/// | The job file | Copy, file | The job finds no record and ends. The setup service removes all |
/// | The record | Copy, file, record | The job continues |
/// | The record is removed | Copy, file, job | As after the job file |
/// | The unload | Copy, file | As after the job file |
/// | The job file is removed | Copy | The setup service removes it |
/// | The copy is removed | Empty folder | The setup service removes it |
struct MachineUpdateJobFiles {
    enum Stage: CaseIterable { case copied, described, recorded, registered }
    enum Removal: CaseIterable { case unloaded, settled, fileRemoved, copyRemoved }

    /// The parent of the folder with the copy. The native caller holds its lock, so a start and a cleanup exclude each other.
    let parent: ProtectedSetupDirectory
    let jobs: ProtectedSetupDirectory
    let machine: ReleaseDestinationLease
    let owner: uid_t
    let observe: () throws -> MachineUpdateJob.Observation
    let bootstrap: () throws -> Void
    let bootout: () throws -> Void
    var pause: () -> Void = { _ = usleep(100_000) }

    private static let file = AdministrativeSetupPublication.File.machineUpdateJob

    static func withNative<Value>(_ body: (Self) throws -> Value) throws -> Value {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        return try UninstallPackageRecovery.withOuterFence { parent in
            let jobs = try ProtectedSetupDirectory(anchor: "/",
                relativePath: String(InstalledAccountJobManifest.directory.dropFirst()), owner: 0,
                visibility: .sharedMetadata, createIfMissing: false)
            defer { jobs.close() }
            let machine = try ReleaseDestinationLease.acquire(path: MachineBootstrap.machineDirectory)
            defer { machine.close() }
            return try body(.init(parent: parent, jobs: jobs, machine: machine, owner: 0, observe: MachineUpdateJob.observe,
                bootstrap: { try MachineUpdateJob.command(["bootstrap", "system", MachineUpdateJob.path]) },
                bootout: { try MachineUpdateJob.command(["bootout", "system/" + MachineUpdateJob.label]) }))
        }
    }

    // MARK: Start

    func start(installCopy: (_ requireUnused: () throws -> Void) throws -> Void, checkSignature: @escaping (String) throws -> Void,
               settle: () throws -> Void = {}, createRecord: () throws -> Void, didReach: (Stage) throws -> Void = { _ in }) throws {
        func requireNoUninstall() throws { try machine.withDirectory { try UninstallDrainJournal.requireAbsent(parent: $0) } }
        try requireNoUninstall()
        try clean(settle: settle)
        try installCopy(requireUnused)
        try didReach(.copied)
        try withCopy(checkSignature: checkSignature) { copy in
            guard let copy else { throw JournalLeaseError.identityChanged }
            func verify() throws { try requireUnused(); try requireNoUninstall(); try copy.requireCurrent() }
            _ = try AdministrativeSetupPublication.publish(MachineUpdateJob.bytes, file: Self.file, directory: jobs, owner: owner,
                verify: verify)
            try didReach(.described)
            try verify()
            try createRecord()
            try didReach(.recorded)
            try register(copy)
            try didReach(.registered)
        }
    }

    /// Loads the job for an open record. A caller can repeat this after an error. A restart does the same.
    func register(_ copy: MachineUpdateOwnerCopy) throws {
        try RuntimeJobRegistration.reconcile(verifyCurrent: {
            guard try machine.withDirectory({ try MachineUpdateRecord.isPresent(parent: $0) }) else {
                throw PreparationStoreError.invalidTransition
            }
            try AdministrativeSetupPublication.validateRetained(MachineUpdateJob.bytes, file: Self.file, directory: jobs, owner: owner)
            try copy.requireCurrent()
        }, inspect: {
            switch try observe() {
            case .absent: .absent
            case .matching: .matching
            case .conflicting: .conflicting
            }
        }, bootstrap: bootstrap)
    }

    // MARK: Cleanup

    /// Looks for a file or a folder only. The cleanup unloads the job before it removes them, so a job without both is
    /// never a leftover.
    func haveFiles() throws -> Bool {
        let file = try jobs.withSharedDirectory { try UninstallRecoveryFiles.named($0, MachineUpdateJob.fileName) }
        let folder = try parent.withSharedDirectory { try UninstallRecoveryFiles.named($0, MachineUpdateOwnerCopy.folderName) }
        return file != nil || folder != nil
    }

    /// Returns whether something is there. Throws if `clean` would refuse to remove it, or if an update is open.
    func inspect() throws -> Bool {
        try requireNoRecord()
        if let object = try jobs.withSharedDirectory({ try UninstallRecoveryFiles.named($0, MachineUpdateJob.fileName) }) {
            guard object.kind == S_IFREG else { throw JournalLeaseError.unsafeMetadata }
            try AdministrativeSetupPublication.validateRetained(MachineUpdateJob.bytes, file: Self.file, directory: jobs, owner: owner)
        }
        try withCopy { try $0?.requireRemovable() }
        switch try observe() {
        case .conflicting: throw RuntimeActivationError.conflictingPlan
        case .matching: return true
        case .absent: return try haveFiles()
        }
    }

    /// Removes what an ended update or a stopped start left. It checks everything before it changes anything.
    /// `settle` runs while the job is unloaded and its file still exists, so a stop in it is repeated.
    func clean(settle: () throws -> Void = {}, verify verifyOwner: () throws -> Void = {},
               didReach: (Removal) throws -> Void = { _ in }) throws {
        try verifyOwner()
        guard try inspect() else { return }
        try verifyOwner()
        if try observe() != .absent {
            try UninstallNativeJobEffects.waitForStop(request: {
                // A failed or timed-out call can still have unloaded the job.
                do { try bootout() } catch {}
                return try observe() == .absent
            }, observe: { try observe() == .absent }, pause: pause)
        }
        func verify() throws { try verifyOwner(); try requireUnused() }
        try verify()
        try didReach(.unloaded)
        try settle()
        try didReach(.settled)
        try jobs.withSharedDirectory { directory in
            guard let object = try UninstallRecoveryFiles.named(directory, MachineUpdateJob.fileName) else { return }
            try UninstallRecoveryFiles.remove(directory, MachineUpdateJob.fileName, expected: object) {
                try verify()
                try AdministrativeSetupPublication.validateRetained(MachineUpdateJob.bytes, file: Self.file, directory: jobs, owner: owner)
            }
        }
        try didReach(.fileRemoved)
        let folder = try withCopy { copy -> UninstallRecoveryFiles.Object? in
            guard let copy else { return nil }
            try copy.requireRemovable()
            try copy.remove(requireUnused: verify)
            return try copy.directory.withPrivateDirectory(UninstallRecoveryFiles.held)
        }
        try didReach(.copyRemoved)
        if let folder {
            try parent.withSharedDirectory {
                try UninstallRecoveryFiles.remove($0, MachineUpdateOwnerCopy.folderName, expected: folder, verify: verify)
            }
        }
    }

    private func requireNoRecord() throws { try machine.withDirectory { try MachineUpdateRecord.requireAbsent(parent: $0) } }

    private func requireUnused() throws {
        try requireNoRecord()
        guard try observe() == .absent else { throw JournalLeaseError.busy }
    }

    private func withCopy<Value>(checkSignature: @escaping (String) throws -> Void = { _ in throw JournalLeaseError.invalidated },
                                 _ body: (MachineUpdateOwnerCopy?) throws -> Value) throws -> Value {
        let name = MachineUpdateOwnerCopy.folderName
        guard let object = try parent.withSharedDirectory({ try UninstallRecoveryFiles.named($0, name) }) else { return try body(nil) }
        guard object.kind == S_IFDIR else { throw JournalLeaseError.unsafeMetadata }
        let directory = try ProtectedSetupDirectory(anchor: parent.path, relativePath: name, owner: owner, createIfMissing: false)
        defer { directory.close() }
        guard try directory.withPrivateDirectory(UninstallRecoveryFiles.held) == object else { throw JournalLeaseError.identityChanged }
        return try body(.init(directory: directory, owner: owner, checkSignature: checkSignature))
    }
}
