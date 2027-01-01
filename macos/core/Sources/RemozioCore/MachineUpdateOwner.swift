import Darwin
import Foundation

/// The work of the update job after an interruption. This version only undoes an update that did not change the
/// installation yet. For everything else it leaves the record, so the Mac stays closed for other changes.
struct MachineUpdateOwner {
    enum Outcome: Equatable {
        case noUpdate
        /// The copy and the record are gone.
        case undone
        /// The record stays. A later version takes this action.
        case left(MachineUpdateRecord.Phase, MachineUpdateInterruption.Action)
    }
    enum Stage: CaseIterable { case copyEmptied, copyRemoved, recordRemoved }

    let journal: MachineUpdateJournal
    let macID: Data
    let installationID: Data
    let releaseDigest: Data
    /// The fixed path of the installed app.
    let application: String
    let openFolder: (String) throws -> ReleaseDestinationLease
    /// Holds the store lease during the callback.
    let withStore: ((PreparationIntentStore) throws -> Void) throws -> Void
    let openAdmission: (UpdateAdmissionLockIdentity) throws -> UpdateActivationAdmission
    var timeLimit: Duration = .seconds(300)

    func run(didReach: (Stage) throws -> Void = { _ in }) throws -> Outcome {
        guard let record = try journal.read() else { return .noUpdate }
        guard record.macID == macID, record.installationID == installationID, record.previous.digest == releaseDigest,
              record.installed.parent + "/" + record.installed.name == application else { throw RuntimePreparationError.changedScope }
        let installed = try openFolder(record.installed.parent)
        defer { installed.close() }
        let prepared = try openFolder(record.prepared.parent)
        defer { prepared.close() }
        func layout() throws -> MachineUpdateInterruption.Layout {
            try MachineUpdateInterruption.layout(record, installed: installed, prepared: prepared)
        }
        let action = try MachineUpdateInterruption.action(record.phase, layout: layout())
        guard action == .discardCopy || action == .openAdmission else { return .left(record.phase, action) }
        // Only a preparation makes names like this. So a wrong record can never lead to another app in that folder.
        guard let id = UUID(uuidString: String(record.prepared.name.dropLast(4))), record.prepared.name == id.uuidString + ".app" else {
            throw PreparationStoreError.corruptRecord
        }
        var admission: UpdateAdmissionLockIdentity?
        try withStore { admission = try registration(record, in: $0).machine }
        guard let admission else { throw RuntimePreparationError.changedScope }
        let drain = try openAdmission(admission).beginDrain()
        defer { drain.close() }
        guard let quiet = try drain.acquireQuiescence() else { throw ReleaseActivityError.busy }
        defer { quiet.close() }
        try withStore { store in
            try quiet.withExclusiveActivity { _ in
                let deadline = ContinuousClock.now + timeLimit
                func verify() throws {
                    guard ContinuousClock.now < deadline else { throw UninstallFinalizerExecution.Failure.expired }
                    try quiet.validate()
                }
                guard try journal.read() == record, try registration(record, in: store).machine == admission else {
                    throw RuntimePreparationError.changedScope
                }
                if try layout() == .old { try discard(record, in: prepared, deadline: deadline, verify: verify, didReach: didReach) }
                // Without the record, the installation is open again. The setup service forgets the copy in the store then,
                // because the store refuses writes until the record is gone.
                try journal.remove(record, layout: layout, verify: verify)
                try didReach(.recordRemoved)
            }
        }
        return .undone
    }

    private func registration(_ record: MachineUpdateRecord, in store: PreparationIntentStore) throws -> UpdateAdmissionRegistrationRecord {
        guard let inventory = try store.inventory(), let registration = try store.updateAdmissionRegistration(),
              inventory.releaseDigest == record.previous.digest, inventory.bundlePath == application,
              MachineUpdateActivationRecord.digest(inventory.canonicalBytes) == record.inventoryDigest,
              try MachineUpdateActivationRecord.digest(registration.encoded) == record.registrationDigest else {
            throw RuntimePreparationError.changedScope
        }
        return registration
    }

    /// The folder of the copy goes last. So a stop leaves a copy that still has its identity, and the next run continues.
    private func discard(_ record: MachineUpdateRecord, in prepared: ReleaseDestinationLease, deadline: ContinuousClock.Instant,
                         verify: () throws -> Void, didReach: (Stage) throws -> Void) throws {
        let name = record.prepared.name
        try prepared.withDirectory { parent in
            guard let object = try UninstallRecoveryFiles.named(parent, name), object.kind == S_IFDIR,
                  object.identity == record.candidate.bundle else { throw JournalLeaseError.identityChanged }
            try UninstallRecoveryFiles.withDirectory(parent, name, expected: object) {
                try UninstallRecoveryFiles.emptyTree($0, volume: object.identity.volumeUUID, deadline: deadline, verify: verify)
            }
            try didReach(.copyEmptied)
            try UninstallRecoveryFiles.remove(parent, name, expected: object, verify: verify)
            try didReach(.copyRemoved)
        }
    }
}

/// The fixed entry of the update job. launchd starts it again only after a status other than 0, see `MachineUpdateJob`.
public enum MachineUpdateOwnerEntry {
    public static let mode = MachineUpdateJob.mode

    /// Returns the exit status. `report` gets fixed texts, without paths or identifiers.
    public static func run(report: (String) -> Void) -> Int32 {
        do {
            guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
            return status(report: report) { try runNatively() }
        } catch { return EX_NOPERM }
    }

    static func status(report: (String) -> Void, _ run: () throws -> MachineUpdateOwner.Outcome) -> Int32 {
        do {
            switch try run() {
            case .noUpdate: report("There is no open update. The update job has nothing to do.")
            case .undone: report("The update did not start. Remozio deleted the copy of the new version and accepts work again.")
            case .left(let phase, let action):
                report("The update job cannot continue this update. Nothing changed. phase=\(phase.rawValue) action=\(action)")
            }
            return EX_OK
        } catch {
            if isTemporary(error) {
                report("Other work is open. The update job tries again in \(MachineUpdateJob.throttleSeconds) seconds.")
                return EX_TEMPFAIL
            }
            // The same error would come again each minute. The next restart of the Mac tries once more.
            report("The update job could not read or check the open update. Nothing more happens until the next restart.")
            return EX_OK
        }
    }

    static func isTemporary(_ error: any Error) -> Bool {
        if let value = error as? ReleaseActivityError, value == .busy { return true }
        if let value = error as? UpdateAdmissionBarrierError, value == .busy { return true }
        if let value = error as? UninstallFinalizerExecution.Failure, value == .expired { return true }
        return UninstallDrainStatus.readFailure(error) == .retry
    }

    private static func runNatively() throws -> MachineUpdateOwner.Outcome {
        guard try DynamicCodeValidation.selfPath() == MachineUpdateJob.program else { throw AdministrativeSetupServiceError.wrongExecutable }
        let directory = try ProtectedSetupDirectory(anchor: "/", relativePath: String(MachineBootstrap.machineDirectory.dropFirst()),
            owner: 0, createIfMissing: false)
        defer { directory.close() }
        // A job that a stopped start or an ended update left ends here, also when its code is from an older release.
        guard try directory.withDirectory({ try MachineUpdateRecord.isPresent(parent: $0) }) else { return .noUpdate }
        let configuration = try AdministrativeSetupConfiguration.load(path: AdministrativeSetupConfiguration.startupPath)
        guard configuration.machineDirectory == MachineBootstrap.machineDirectory else { throw AdministrativeSetupServiceError.invalidConfiguration }
        let requirement = try configuration.setupCodeRequirement()
        try DynamicCodeValidation.validateSelf(requirement: requirement)
        let folder = try ProtectedSetupDirectory(anchor: "/", relativePath: String(MachineUpdateOwnerCopy.folderPath.dropFirst()),
            owner: 0, createIfMissing: false)
        defer { folder.close() }
        try MachineUpdateOwnerCopy(directory: folder, owner: 0, checkSignature: {
            try StaticCodeValidation.validate(path: $0, requirement: requirement)
        }).requireCurrent()
        return try MachineUpdateOwner(journal: .init(directory: directory, owner: 0), macID: configuration.macID,
            installationID: configuration.installationID, releaseDigest: configuration.releaseDigest,
            application: MachineBootstrap.bundlePath, openFolder: { try ReleaseDestinationLease.acquire(path: $0) },
            withStore: { body in
                let store = try PreparationIntentStore.open(directoryPath: configuration.machineDirectory, macID: configuration.macID)
                defer { try? store.close() }
                try body(store)
            }, openAdmission: { try UpdateActivationAdmission.open(machineDirectory: configuration.machineDirectory, expected: $0) }).run()
    }
}

/// The setup service removes what an update left. It runs at each start of the service, before its normal work.
public enum MachineUpdateCleanup {
    /// An error never stops the setup service. The next start tries again.
    public static func run(report: (String) -> Void) {
        do { if try runNatively() { report("Setup removed the files of an ended update.") } }
        catch { report("Setup could not check for files of an ended update, or could not remove them. It tries again at its next start.") }
    }

    private static func runNatively() throws -> Bool {
        try MachineUpdateJobFiles.withNative { files in
            guard try files.haveFiles() else { return false }
            let configuration = try AdministrativeSetupConfiguration.load(path: AdministrativeSetupConfiguration.startupPath)
            try DynamicCodeValidation.validateSelf(requirement: configuration.setupCodeRequirement())
            try files.clean(settle: { try settle(configuration, machine: files.machine) })
            return true
        }
    }

    static func settle(_ configuration: AdministrativeSetupConfiguration, machine: ReleaseDestinationLease) throws {
        // An uninstall deletes the whole store, so its rows do not matter then.
        do { try machine.withDirectory { try UninstallDrainJournal.requireAbsent(parent: $0) } }
        catch UpdateAdmissionBarrierError.busy { return }
        let store = try openStore(configuration)
        defer { try? store.close() }
        try forgetMissingCopies(in: store) { try ReleaseDestinationLease.acquire(path: $0) }
    }

    /// The other services open the store for a short time at boot.
    private static func openStore(_ configuration: AdministrativeSetupConfiguration) throws -> PreparationIntentStore {
        func open() throws -> PreparationIntentStore {
            try .open(directoryPath: configuration.machineDirectory, macID: configuration.macID)
        }
        for _ in 1..<20 {
            do { return try open() } catch JournalLeaseError.busy { _ = usleep(100_000) }
        }
        return try open()
    }

    /// The job deletes a copy while the store refuses writes. So the store can still name that copy, also as the next
    /// version to install. This forgets only a copy that is gone from the same folder.
    static func forgetMissingCopies(in store: PreparationIntentStore, openFolder: (String) throws -> ReleaseDestinationLease) throws {
        // The older activation rows can need their copy row after the copy moved.
        guard try store.machineUpdateActivation() == nil else { return }
        for record in try store.records() where record.phase == .copyRecorded {
            let folder = try openFolder(record.parent)
            defer { folder.close() }
            guard try folder.storedAncestry() == record.ancestry,
                  try !folder.preparationCopyExists(name: record.bundleName) else { continue }
            if let candidate = try store.updateCandidate(), candidate.selected, candidate.preparation.id == record.id {
                _ = try store.retireUpdateCandidate(candidate)
            }
            let abandoned = try store.abandon(id: record.id, expectedRevision: record.revision)
            try store.forgetAbsentAbandoned(id: abandoned.id, expectedRevision: abandoned.revision)
        }
    }
}
