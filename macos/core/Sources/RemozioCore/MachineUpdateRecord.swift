import Darwin
import Foundation

/// What the update owner is about to do. The owner writes each phase before it takes the step, so the disk, and not
/// this record, says what happened. The record grants no lock, signature or activation authority.
struct MachineUpdateRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Phase: String, Codable, CaseIterable, Sendable {
        /// The checked copy is ready. Nothing else changed.
        case staged
        /// Closes admission and waits until no work is left.
        case closing
        /// Stops the services and turns them off.
        case stopping
        /// Exchanges the two apps.
        case swapping
        /// Starts the new services in health mode only.
        case checking
        /// Restores the old app and turns on the services that were on before.
        case goingBack
        /// The decision. From here the owner only goes forward.
        case saved
        /// Starts the new services normally.
        case starting
        /// Opens admission and deletes the old app.
        case done

        func allows(_ next: Self) -> Bool {
            switch (self, next) {
            case (.staged, .closing), (.closing, .stopping), (.stopping, .swapping), (.swapping, .checking),
                 (.checking, .saved), (.saved, .starting), (.starting, .done),
                 (.swapping, .goingBack), (.checking, .goingBack): true
            default: false
            }
        }

        /// The owner removes the record after it finished the update or undid it, and only when the disk shows that.
        /// Otherwise a missing record would hide a changed installation.
        func allowsRemoval(_ layout: MachineUpdateInterruption.Layout) -> Bool {
            switch self {
            case .staged, .closing, .stopping, .goingBack: layout == .old || layout == .oldOnly
            case .done: layout == .new || layout == .newOnly
            case .swapping, .checking, .saved, .starting: false
            }
        }

        fileprivate var namesServices: Bool { self != .staged && self != .closing }
    }

    struct Release: Codable, Equatable, Sendable {
        let digest: Data
        let generation: UInt64
        let bundle: UpdateAdmissionLockIdentity
    }

    struct Place: Codable, Equatable, Sendable {
        let parent: String
        let ancestry: [UpdateAdmissionLockIdentity]
        let name: String
    }

    struct Account: Codable, Equatable, Sendable {
        let accountID: Data
        let policyDigest: Data
    }

    struct Service: Codable, Equatable, Sendable {
        let label: String
        let role: UInt64
        let accountID: Data?
        /// The owner never turns on a service that was off before the update.
        let wasOn: Bool
    }

    static let fileName = "machine-update.json"
    static let formatName = "authority.machine-update-record"
    static let maximumBytes = ProtectedServiceConfiguration.maximumBytes
    static let version: UInt64 = 1

    let formatVersion: UInt64
    let attemptID: UUID
    let phase: Phase
    let macID: Data
    let installationID: Data
    let inventoryDigest: Data
    let registrationDigest: Data
    let accounts: [Account]
    let previous: Release
    let candidate: Release
    /// Where macOS starts the app, and where the staged copy is. After the exchange, the old app is in `prepared`.
    let installed: Place
    let prepared: Place
    /// Known from "stopping" on, because services can change until admission is closed.
    let services: [Service]?

    var description: String { "MachineUpdateRecord(redacted)" }
    var debugDescription: String { description }

    init(attemptID: UUID = UUID(), macID: Data, installationID: Data, inventoryDigest: Data, registrationDigest: Data,
         accounts: [Account], previous: Release, candidate: Release, installed: Place, prepared: Place) throws {
        formatVersion = Self.version; self.attemptID = attemptID; phase = .staged
        self.macID = macID; self.installationID = installationID
        self.inventoryDigest = inventoryDigest; self.registrationDigest = registrationDigest; self.accounts = accounts
        self.previous = previous; self.candidate = candidate; self.installed = installed; self.prepared = prepared
        services = nil
        try validate()
    }

    private init(_ record: Self, phase: Phase, services: [Service]?) {
        formatVersion = record.formatVersion; attemptID = record.attemptID; self.phase = phase
        macID = record.macID; installationID = record.installationID
        inventoryDigest = record.inventoryDigest; registrationDigest = record.registrationDigest; accounts = record.accounts
        previous = record.previous; candidate = record.candidate; installed = record.installed; prepared = record.prepared
        self.services = services
    }

    /// `services` is required for "stopping" and refused for every other phase.
    func advancing(to next: Phase, services selected: [Service]? = nil) throws -> Self {
        guard phase.allows(next), (next == .stopping) == (selected != nil) else {
            throw PreparationStoreError.invalidTransition
        }
        let value = Self(self, phase: next, services: selected ?? services)
        try value.validate()
        return value
    }

    private func validate() throws {
        func path(_ value: String) -> Bool {
            let parts = value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            return value.hasPrefix("/") && value.utf8.count < Int(PATH_MAX) && !parts.isEmpty
                && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) && $0.utf8.count <= 255 }
        }
        func place(_ value: Place) -> Bool {
            path(value.parent) && value.name.hasSuffix(".app") && value.name.utf8.count <= 255
                && !value.name.contains("/") && !value.name.utf8.contains(0)
                && (1...64).contains(value.ancestry.count) && value.ancestry.allSatisfy(\.isValid)
        }
        func release(_ value: Release) -> Bool { value.digest.count == 32 && value.generation > 0 && value.bundle.isValid }
        guard formatVersion == Self.version, macID.count == 16, installationID.count == 16,
              inventoryDigest.count == 32, registrationDigest.count == 32,
              (1...64).contains(accounts.count), Set(accounts.map(\.accountID)).count == accounts.count,
              accounts.allSatisfy({ $0.accountID.count == 16 && $0.policyDigest.count == 32 }),
              release(previous), release(candidate), previous.digest != candidate.digest,
              candidate.generation >= previous.generation, place(installed), place(prepared),
              // The exchange works only inside one volume.
              previous.bundle != candidate.bundle, previous.bundle.volumeUUID == candidate.bundle.volumeUUID,
              installed.parent != prepared.parent || installed.name != prepared.name,
              phase.namesServices == (services != nil) else { throw PreparationStoreError.corruptRecord }
        guard let services else { return }
        let known = Set(accounts.map(\.accountID))
        guard (1...256).contains(services.count), Set(services.map(\.label)).count == services.count,
              services.allSatisfy({ service in
                  !service.label.isEmpty && service.label.utf8.count <= 255 && !service.label.utf8.contains(0)
                      && AuthorityCodeRole(rawValue: service.role) != nil && service.accountID.map(known.contains) ?? true
              }) else { throw PreparationStoreError.corruptRecord }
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

    static var requirements: [RetainedReleaseFormat] { get throws {
        try [AuthorityCodeRole.authority, .setupController].map {
            try RetainedReleaseFormat(role: $0, name: formatName, readVersions: [version], writeVersions: [version])
        }
    } }

    /// After the exchange, the code of the new version reads this record. So a version that cannot read it is not installed.
    static func validateReaders(_ candidate: SignedReleaseEvidence, policy: AuthorityCodePolicy) throws {
        try ReleaseCompatibilityPreflight.validate(candidate, policy: policy,
            requirements: .init(formats: requirements, requests: []))
    }

    /// Any object with this name counts, so an unreadable record blocks the same work as a good one.
    static func isPresent(parent: Int32) throws -> Bool {
        var info = stat()
        if fstatat(parent, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw JournalLeaseError.system(errno) }
        return false
    }

    static func requireAbsent(parent: Int32) throws {
        guard try !isPresent(parent: parent) else { throw UpdateAdmissionBarrierError.busy }
    }
}
