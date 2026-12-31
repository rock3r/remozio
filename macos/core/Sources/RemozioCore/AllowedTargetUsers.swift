import Foundation
import RemozioProtocol

/// The users that approved commands may run as, as Root reports them to the owner's app.
public struct AllowedTargetUsers: Equatable, Sendable {
    public enum Status: UInt64, Sendable {
        /// Nothing was asked to change.
        case current = 0
        case changed = 1
        /// The list is not the one that the app showed. Nothing changed.
        case stale = 2
        /// An added user does not exist on this Mac. Nothing changed.
        case unknownUser = 3
        /// An update or an uninstall has started. Nothing changed.
        case busy = 4
    }
    public let status: Status
    /// The list after the call, whatever its status.
    public let uids: Set<UInt32>

    public init(status: Status, uids: Set<UInt32>) { self.status = status; self.uids = uids }

    func encode() throws -> Data {
        try DeterministicCBOR.encode(.map([0: .unsigned(1), 1: .unsigned(status.rawValue), 2: Self.list(uids)]), limits: Self.limits)
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard case .map(let fields) = try DeterministicCBOR.decode(bytes, limits: limits), Set(fields.keys) == [0, 1, 2],
              fields[0] == .unsigned(1), case .unsigned(let raw) = fields[1], let status = Status(rawValue: raw) else {
            throw AuthorityPairingChannelError.invalidMessage
        }
        let result = Self(status: status, uids: try uids(fields[2]))
        guard try result.encode() == bytes else { throw AuthorityPairingChannelError.invalidMessage }
        return result
    }

    fileprivate static func list(_ uids: Set<UInt32>) -> CBORValue { .array(uids.sorted().map { .unsigned(UInt64($0)) }) }
    fileprivate static func uids(_ value: CBORValue?) throws -> Set<UInt32> {
        guard case .array(let values)? = value, values.count <= 64 else { throw AuthorityPairingChannelError.invalidMessage }
        return try Set(values.map {
            guard case .unsigned(let raw) = $0, let uid = UInt32(exactly: raw), uid < UInt32.max else {
                throw AuthorityPairingChannelError.invalidMessage
            }
            return uid
        })
    }
    fileprivate static var limits: CBORLimits { get throws { try .init(maxBytes: 2048, maxDepth: 2, maxItems: 160) } }
}

/// The owner's edit: the list that the app showed, and the list to use from now on.
struct AllowedTargetUsersChange: Equatable, Sendable {
    let shown: Set<UInt32>
    let new: Set<UInt32>

    init(shown: Set<UInt32>, new: Set<UInt32>) throws {
        guard (1...64).contains(new.count), !new.contains(UInt32.max), shown.count <= 64 else {
            throw AuthorityPairingChannelError.invalidMessage
        }
        self.shown = shown; self.new = new
    }

    func encode() throws -> Data {
        try DeterministicCBOR.encode(.map([0: .unsigned(1), 1: AllowedTargetUsers.list(shown), 2: AllowedTargetUsers.list(new)]),
            limits: AllowedTargetUsers.limits)
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard case .map(let fields) = try DeterministicCBOR.decode(bytes, limits: AllowedTargetUsers.limits),
              Set(fields.keys) == [0, 1, 2], fields[0] == .unsigned(1) else { throw AuthorityPairingChannelError.invalidMessage }
        let result = try Self(shown: AllowedTargetUsers.uids(fields[1]), new: AllowedTargetUsers.uids(fields[2]))
        guard try result.encode() == bytes else { throw AuthorityPairingChannelError.invalidMessage }
        return result
    }
}

/// The protected file with the current list. The request owner serializes every change.
struct AllowedTargetUserStore: Sendable {
    let read: @Sendable () throws -> CommandElevationPolicy
    /// Replaces the file in one step, and only if it still holds the expected policy.
    let replace: @Sendable (_ policy: CommandElevationPolicy, _ expected: CommandElevationPolicy) throws -> Void
    let userExists: @Sendable (UInt32) -> Bool

    init(read: @escaping @Sendable () throws -> CommandElevationPolicy,
         replace: @escaping @Sendable (CommandElevationPolicy, CommandElevationPolicy) throws -> Void,
         userExists: @escaping @Sendable (UInt32) -> Bool = { (try? CommandTargetResolver.resolve(uid: $0)) != nil }) {
        self.read = read; self.replace = replace; self.userExists = userExists
    }

    /// The path comes from Root's protected command configuration.
    init(path: String) throws {
        let location = URL(fileURLWithPath: path), directory = location.deletingLastPathComponent().path
        guard path.hasPrefix("/"), directory != "/",
              location.lastPathComponent == AdministrativeSetupPublication.File.elevationPolicy.name else {
            throw JournalLeaseError.invalidPath
        }
        self.init(read: { try CommandElevationPolicy.load(path: path) }, replace: { policy, expected in
            let parent = try ProtectedSetupDirectory(anchor: "/", relativePath: String(directory.dropFirst()), owner: 0,
                createIfMissing: false)
            defer { parent.close() }
            try AdministrativeSetupPublication.replaceElevationPolicy(policy, expected: expected, directory: parent, owner: 0)
        })
    }
}

extension ApprovalRequestCoordinator {
    /// Changes the list and ends each waiting request for a removed user.
    /// History comes first. A crash can leave an entry without a change, but never a new user without an entry.
    func changeAllowedTargetUsers(_ change: AllowedTargetUsersChange, store: AllowedTargetUserStore, now: AuthorityMoment,
                                  receiptTimeMs: UInt64?, verifyHost: (JournalTransaction) throws -> Void,
                                  recheckAdministrator: () throws -> Void) throws -> AllowedTargetUsers {
        let current = try store.read()
        guard current.macID == mac, current.accountID == account else { throw CommandElevationPolicyError.policyRejected }
        func unchanged(_ status: AllowedTargetUsers.Status) -> AllowedTargetUsers { .init(status: status, uids: current.allowedTargetUIDs) }

        guard try !isUninstalling() else { return unchanged(.busy) }
        let admission: UpdateAdmissionLease?
        do { admission = try acquireUpdateAdmission() }
        catch UpdateAdmissionBarrierError.busy { return unchanged(.busy) }
        defer { admission?.close() }

        guard current.allowedTargetUIDs == change.shown else { return unchanged(.stale) }
        guard change.new != change.shown else { return unchanged(.current) }
        guard change.new.subtracting(change.shown).allSatisfy(store.userExists) else { return unchanged(.unknownUser) }
        let next = try CommandElevationPolicy(macID: current.macID, accountID: current.accountID, callerUID: current.callerUID,
            allowedTargetUIDs: change.new, independentPolicyDisclosureAccepted: true)

        try recordAllowedTargetUsersChange(now: now, receiptTimeMs: receiptTimeMs, verifyHost: verifyHost,
            recheckAdministrator: recheckAdministrator)
        let replaced = Result { try store.replace(next, current) }
        // A failed replacement can still have changed the file, so the file decides which requests end.
        let installed = try store.read().allowedTargetUIDs
        try retireWaiting(outside: installed, now: now, receiptTimeMs: receiptTimeMs)
        try replaced.get()
        guard installed == change.new else { throw CommandElevationPolicyError.policyRejected }
        return .init(status: .changed, uids: installed)
    }
}
