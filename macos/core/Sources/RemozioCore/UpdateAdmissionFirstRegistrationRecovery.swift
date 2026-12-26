import Darwin
import Foundation

/// Setup recovers only a retained first registration. Recovery never starts a new registration.
enum UpdateAdmissionFirstRegistrationRecovery {
    enum Outcome: Equatable { case absent, aborted, reconciled, recoveryRequired }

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
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        let machineDirectory = configuration.machineDirectory
        let token = try activity.acquireFirstUpdateAdmissionProvisioning()
        defer { token.close() }
        let directory = try ReleaseDestinationLease.acquire(path: machineDirectory)
        defer { directory.close() }
        let custody = try ProtectedSetupDirectory(anchor: "/", relativePath: String(machineDirectory.dropFirst()),
            owner: 0, createIfMissing: false)
        defer { custody.close() }
        let store = try PreparationIntentStore.open(directoryPath: machineDirectory, macID: configuration.macID)
        defer { try? store.close() }
        return try recoverInLease(directory: directory, custody: custody, owner: 0, activity: token, store: store, verifyHost: verifyHost)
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
            guard inventory.revision == intent.inventoryRevision, inventory.releaseDigest == intent.releaseDigest,
                  inventory.macID == registration.macID, inventory.installationID == registration.installationID,
                  inventory.accounts.map(\.accountID) == registration.accounts.map(\.accountID) else { return .recoveryRequired }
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
