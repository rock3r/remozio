import Foundation
import OpenDirectory

/// A user of this Mac that approved commands may run as. It only helps to choose, and grants nothing.
public struct MacTargetUser: Equatable, Identifiable, Sendable {
    public let uid: UInt32
    /// The short name, for example `root` or `postgres`.
    public let name: String
    public let fullName: String
    /// A user that macOS or an installed program made for its own work, not a person.
    public let isSystem: Bool
    public var id: UInt32 { uid }

    public init(uid: UInt32, name: String, fullName: String = "", isSystem: Bool = false) {
        self.uid = uid; self.name = name; self.fullName = fullName; self.isSystem = isSystem
    }
    public static let root = MacTargetUser(uid: 0, name: "root", fullName: "System Administrator")

    /// Root is always first, then the people, then the system users. Only root is left when the Mac does not answer.
    public static func current() async -> [MacTargetUser] {
        await Task.detached(priority: .userInitiated) { list((try? records()) ?? []) }.value
    }

    struct Record { let uids: [String], names: [String], fullNames: [String], hidden: [String] }

    static func list(_ records: [Record]) -> [MacTargetUser] {
        var seen: Set<UInt32> = [0]
        let users = records.compactMap { record -> MacTargetUser? in
            guard record.uids.count == 1, let uid = uid(record.uids[0]), let name = record.names.first, !name.isEmpty,
                  seen.insert(uid).inserted else { return nil }
            let hidden = ["1", "yes", "true"].contains(record.hidden.first?.lowercased() ?? "")
            return MacTargetUser(uid: uid, name: name, fullName: record.fullNames.first ?? "",
                isSystem: hidden || uid < 500 || uid > UInt32(Int32.max) || name.hasPrefix("_"))
        }
        func sorted(_ system: Bool) -> [MacTargetUser] {
            users.filter { $0.isSystem == system }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return [.root] + sorted(false) + sorted(true)
    }

    /// The directory writes the ID of `nobody` as -2. The largest value means "no user".
    private static func uid(_ text: String) -> UInt32? {
        guard let value = Int64(text), value >= Int64(Int32.min), value < Int64(UInt32.max), value != -1 else { return nil }
        return UInt32(truncatingIfNeeded: value)
    }

    private static func records() throws -> [Record] {
        let node = try ODNode(session: ODSession.default(), name: "/Local/Default")
        let hidden = "dsAttrTypeNative:IsHidden"
        let query = try ODQuery(node: node, forRecordTypes: kODRecordTypeUsers, attribute: nil,
            matchType: ODMatchType(kODMatchAny), queryValues: nil,
            returnAttributes: [kODAttributeTypeUniqueID, kODAttributeTypeRecordName, kODAttributeTypeFullName, hidden],
            maximumResults: 0)
        return (try query.resultsAllowingPartial(false) as? [ODRecord] ?? []).map { record in
            func strings(_ key: String) -> [String] { (try? record.values(forAttribute: key)) as? [String] ?? [] }
            return Record(uids: strings(kODAttributeTypeUniqueID), names: strings(kODAttributeTypeRecordName),
                fullNames: strings(kODAttributeTypeFullName), hidden: strings(hidden))
        }
    }
}
