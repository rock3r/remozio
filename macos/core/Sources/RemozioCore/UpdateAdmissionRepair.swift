import Darwin
import Foundation

/// Sets aside the files that stop the recovery of a first registration. It deletes none of them and never changes the store.
/// It runs only while the store proves that no registration was committed. An administrator must authorize the start.
/// Setup continues a repair that has a retained record at its next start.
enum UpdateAdmissionRepair {
    enum Failure: Error, Equatable { case notRepairable, nothingToRepair }
    enum Stage: Equatable { case recordRetained, moved(String), recovered, checked }

    static func start(configuration: AdministrativeSetupConfiguration, activity: ReleaseActivityBarrier,
        verifyHost: (InstallationInventory) throws -> Void) throws -> Int {
        try UpdateAdmissionFirstRegistrationRecovery.inRootLease(configuration: configuration, activity: activity) { directory, custody, token, store in
            try startInLease(directory: directory, custody: custody, owner: 0, activity: token, store: store, verifyHost: verifyHost)
        }
    }

    /// Only reads. It lets the app offer a repair before anyone types a password. The repair itself checks everything again.
    static func isAvailable(configuration: AdministrativeSetupConfiguration) throws -> Bool {
        let directory = try ReleaseDestinationLease.acquire(path: configuration.machineDirectory)
        defer { directory.close() }
        return try isAvailable(directory: directory, macID: configuration.macID) {
            try InstallationStorageLease.acquire(directoryPath: configuration.machineDirectory, fileAccess: .readOnlySnapshot)
        }
    }

    static func isAvailable(directory: ReleaseDestinationLease, macID: Data, owner: uid_t = 0, openLease: () throws -> InstallationStorageLease) throws -> Bool {
        let blocked = try directory.withDirectory { parent in
            if try MachineUpdateRecord.isPresent(parent: parent) { return false }
            if try UpdateAdmissionFirstRegistrationIntent.isPresent(parent: parent) { return true }
            return try UninstallFinalizerJobAbsence.readDirectory(parent).contains(where: UpdateAdmissionRepairRecord.isLockName)
        }
        guard blocked else { return false }
        let lease = try openLease()
        defer { lease.close() }
        let store = try PreparationIntentStore(lease: lease, macID: macID, maximumRecords: 64,
            initialize: false, opening: .retainedPolicyVerification)
        defer { try? store.close() }
        let runtime = try store.retainedRuntimeCompatibilityInputs()
        guard (6...14).contains(runtime.schemaVersion), let bytes = runtime.inventory else { return false }
        return try directory.withDirectory { parent in
            guard try UpdateAdmissionRepairRecord.isPresent(parent: parent) else { return true }
            // A repair that started can only continue with its own record and files.
            let record = try UpdateAdmissionRepairRecord.decode(ProtectedServiceConfiguration.read(
                anchor: directory.path, relativePath: UpdateAdmissionRepairRecord.fileName, owner: owner))
            guard record.matches(schema: runtime.schemaVersion, inventory: try .decode(bytes, expectedMacID: runtime.macID)) else { return false }
            return try canMove(record, parent: parent, owner: owner)
        }
    }

    /// Returns the number of entries that were set aside.
    static func startInLease(directory: ReleaseDestinationLease, custody: ProtectedSetupDirectory, owner: uid_t,
        activity: ReleaseActivityToken, store: PreparationIntentStore, verifyHost: (InstallationInventory) throws -> Void,
        didStage: (Stage) throws -> Void = { _ in }) throws -> Int {
        try run(mayStart: true, directory: directory, custody: custody, owner: owner, activity: activity, store: store,
            verifyHost: verifyHost, didStage: didStage)
    }

    /// Continues an authorized repair. It never starts one.
    static func resumeInLease(directory: ReleaseDestinationLease, custody: ProtectedSetupDirectory, owner: uid_t,
        activity: ReleaseActivityToken, store: PreparationIntentStore, verifyHost: (InstallationInventory) throws -> Void,
        didStage: (Stage) throws -> Void = { _ in }) throws -> Int {
        try run(mayStart: false, directory: directory, custody: custody, owner: owner, activity: activity, store: store,
            verifyHost: verifyHost, didStage: didStage)
    }

    private static func run(mayStart: Bool, directory: ReleaseDestinationLease, custody: ProtectedSetupDirectory, owner: uid_t,
        activity: ReleaseActivityToken, store: PreparationIntentStore, verifyHost: (InstallationInventory) throws -> Void,
        didStage: (Stage) throws -> Void) throws -> Int {
        guard getuid() == owner, geteuid() == owner else { throw UpdateAdmissionProvisioningError.invalidScope }
        try store.validateUpdateAdmissionDirectory(directory)
        let file = AdministrativeSetupPublication.File.updateAdmissionRepair
        return try activity.withExclusiveLoan(in: directory) { try directory.withDirectory { parent in
            func verifyBoundary() throws {
                try activity.validateExclusive(in: directory)
                try directory.validate()
                try custody.withDirectory { held in
                    guard try UninstallRecoveryFiles.held(parent) == UninstallRecoveryFiles.held(held) else {
                        throw JournalLeaseError.identityChanged
                    }
                }
                try UninstallDrainJournal.requireAbsent(parent: parent)
                try MachineUpdateRecord.requireAbsent(parent: parent)
            }
            try verifyBoundary()
            let runtime = try store.retainedRuntimeCompatibilityInputs()
            guard (6...14).contains(runtime.schemaVersion), let inventoryBytes = runtime.inventory else { throw Failure.notRepairable }
            let inventory = try InstallationInventory.decode(inventoryBytes, expectedMacID: runtime.macID)
            try verifyHost(inventory)

            var record: UpdateAdmissionRepairRecord?, recordObject: UninstallRecoveryFiles.Object?, recordBytes = Data()
            func verifyRecord() throws {
                guard try UninstallRecoveryFiles.named(parent, file.name) == recordObject else { throw JournalLeaseError.identityChanged }
                if recordObject != nil {
                    try AdministrativeSetupPublication.validateRetained(recordBytes, file: file, directory: custody, owner: owner)
                }
            }
            if let object = try UninstallRecoveryFiles.named(parent, file.name) {
                recordBytes = try ProtectedServiceConfiguration.read(anchor: custody.path, relativePath: file.name, owner: owner)
                let retained = try UpdateAdmissionRepairRecord.decode(recordBytes)
                guard retained.matches(schema: runtime.schemaVersion, inventory: inventory) else { throw PreparationStoreError.staleRevision }
                record = retained; recordObject = object
            } else if !mayStart { throw Failure.nothingToRepair }

            try store.withUncommittedFirstUpdateAdmission(directory: directory, schema: runtime.schemaVersion, inventory: inventory) { verifyUncommitted in
                func verify() throws { try verifyUncommitted(); try verifyBoundary(); try verifyRecord() }
                try verify()
                if record == nil {
                    let entries = try plan(parent: parent, custody: custody, owner: owner, schema: runtime.schemaVersion, inventory: inventory)
                    if entries.isEmpty {
                        // The normal recovery can finish an intent whose files are all as expected.
                        guard try UninstallRecoveryFiles.named(parent, UpdateAdmissionFirstRegistrationIntent.fileName) != nil else {
                            throw Failure.nothingToRepair
                        }
                    } else {
                        let created = try UpdateAdmissionRepairRecord(folder: UUID(), schema: runtime.schemaVersion, inventory: inventory, entries: entries)
                        let bytes = try created.encoded
                        _ = try AdministrativeSetupPublication.publish(bytes, file: file, directory: custody, owner: owner,
                            verify: { try verifyUncommitted(); try verifyBoundary() })
                        guard let object = try UninstallRecoveryFiles.named(parent, file.name) else { throw JournalLeaseError.identityChanged }
                        record = created; recordObject = object; recordBytes = bytes
                        try didStage(.recordRetained)
                    }
                }
                if let record { try move(record, parent: parent, owner: owner, verify: verify, didStage: didStage) }
            }

            if try UninstallRecoveryFiles.named(parent, UpdateAdmissionFirstRegistrationIntent.fileName) != nil {
                let outcome = try UpdateAdmissionFirstRegistrationRecovery.recoverInLease(directory: directory, custody: custody,
                    owner: owner, activity: activity, store: store, verifyHost: verifyHost)
                guard outcome == .aborted else { throw JournalLeaseError.identityChanged }
                try didStage(.recovered)
            }

            // Report success only after nothing that blocks is left and the store is still the same.
            try store.withUncommittedFirstUpdateAdmission(directory: directory, schema: runtime.schemaVersion, inventory: inventory) { verifyUncommitted in
                try verifyUncommitted(); try verifyBoundary(); try verifyRecord()
                guard try UninstallRecoveryFiles.named(parent, UpdateAdmissionFirstRegistrationIntent.fileName) == nil,
                      try !UninstallFinalizerJobAbsence.readDirectory(parent).contains(where: UpdateAdmissionRepairRecord.isLockName) else {
                    throw JournalLeaseError.identityChanged
                }
                try didStage(.checked)
                if let recordObject {
                    try UninstallRecoveryFiles.remove(parent, file.name, expected: recordObject) {
                        try verifyUncommitted(); try verifyBoundary(); try verifyRecord()
                    }
                }
            }
            return record?.entries.count ?? 0
        } }
    }

    /// With a usable intent, the files that the normal abort accepts stay. Without one, every lock file and the intent go.
    private static func plan(parent: Int32, custody: ProtectedSetupDirectory, owner: uid_t, schema: Int64,
        inventory: InstallationInventory) throws -> [UpdateAdmissionRepairRecord.Entry] {
        let intentName = UpdateAdmissionFirstRegistrationIntent.fileName
        let intentObject = try UninstallRecoveryFiles.named(parent, intentName, allowRegularHardLinks: true)
        let registration = try intentObject.flatMap {
            try usableRegistration($0, custody: custody, owner: owner, schema: schema, inventory: inventory)
        }
        let kept = try registration.map { try UpdateAdmissionFileProvisioning.firstNamesForAbort($0, parent: parent, owner: owner) } ?? []
        func entry(_ name: String) throws -> UpdateAdmissionRepairRecord.Entry {
            guard let object = try UninstallRecoveryFiles.named(parent, name, allowRegularHardLinks: true) else {
                throw JournalLeaseError.identityChanged
            }
            return .init(name: name, object: object)
        }
        var entries = try UninstallFinalizerJobAbsence.readDirectory(parent)
            .filter { UpdateAdmissionRepairRecord.isLockName($0) && !kept.contains($0) }.sorted().map(entry)
        if intentObject != nil, registration == nil { entries.append(try entry(intentName)) }
        return entries
    }

    private static func usableRegistration(_ object: UninstallRecoveryFiles.Object, custody: ProtectedSetupDirectory, owner: uid_t,
        schema: Int64, inventory: InstallationInventory) throws -> UpdateAdmissionRegistrationRecord? {
        guard object.kind == S_IFREG else { return nil }
        do {
            let intent = try UpdateAdmissionFirstRegistrationIntent.decode(ProtectedServiceConfiguration.read(
                anchor: custody.path, relativePath: UpdateAdmissionFirstRegistrationIntent.fileName, owner: owner))
            let registration = try intent.checkedRegistration()
            guard intent.sourceSchema == schema, intent.matches(registration, inventory: inventory) else { return nil }
            return registration
        } catch JournalLeaseError.system(let code) {
            // A read that failed says nothing about the contents.
            throw JournalLeaseError.system(code)
        } catch { return nil }
    }

    private static func move(_ record: UpdateAdmissionRepairRecord, parent: Int32, owner: uid_t, verify: () throws -> Void,
        didStage: (Stage) throws -> Void) throws {
        try verify()
        guard mkdirat(parent, record.folderName, 0o700) == 0 || errno == EEXIST else { throw JournalLeaseError.system(errno) }
        guard let folder = try openFolder(record, parent: parent, owner: owner) else { throw JournalLeaseError.system(ENOENT) }
        defer { _ = Darwin.close(folder) }
        try synchronize(parent)
        for entry in record.entries {
            try verify()
            // An earlier attempt can stop right after a move, before it flushed the directories.
            if try !isMoved(entry, parent: parent, folder: folder) {
                guard renameatx_np(parent, entry.name, folder, entry.name, UInt32(RENAME_EXCL)) == 0 else {
                    throw JournalLeaseError.system(errno)
                }
                guard try UninstallRecoveryFiles.named(folder, entry.name, allowRegularHardLinks: true) == entry.object else {
                    throw JournalLeaseError.identityChanged
                }
            }
            try synchronize(folder); try synchronize(parent)
            try didStage(.moved(entry.name))
        }
    }

    /// Returns nil while the folder does not exist.
    private static func openFolder(_ record: UpdateAdmissionRepairRecord, parent: Int32, owner: uid_t) throws -> Int32? {
        let folder = openat(parent, record.folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            if errno == ENOENT { return nil }
            throw JournalLeaseError.system(errno)
        }
        do {
            var info = stat()
            guard fstat(folder, &info) == 0 else { throw JournalLeaseError.system(errno) }
            guard info.st_mode & 0o7777 == 0o700 else { throw JournalLeaseError.unsafeMetadata }
            try ProtectedStorageMetadata.validate(folder, info, directory: true, privateObject: true, owner: owner, ancestorOwner: owner)
            return folder
        } catch { _ = Darwin.close(folder); throw error }
    }

    /// Throws when the entry is neither in its old place nor in the folder, or when it is not the recorded file.
    private static func isMoved(_ entry: UpdateAdmissionRepairRecord.Entry, parent: Int32, folder: Int32?) throws -> Bool {
        let source = try UninstallRecoveryFiles.named(parent, entry.name, allowRegularHardLinks: true)
        let target = try folder.flatMap { try UninstallRecoveryFiles.named($0, entry.name, allowRegularHardLinks: true) }
        if source == nil, target == entry.object { return true }
        guard source == entry.object, target == nil else { throw JournalLeaseError.identityChanged }
        return false
    }

    /// Only reads.
    private static func canMove(_ record: UpdateAdmissionRepairRecord, parent: Int32, owner: uid_t) throws -> Bool {
        let folder = try openFolder(record, parent: parent, owner: owner)
        defer { if let folder { _ = Darwin.close(folder) } }
        do { for entry in record.entries { _ = try isMoved(entry, parent: parent, folder: folder) } }
        catch JournalLeaseError.identityChanged { return false }
        return true
    }

    private static func synchronize(_ fd: Int32) throws { guard fsync(fd) == 0 else { throw JournalLeaseError.system(errno) } }
}
