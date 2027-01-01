import Darwin
import Foundation

/// Reads and writes the one update record in the machine folder. The caller holds the machine store lease and a closed
/// boundary for every change, so no writer of the store can run at the same time. Nothing in production creates a record yet.
struct MachineUpdateJournal {
    let directory: ProtectedSetupDirectory
    let owner: uid_t

    private static let file = AdministrativeSetupPublication.File.machineUpdate

    func read() throws -> MachineUpdateRecord? {
        try ProtectedServiceConfiguration.readOptionalPrivate(anchor: directory.path,
            relativePath: MachineUpdateRecord.fileName, owner: owner).map(MachineUpdateRecord.decode)
    }

    /// An uninstall, a first registration and an update exclude each other.
    func create(_ record: MachineUpdateRecord, verify: () throws -> Void = {},
                didStage: (AdministrativeSetupPublication.Stage) throws -> Void = { _ in }) throws {
        guard record.phase == .staged else { throw PreparationStoreError.invalidTransition }
        try directory.withDirectory { parent in
            _ = try AdministrativeSetupPublication.publish(record.encoded, file: Self.file, directory: directory, owner: owner,
                verify: {
                    try verify()
                    try UninstallDrainJournal.requireAbsent(parent: parent)
                    guard try !UpdateAdmissionFirstRegistrationIntent.isPresent(parent: parent) else {
                        throw UpdateAdmissionBarrierError.busy
                    }
                }, didStage: didStage)
        }
    }

    /// Returns only after the new phase is durable. The caller takes the step after that.
    func advance(_ record: MachineUpdateRecord, to phase: MachineUpdateRecord.Phase,
                 services: [MachineUpdateRecord.Service]? = nil, verify: () throws -> Void = {},
                 didStage: (AdministrativeSetupPublication.Stage) throws -> Void = { _ in }) throws -> MachineUpdateRecord {
        let next = try record.advancing(to: phase, services: services)
        try AdministrativeSetupPublication.replaceMachineUpdate(next, expected: record, directory: directory, owner: owner,
            verify: verify, didStage: didStage)
        return next
    }

    /// Opens normal work again. A retry after the file is gone only repeats the folder flush.
    /// `layout` must read the disk each time. It is checked again directly before the file is deleted.
    func remove(_ record: MachineUpdateRecord, layout: () throws -> MachineUpdateInterruption.Layout,
                verify verifyOwner: () throws -> Void = {}) throws {
        func verify() throws {
            try verifyOwner()
            guard try record.phase.allowsRemoval(layout()) else { throw PreparationStoreError.invalidTransition }
        }
        try verify()
        guard getuid() == owner, geteuid() == owner else { throw JournalLeaseError.unsafeMetadata }
        let bytes = try record.encoded
        try directory.withDirectory { parent in
            guard let object = try UninstallRecoveryFiles.named(parent, MachineUpdateRecord.fileName) else {
                try verify()
                guard fsync(parent) == 0 else { throw JournalLeaseError.system(errno) }
                return
            }
            try UninstallRecoveryFiles.remove(parent, MachineUpdateRecord.fileName, expected: object) {
                try verify()
                try AdministrativeSetupPublication.validateRetained(bytes, file: Self.file, directory: directory, owner: owner)
            }
        }
    }
}
