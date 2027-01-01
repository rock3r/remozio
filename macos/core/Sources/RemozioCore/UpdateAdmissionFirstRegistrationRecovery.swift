import Darwin
import Foundation

/// Setup recovers only a retained first registration. Recovery never starts a new registration.
enum UpdateAdmissionFirstRegistrationRecovery {
    enum Outcome: Equatable { case absent, aborted, reconciled, repaired, recoveryRequired }

    static func isPending(machineDirectory: String) throws -> Bool {
        let directory = try ReleaseDestinationLease.acquire(path: machineDirectory)
        defer { directory.close() }
        return try isPending(in: directory)
    }

    static func isPending(in directory: ReleaseDestinationLease) throws -> Bool {
        try directory.withDirectory { try UpdateAdmissionFirstRegistrationIntent.isPresent(parent: $0) }
    }

    static func recoverAtStartup(configuration: AdministrativeSetupConfiguration, activity: ReleaseActivityBarrier,
        verifyHost: (InstallationInventory) throws -> Void) throws -> Outcome {
        try inRootLease(configuration: configuration, activity: activity) { directory, custody, token, store in
            try continueInLease(directory: directory, custody: custody, owner: 0, activity: token, store: store, verifyHost: verifyHost)
        }
    }

    static func inRootLease<Value>(configuration: AdministrativeSetupConfiguration, activity: ReleaseActivityBarrier,
        _ body: (ReleaseDestinationLease, ProtectedSetupDirectory, ReleaseActivityToken, PreparationIntentStore) throws -> Value) throws -> Value {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        let machineDirectory = configuration.machineDirectory
        let token = try acquireActivity(activity)
        defer { token.close() }
        let directory = try ReleaseDestinationLease.acquire(path: machineDirectory)
        defer { directory.close() }
        let custody = try ProtectedSetupDirectory(anchor: "/", relativePath: String(machineDirectory.dropFirst()),
            owner: 0, createIfMissing: false)
        defer { custody.close() }
        let store = try PreparationIntentStore.open(directoryPath: machineDirectory, macID: configuration.macID)
        defer { try? store.close() }
        return try body(directory, custody, token, store)
    }

    /// A repair that already started comes first. It ends with the normal recovery.
    static func continueInLease(directory: ReleaseDestinationLease, custody: ProtectedSetupDirectory, owner: uid_t,
        activity: ReleaseActivityToken, store: PreparationIntentStore, verifyHost: (InstallationInventory) throws -> Void) throws -> Outcome {
        guard try directory.withDirectory({ try UpdateAdmissionRepairRecord.isPresent(parent: $0) }) else {
            return try recoverInLease(directory: directory, custody: custody, owner: owner, activity: activity, store: store, verifyHost: verifyHost)
        }
        _ = try UpdateAdmissionRepair.resumeInLease(directory: directory, custody: custody, owner: owner, activity: activity,
            store: store, verifyHost: verifyHost)
        return .repaired
    }

    /// Another service takes the shared lock for a moment before the intent refuses it. Recovery runs only once per
    /// Setup start, so it waits up to one second for that service. No other process can keep the lock with an intent.
    static func acquireActivity(_ activity: ReleaseActivityBarrier, attempts: Int = 20,
        wait: () -> Void = { usleep(50_000) }) throws -> ReleaseActivityToken {
        for _ in 1..<attempts {
            do { return try activity.acquireFirstUpdateAdmissionProvisioning() }
            catch ReleaseActivityError.busy { wait() }
        }
        return try activity.acquireFirstUpdateAdmissionProvisioning()
    }

    static func recoverInLease(directory: ReleaseDestinationLease, custody: ProtectedSetupDirectory, owner: uid_t,
        activity: ReleaseActivityToken, store: PreparationIntentStore, verifyHost: (InstallationInventory) throws -> Void,
        didRemove: (UpdateAdmissionScope) throws -> Void = { _ in }) throws -> Outcome {
        guard getuid() == owner, geteuid() == owner else { throw UpdateAdmissionProvisioningError.invalidScope }
        try store.validateUpdateAdmissionDirectory(directory)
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
            let file = AdministrativeSetupPublication.File.firstUpdateAdmissionIntent
            guard let object = try UninstallRecoveryFiles.named(parent, file.name) else { return .absent }
            let bytes = try ProtectedServiceConfiguration.read(anchor: custody.path, relativePath: file.name, owner: owner)
            let intent = try UpdateAdmissionFirstRegistrationIntent.decode(bytes)
            let registration = try intent.checkedRegistration()
            let runtime = try store.retainedRuntimeCompatibilityInputs()
            guard runtime.schemaVersion == intent.sourceSchema || runtime.schemaVersion == 16,
                  let inventoryBytes = runtime.inventory else { return .recoveryRequired }
            let inventory = try InstallationInventory.decode(inventoryBytes, expectedMacID: runtime.macID)
            guard intent.matches(registration, inventory: inventory) else { return .recoveryRequired }
            func verifyIntent() throws {
                try verifyHost(inventory)
                try verifyBoundary()
                guard try UninstallRecoveryFiles.named(parent, file.name) == object else { throw JournalLeaseError.identityChanged }
                try AdministrativeSetupPublication.validateRetained(bytes, file: file, directory: custody, owner: owner, verify: verifyBoundary)
                guard try UninstallRecoveryFiles.named(parent, file.name) == object else { throw JournalLeaseError.identityChanged }
            }
            try verifyIntent()
            let outcome: Outcome
            if runtime.schemaVersion == 16 {
                guard try store.updateAdmissionRegistration() == registration else { return .recoveryRequired }
                try store.verifyCommittedFirstUpdateAdmissionRegistration(registration, directory: directory, inventory: inventory) { value in
                    try UpdateAdmissionFileProvisioning.validateFirstFiles(value, parent: parent, owner: owner,
                        publish: false, verify: verifyIntent)
                }
                outcome = .reconciled
            } else {
                try store.abortFirstUpdateAdmissionRegistration(directory: directory, intent: intent, inventory: inventory) { verifyUncommitted in
                    try UpdateAdmissionFileProvisioning.abortFirstFiles(registration, parent: parent, owner: owner, verify: {
                        try verifyUncommitted()
                        try verifyIntent()
                    }, didRemove: didRemove)
                }
                outcome = .aborted
            }
            try UninstallRecoveryFiles.remove(parent, file.name, expected: object, verify: verifyIntent)
            return outcome
        } }
    }
}
