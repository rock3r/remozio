import Darwin
import Foundation
import OSLog

/// Registers the update admission of an account after Setup saves it in the inventory and before its first job starts.
/// Only Setup can do this. A Mac with started services and no registration stays as it is: see `selection`.
struct SetupUpdateAdmission {
    enum Failure: Error, Equatable {
        /// Open requests, commands or other Remozio work kept the activity lock for the whole wait. No job started.
        case busy
        /// launchd did not say whether the services of an account are loaded. No job started.
        case unknownServiceState
    }
    enum Selection: Equatable {
        /// The saved registration already has this account.
        case registered
        case first
        case later(UpdateAdmissionRegistrationRecord)
        /// An older build started services without a registration. They cannot learn about a new one while they run.
        case startedWithoutRegistration
    }

    private static let logger = Logger(subsystem: "dev.sebastiano.remozio.macos.setup", category: "update-admission")
    let owner: uid_t
    let installedRelease: SignedReleaseEvidence
    let policy: AuthorityCodePolicy
    let openDirectory: () throws -> ReleaseDestinationLease
    let openCustody: () throws -> ProtectedSetupDirectory
    let validateStore: (PreparationIntentStore) throws -> Void
    typealias FirstRegistrationScope = (_ register: () throws -> Void) throws -> Void
    /// Runs the first registration. The uninstall service must not look at the files during it, and it must forget what
    /// it knew about the installation from before.
    let duringFirstRegistration: FirstRegistrationScope
    var didStageFirst: (UpdateAdmissionFirstRegistration.Stage) throws -> Void = { _ in }
    var didStageLater: (UpdateAdmissionFileProvisioning.Stage) throws -> Void = { _ in }

    static func native(machineDirectory: String, installedRelease: SignedReleaseEvidence, policy: AuthorityCodePolicy,
                       duringFirstRegistration: @escaping FirstRegistrationScope) -> Self {
        .init(owner: 0, installedRelease: installedRelease, policy: policy,
            openDirectory: { try ReleaseDestinationLease.acquire(path: machineDirectory) },
            openCustody: {
                try ProtectedSetupDirectory(anchor: "/", relativePath: String(machineDirectory.dropFirst()),
                    owner: 0, createIfMissing: false)
            }, validateStore: { try $0.validateStorageLease(nativeDirectory: machineDirectory) },
            duringFirstRegistration: duringFirstRegistration)
    }

    /// An account in the inventory without a registration counts as started, unless launchd shows that none of its jobs
    /// is loaded. `jobs` is nil for an account whose jobs are not known. The saved progress is not enough: Setup saves
    /// `jobsRegistered` only after both jobs, so an Authority can already run without it.
    static func selection(accountID: Data, registration: UpdateAdmissionRegistrationRecord?,
        jobs: [[InstalledAccountJobManifest]?],
        inspect: (InstalledAccountJobManifest) throws -> SetupServiceStatus.State) throws -> Selection {
        if let registration {
            return registration.accounts.contains { $0.accountID == accountID } ? .registered : .later(registration)
        }
        for account in jobs {
            guard let account else { return .startedWithoutRegistration }
            for job in account {
                switch try inspect(job) {
                case .notLoaded: continue
                case .starting, .running, .stopped, .conflicting: return .startedWithoutRegistration
                case .unknown: throw Failure.unknownServiceState
                }
            }
        }
        return .first
    }

    /// The caller holds the setup owner lock for the whole call, so no other Setup connection can begin work in between.
    /// `verifyInstalled` compares the installed release and the inventory with what Setup checked before the exclusive lock.
    func register(accountID: Data, selection: Selection, barrier: ReleaseActivityBarrier, held: [ReleaseActivityToken],
        withStore: ((PreparationIntentStore) throws -> Void) throws -> Void,
        verifyInstalled: @escaping (PreparationIntentStore) throws -> Void, verifyCurrent: @escaping () throws -> Void) throws {
        let previous: UpdateAdmissionRegistrationRecord?
        switch selection {
        case .registered: return
        case .startedWithoutRegistration:
            Self.logger.notice("Update admission registration: not available for services that already started")
            return
        case .first: previous = nil
        case .later(let value): previous = value
        }
        func exchange(_ body: (ReleaseDestinationLease, ReleaseActivityToken) throws -> Void) throws {
            try barrier.withExclusiveHandoff(of: held) { exclusive in
                let directory = try openDirectory()
                defer { directory.close() }
                try body(directory, exclusive)
            }
        }
        do {
            guard let previous else {
                return try duringFirstRegistration {
                    try exchange { directory, exclusive in
                        try registerFirst(directory: directory, exclusive: exclusive, withStore: withStore,
                            verifyInstalled: verifyInstalled, verifyCurrent: verifyCurrent)
                    }
                }
            }
            try exchange { directory, exclusive in
                try withStore { store in
                    try validateStore(store); try verifyInstalled(store)
                    _ = try UpdateAdmissionRegistrationProvisioning.prepareInLease(directory: directory, owner: owner,
                        macID: previous.macID, accountID: accountID, activity: exclusive, store: store,
                        installedRelease: installedRelease, policy: policy, replacing: previous,
                        openDirectory: openDirectory, verifyCurrent: verifyCurrent, didStage: didStageLater)
                    try verifyInstalled(store)
                }
            }
        } catch ReleaseActivityHandoffError.busy {
            Self.logger.notice("Update admission registration: busy")
            throw Failure.busy
        }
    }

    private func registerFirst(directory: ReleaseDestinationLease, exclusive: ReleaseActivityToken,
        withStore: ((PreparationIntentStore) throws -> Void) throws -> Void,
        verifyInstalled: @escaping (PreparationIntentStore) throws -> Void, verifyCurrent: @escaping () throws -> Void) throws {
        let custody = try openCustody()
        defer { custody.close() }
        do {
            try withStore { store in
                try validateStore(store); try verifyInstalled(store)
                _ = try UpdateAdmissionFirstRegistration.prepareInLease(directory: directory, custody: custody, owner: owner,
                    activity: exclusive, store: store, installedRelease: installedRelease, policy: policy,
                    verifyCurrent: verifyCurrent, didStage: didStageFirst)
                try verifyInstalled(store)
            }
        } catch {
            // Setup keeps running here, and its startup recovery runs only once. A saved intent would refuse all new work.
            // The failed store refuses more work, so recovery opens it again under the same exclusive lock.
            do {
                try withStore { store in
                    try validateStore(store)
                    let outcome = try UpdateAdmissionFirstRegistrationRecovery.recoverInLease(directory: directory,
                        custody: custody, owner: owner, activity: exclusive, store: store,
                        verifyHost: { try $0.compareRelease(installedRelease) })
                    if outcome == .recoveryRequired { Self.logger.error("Update admission registration: recovery-required") }
                }
            } catch { Self.logger.error("Update admission registration: recovery-failed") }
            throw error
        }
    }
}
