import Darwin
import Foundation

/// Names the files that a repair sets aside. It stays until the repair is complete, so Setup can continue after an interruption.
struct UpdateAdmissionRepairRecord: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let name: String
        let object: UninstallRecoveryFiles.Object
    }

    static let fileName = "update-admission-repair.json"
    static let maximumBytes = 49_152

    let folder: UUID
    let sourceSchema: Int64
    let inventoryRevision: Data
    let releaseDigest: Data
    /// In the order of the moves. A first registration intent comes last, because it keeps normal work closed.
    let entries: [Entry]

    init(folder: UUID, schema: Int64, inventory: InstallationInventory, entries: [Entry]) throws {
        self.folder = folder
        sourceSchema = schema
        inventoryRevision = inventory.revision
        releaseDigest = inventory.releaseDigest
        self.entries = entries
        try validate()
    }

    var folderName: String { "set-aside-" + folder.uuidString }

    func matches(schema: Int64, inventory: InstallationInventory) -> Bool {
        sourceSchema == schema && inventoryRevision == inventory.revision && releaseDigest == inventory.releaseDigest
    }

    private func validate() throws {
        let names = entries.map(\.name)
        guard (6...14).contains(sourceSchema), inventoryRevision.count == 16, releaseDigest.count == 32, !entries.isEmpty,
              Set(names).count == names.count, names.dropLast().allSatisfy(Self.isLockName),
              Self.isLockName(names[names.count - 1]) || names.last == UpdateAdmissionFirstRegistrationIntent.fileName else {
            throw PreparationStoreError.corruptRecord
        }
    }

    /// Every lock name that blocks a first registration or an uninstall, and the staged files of a first registration.
    static func isLockName(_ name: String) -> Bool {
        name == UpdateAdmissionBarrier.fileName || UpdateAdmissionScope.isAccountFileName(name)
            || UpdateAdmissionFileProvisioning.isFirstStagingName(name)
    }

    var encoded: Data { get throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw PreparationStoreError.corruptRecord }
        return data
    } }

    static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maximumBytes else { throw PreparationStoreError.corruptRecord }
        let record: Self
        do { record = try JSONDecoder().decode(Self.self, from: data) }
        catch { throw PreparationStoreError.corruptRecord }
        guard try record.encoded == data else { throw PreparationStoreError.corruptRecord }
        return record
    }

    static func isPresent(parent: Int32) throws -> Bool {
        var info = stat()
        if fstatat(parent, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw JournalLeaseError.system(errno) }
        return false
    }
}
