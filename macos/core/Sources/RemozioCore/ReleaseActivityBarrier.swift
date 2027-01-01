import Darwin
import Foundation

enum ReleaseActivityError: Error, Equatable { case busy }
/// Other work kept the shared lock for the whole wait. The caller still has its own shared references.
enum ReleaseActivityHandoffError: Error, Equatable { case busy }

/// Coordinates Root activity across independent processes. This does not authorize release activation.
/// Installed callers open the existing machine file. Only fresh storage provisioning creates it.
public final class ReleaseActivityBarrier: @unchecked Sendable {
    static let fileName = "activity.lock"
    private enum Mode { case shared, exclusive }
    private let lock = NSLock()
    private let directory: ReleaseDestinationLease
    private let owner: uid_t
    private let processID = getpid()
    private let baseline: Int32
    private var active: Int32 = -1
    private var mode: Mode?
    /// Each reference with the admission that it came from. A retained reference keeps the admission of its source.
    private var holders: [UUID: UUID] = [:]
    /// The references that wait until an exclusive handoff returns the shared lock to them.
    private var suspended: [UUID: UUID] = [:]
    private var retired = false

    public static func open(machineDirectory: String) throws -> ReleaseActivityBarrier {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        return try .init(directory: ReleaseDestinationLease.acquire(path: machineDirectory), owner: 0)
    }

    // Same-owner fixture seam. Production fixes both the directory ancestry and ownership to Root.
    init(directory: ReleaseDestinationLease, owner: uid_t) throws {
        self.directory = directory; self.owner = owner
        var opened: Int32 = -1
        do { baseline = try directory.withDirectory { parent in
            let fd = openat(parent, Self.fileName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw JournalLeaseError.system(errno) }
            opened = fd
            try Self.inspect(fd, parent: parent, owner: owner); return fd
        } } catch { if opened >= 0 { _ = Darwin.close(opened) }; throw error }
    }
    deinit {
        if active >= 0 { _ = Darwin.close(active) }
        _ = Darwin.close(baseline)
        directory.close()
    }

    func acquireShared() throws -> ReleaseActivityToken { try acquire(.shared) }
    /// For new work of Setup. The record is checked after the lock is taken: an update writes its record first and then
    /// waits for this lock, so it sees all work that passed the check.
    func acquireSetupWork() throws -> ReleaseActivityToken {
        let token = try acquireShared()
        do { try directory.withDirectory { try MachineUpdateRecord.requireAbsent(parent: $0) } }
        catch { token.close(); throw error }
        return token
    }
    // Only the verified Setup service uses this short read-only hold before it opens the recovery lane.
    func acquireSetupStartupInspection() throws -> ReleaseActivityToken { try acquire(.shared, uninstall: true) }
    // Only an uninstall-specific drain can take this exclusion with a retained uninstall record.
    func acquireUninstallExclusive() throws -> ReleaseActivityToken { try acquire(.exclusive, uninstall: true) }
    // A future installer must retain this token through its entire validated activation transaction.
    // Obtaining it alone does not establish that every release role participates in this barrier.
    func acquireExclusive() throws -> ReleaseActivityToken { try acquire(.exclusive) }

    /// First registration recovery still respects the uninstall fence.
    func acquireFirstUpdateAdmissionProvisioning() throws -> ReleaseActivityToken {
        try acquire(.exclusive, firstUpdateAdmission: true)
    }

    func validate() throws {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        try lock.withLock { try validateLocked() }
    }

    func uninstallActivityIdentity(in target: ReleaseDestinationLease) throws -> UpdateAdmissionLockIdentity {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        return try lock.withLock {
            try validateLocked()
            return try checkedIdentityLocked(in: target)
        }
    }

    /// Reads the current uninstall decision under the same fence as Setup publication.
    func isUninstalling(macID: Data) throws -> Bool {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        return try lock.withLock {
            try validateLocked()
            return try directory.withDirectory { parent in
                try UninstallDrainJournal.withFence(parent: parent, owner: owner, mode: LOCK_SH, allowAbsent: true) {
                    guard let record = try UninstallDrainJournal.read(anchor: directory.path, owner: owner) else {
                        try UninstallDrainJournal.requireAbsent(parent: parent)
                        return false
                    }
                    guard record.macID == macID else { throw UninstallDrainError.wrongInstallation }
                    return true
                }
            }
        }
    }

    private func acquire(_ requested: Mode, uninstall: Bool = false, firstUpdateAdmission: Bool = false) throws -> ReleaseActivityToken {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        return try lock.withLock {
            try validateLocked()
            // Exclusive tokens never share their ownership with a second caller, including this process.
            guard holders.isEmpty || (mode == .shared && requested == .shared) else { throw ReleaseActivityError.busy }
            if holders.isEmpty {
                try activateLocked(requested, uninstall: uninstall, firstUpdateAdmission: firstUpdateAdmission)
            } else if !uninstall {
                // An existing holder is not a new caller's permission to enter.
                try directory.withDirectory { try Self.requireNewWorkOpen($0, owner: owner) }
            }
            return issueLocked()
        }
    }

    private func issueLocked() -> ReleaseActivityToken {
        let id = UUID(); holders[id] = id
        return ReleaseActivityToken(barrier: self, id: id)
    }

    private func activateLocked(_ requested: Mode, uninstall: Bool = false, firstUpdateAdmission: Bool = false) throws {
        var opened: Int32 = -1
        let fd: Int32
        do { fd = try directory.withDirectory { parent in
            let fd = openat(parent, Self.fileName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw JournalLeaseError.system(errno) }
            opened = fd
            try Self.inspect(fd, parent: parent, owner: owner, matching: baseline)
            let operation = requested == .shared ? LOCK_SH : LOCK_EX
            guard flock(fd, operation | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw ReleaseActivityError.busy }
                throw JournalLeaseError.system(errno)
            }
            try Self.inspect(fd, parent: parent, owner: owner, matching: baseline)
            if !uninstall { try Self.requireNewWorkOpen(parent, owner: owner, firstUpdateAdmission: firstUpdateAdmission) }
            return fd
        } } catch { if opened >= 0 { _ = Darwin.close(opened) }; throw error }
        active = fd; mode = requested
    }

    /// Exchanges the caller's shared lock for the exclusive lock while `body` runs, and then takes the shared lock again.
    /// `tokens` names every admission that the caller holds. All references from these admissions are not valid during
    /// `body`, and the same references are valid again after it. Any other reference in this process, and any other
    /// process, keeps the exclusive lock away. The caller keeps its shared lock then, and waits up to one second.
    /// The shared lock must go first, because macOS cannot change a lock from shared to exclusive in one step. An
    /// uninstall can start in that moment. Then the references stay not valid, and the caller must stop.
    func withExclusiveHandoff<Value>(of tokens: [ReleaseActivityToken], attempts: Int = 20,
        wait: () -> Void = { usleep(50_000) }, _ body: (ReleaseActivityToken) throws -> Value) throws -> Value {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        var exclusive = try exchangeForExclusive(tokens)
        for _ in 1..<attempts where exclusive == nil {
            wait()
            exclusive = try exchangeForExclusive(tokens)
        }
        guard let exclusive else { throw ReleaseActivityHandoffError.busy }
        let result = Result { try body(exclusive) }
        let returned = Result { try lock.withLock {
            releaseLocked(exclusive.id)
            try returnSharedLocked()
        } }
        let value = try result.get()
        try returned.get()
        return value
    }

    private func exchangeForExclusive(_ tokens: [ReleaseActivityToken]) throws -> ReleaseActivityToken? {
        try lock.withLock {
            guard !tokens.isEmpty, mode == .shared, tokens.allSatisfy({ $0.belongs(to: self) && holders[$0.id] != nil }) else {
                throw JournalLeaseError.invalidated
            }
            try validateLocked()
            let admissions = Set(tokens.compactMap { holders[$0.id] })
            guard holders.values.allSatisfy(admissions.contains) else { return nil }
            suspended = holders; holders = [:]
            _ = Darwin.close(active); active = -1; mode = nil
            do {
                try activateLocked(.exclusive)
                return issueLocked()
            } catch {
                try returnSharedLocked()
                guard error as? ReleaseActivityError == .busy else { throw error }
                return nil
            }
        }
    }

    private func returnSharedLocked() throws {
        let returning = suspended
        suspended = [:]
        // A reference that closed during the handoff does not come back.
        guard !returning.isEmpty else { return }
        do {
            try validateLocked()
            guard holders.isEmpty else { throw JournalLeaseError.invalidated }
            try activateLocked(.shared)
        } catch ReleaseActivityError.busy { throw JournalLeaseError.invalidated }
        holders = returning
    }

    private static func requireNewWorkOpen(_ parent: Int32, owner: uid_t, firstUpdateAdmission: Bool = false) throws {
        do { try UninstallDrainJournal.requireOrdinaryAdmission(parent: parent, owner: owner) }
        catch UpdateAdmissionBarrierError.busy { throw ReleaseActivityError.busy }
        if !firstUpdateAdmission, try UpdateAdmissionFirstRegistrationIntent.isPresent(parent: parent) {
            throw ReleaseActivityError.busy
        }
    }

    fileprivate func retainShared(_ id: UUID) throws -> ReleaseActivityToken {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        return try lock.withLock {
            guard let admission = holders[id], mode == .shared else { throw JournalLeaseError.invalidated }
            try validateLocked()
            let next = UUID(); holders[next] = admission
            return ReleaseActivityToken(barrier: self, id: next)
        }
    }

    // Keep an independently closed copy until synchronous spawning has transferred the shared description.
    fileprivate func withSharedDescriptorForSpawn<Value>(_ id: UUID, _ body: (Int32) throws -> Value) throws -> Value {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        let copied = try lock.withLock {
            guard holders[id] != nil, mode == .shared, active >= 0 else { throw JournalLeaseError.invalidated }
            try validateLocked()
            let descriptor = fcntl(active, F_DUPFD_CLOEXEC, 32)
            guard descriptor >= 0 else { throw JournalLeaseError.system(errno) }; return descriptor
        }
        defer { _ = Darwin.close(copied) }
        return try body(copied)
    }

    /// Lends a separate read-only lock description. Its recipient cannot unlock the Root owner's description.
    fileprivate func withIndependentSharedDescriptor<Value>(_ id: UUID, _ body: (Int32) throws -> Value) throws -> Value {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        let borrowed = try lock.withLock {
            guard holders[id] != nil, mode == .shared, active >= 0 else { throw JournalLeaseError.invalidated }
            try validateLocked()
            var opened: Int32 = -1
            do {
                return try directory.withDirectory { parent in
                    let fd = openat(parent, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard fd >= 0 else { throw JournalLeaseError.system(errno) }
                    opened = fd
                    try Self.inspect(fd, parent: parent, owner: owner, matching: active)
                    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else {
                        if errno == EWOULDBLOCK { throw ReleaseActivityError.busy }
                        throw JournalLeaseError.system(errno)
                    }
                    try Self.inspect(fd, parent: parent, owner: owner, matching: active)
                    return fd
                }
            } catch {
                if opened >= 0 { _ = Darwin.close(opened) }
                throw error
            }
        }
        defer { _ = Darwin.close(borrowed) }
        return try body(borrowed)
    }
    fileprivate func validate(_ id: UUID) throws {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        try lock.withLock {
            guard holders[id] != nil else { throw JournalLeaseError.invalidated }
            try validateLocked()
        }
    }
    fileprivate func validateExclusive(_ id: UUID) throws {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        try lock.withLock {
            guard holders[id] != nil else { throw JournalLeaseError.invalidated }
            try validateLocked()
            guard mode == .exclusive else { throw ReleaseActivityError.busy }
        }
    }
    fileprivate func validateExclusive(_ id: UUID, in target: ReleaseDestinationLease) throws {
        try validate(id, in: target, expectedMode: .exclusive)
    }
    fileprivate func validateShared(_ id: UUID, in target: ReleaseDestinationLease) throws {
        try validate(id, in: target, expectedMode: .shared)
    }
    private func validate(_ id: UUID, in target: ReleaseDestinationLease, expectedMode: Mode) throws {
        guard getpid() == processID else { throw JournalLeaseError.unsafeMetadata }
        try lock.withLock {
            guard holders[id] != nil, mode == expectedMode else { throw JournalLeaseError.invalidated }
            try validateLocked()
            _ = try checkedIdentityLocked(in: target)
        }
    }

    private func checkedIdentityLocked(in target: ReleaseDestinationLease) throws -> UpdateAdmissionLockIdentity {
        try directory.withDirectory { heldDirectory in
            try target.withDirectory { targetDirectory in
                var held = stat(), named = stat()
                guard fstat(heldDirectory, &held) == 0, fstat(targetDirectory, &named) == 0 else {
                    throw JournalLeaseError.system(errno)
                }
                guard held.st_dev == named.st_dev, held.st_ino == named.st_ino else {
                    throw JournalLeaseError.identityChanged
                }
                try Self.inspect(baseline, parent: targetDirectory, owner: owner, matching: active >= 0 ? active : nil)
                return try .read(from: baseline)
            }
        }
    }
    /// Holds the exclusive kernel lock until `body` returns. Closing the lending token during `body` revokes its
    /// validation, but the lock stays held, so no side effect inside `body` can run after the lock is released.
    fileprivate func withExclusiveLoan<Value>(_ id: UUID, in target: ReleaseDestinationLease, _ body: () throws -> Value) throws -> Value {
        try validate(id, in: target, expectedMode: .exclusive)
        let loan = UUID()
        try lock.withLock {
            guard holders[id] != nil, mode == .exclusive else { throw JournalLeaseError.invalidated }
            holders[loan] = loan
        }
        defer { release(loan) }
        return try body()
    }
    fileprivate func release(_ id: UUID) {
        guard getpid() == processID else { return }
        lock.withLock { releaseLocked(id) }
    }
    private func releaseLocked(_ id: UUID) {
        suspended[id] = nil
        guard holders.removeValue(forKey: id) != nil, holders.isEmpty else { return }
        // Never LOCK_UN: a fork or dup shares the same open file description.
        _ = Darwin.close(active); active = -1; mode = nil
    }
    private func validateLocked() throws {
        guard !retired else { throw JournalLeaseError.invalidated }
        do {
            guard getuid() == owner, geteuid() == owner else { throw JournalLeaseError.unsafeMetadata }
            try directory.withDirectory { parent in
                try Self.inspect(baseline, parent: parent, owner: owner)
                if active >= 0 { try Self.inspect(active, parent: parent, owner: owner, matching: baseline) }
            }
        } catch {
            // Keep an existing kernel lock until its real owners finish cleanup, even after retirement.
            retired = true; throw error
        }
    }
    private static func inspect(_ fd: Int32, parent: Int32, owner: uid_t, matching: Int32? = nil) throws {
        var held = stat(), named = stat()
        guard fstat(fd, &held) == 0, fstatat(parent, fileName, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw JournalLeaseError.system(errno)
        }
        guard held.st_dev == named.st_dev, held.st_ino == named.st_ino, held.st_size == 0 else {
            throw JournalLeaseError.identityChanged
        }
        if let matching {
            var original = stat()
            guard fstat(matching, &original) == 0 else { throw JournalLeaseError.system(errno) }
            guard original.st_dev == held.st_dev, original.st_ino == held.st_ino else { throw JournalLeaseError.identityChanged }
        }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0, flags & FD_CLOEXEC != 0 else { throw JournalLeaseError.unsafeMetadata }
        try ProtectedStorageMetadata.validate(fd, held, directory: false, privateObject: true, owner: owner, ancestorOwner: owner)
    }
}

/// One independently releasable activity reference. Closing a token twice cannot release another owner.
final class ReleaseActivityToken: Sendable {
    private let barrier: ReleaseActivityBarrier
    fileprivate let id: UUID
    fileprivate init(barrier: ReleaseActivityBarrier, id: UUID) { self.barrier = barrier; self.id = id }
    fileprivate func belongs(to expected: ReleaseActivityBarrier) -> Bool { barrier === expected }
    func validate() throws { try barrier.validate(id) }
    func withSharedDescriptorForSpawn<Value>(_ body: (Int32) throws -> Value) throws -> Value {
        try barrier.withSharedDescriptorForSpawn(id, body)
    }
    func withIndependentSharedDescriptor<Value>(_ body: (Int32) throws -> Value) throws -> Value {
        try barrier.withIndependentSharedDescriptor(id, body)
    }
    // Continue only work that already owns a live shared reference.
    func retainShared() throws -> ReleaseActivityToken { try barrier.retainShared(id) }
    func validateExclusive() throws { try barrier.validateExclusive(id) }
    func validateExclusive(in directory: ReleaseDestinationLease) throws { try barrier.validateExclusive(id, in: directory) }
    func validateShared(in directory: ReleaseDestinationLease) throws { try barrier.validateShared(id, in: directory) }
    func withExclusiveLoan<Value>(in directory: ReleaseDestinationLease, _ body: () throws -> Value) throws -> Value {
        try barrier.withExclusiveLoan(id, in: directory, body)
    }
    func close() { barrier.release(id) }
    deinit { close() }
}
