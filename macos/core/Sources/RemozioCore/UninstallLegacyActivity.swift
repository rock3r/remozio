import Foundation

/// This boundary is available only while the installed store proves that update admission is absent.
final class UninstallLegacyActivity {
    let identity: UpdateAdmissionLockIdentity
    let activity: ReleaseActivityBarrier
    private let directory: ReleaseDestinationLease
    private let verifyStore: () throws -> Void

    init(activity: ReleaseActivityBarrier, directory: ReleaseDestinationLease, verifyStore: @escaping () throws -> Void) throws {
        self.activity = activity; self.directory = directory; self.verifyStore = verifyStore
        identity = try activity.uninstallActivityIdentity(in: directory)
        try validate()
    }

    func validate() throws {
        try verifyStore()
        try directory.withDirectory { parent in
            // Status answers "try again" for a busy lease. An open update is not damage.
            guard try !MachineUpdateRecord.isPresent(parent: parent) else { throw JournalLeaseError.busy }
            guard try !UpdateAdmissionFirstRegistrationIntent.isPresent(parent: parent),
                  try UninstallRecoveryFiles.named(parent, UpdateAdmissionBarrier.fileName) == nil,
                  try UninstallFinalizerJobAbsence.readDirectory(parent).allSatisfy({ !UpdateAdmissionScope.isAccountFileName($0) })
            else { throw UninstallDrainError.wrongInstallation }
        }
        guard try activity.uninstallActivityIdentity(in: directory) == identity else { throw JournalLeaseError.identityChanged }
    }

    func acquireQuiescence() throws -> ReleaseActivityToken? {
        let exclusive: ReleaseActivityToken
        do { exclusive = try activity.acquireUninstallExclusive() }
        catch ReleaseActivityError.busy { return nil }
        do {
            try exclusive.validateExclusive(in: directory)
            try validate()
            return exclusive
        } catch { exclusive.close(); throw error }
    }
}
