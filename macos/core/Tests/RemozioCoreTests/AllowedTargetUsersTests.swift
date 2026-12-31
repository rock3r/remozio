import Foundation
import Synchronization
import XCTest
@testable import RemozioCore

/// An in-memory stand-in for the protected file with the current list.
final class AllowedTargetUserFixture: Sendable {
    enum Failure: Error { case beforeReplacement, afterReplacement }
    struct State: Sendable {
        var policy: CommandElevationPolicy
        var existing: Set<UInt32> = [0, 501, 502, geteuid()]
        var failure: Failure?
        var replacements = 0
    }
    let state: Mutex<State>

    init(mac: UInt8 = 1, account: UInt8 = 2, targets: Set<UInt32>) throws {
        state = Mutex(State(policy: try Self.policy(mac: mac, account: account, targets: targets)))
    }
    static func policy(mac: UInt8 = 1, account: UInt8 = 2, targets: Set<UInt32>) throws -> CommandElevationPolicy {
        try .init(macID: Data(repeating: mac, count: 16), accountID: Data(repeating: account, count: 16), callerUID: 501,
            allowedTargetUIDs: targets, independentPolicyDisclosureAccepted: true)
    }
    var targets: Set<UInt32> { state.withLock { $0.policy.allowedTargetUIDs } }
    var store: AllowedTargetUserStore {
        .init(read: { [self] in state.withLock { $0.policy } }, replace: { [self] policy, expected in
            try state.withLock {
                XCTAssertEqual($0.policy.canonicalBytes, expected.canonicalBytes)
                if $0.failure == .beforeReplacement { throw Failure.beforeReplacement }
                $0.policy = policy; $0.replacements += 1
                if $0.failure == .afterReplacement { throw Failure.afterReplacement }
            }
        }, userExists: { [self] uid in state.withLock { $0.existing.contains(uid) } })
    }
}

final class AllowedTargetUsersTests: XCTestCase {
    func testMessagesRoundTripAndRefuseOtherForms() throws {
        let change = try AllowedTargetUsersChange(shown: [0], new: [0, 502])
        XCTAssertEqual(try AllowedTargetUsersChange.decode(change.encode()), change)
        let everyone = Set((0..<64).map { UInt32.max - 1 - $0 })
        let full = try AllowedTargetUsersChange(shown: everyone, new: everyone)
        XCTAssertEqual(try AllowedTargetUsersChange.decode(full.encode()), full)
        for status in [AllowedTargetUsers.Status.current, .changed, .stale, .unknownUser, .busy] {
            let reply = AllowedTargetUsers(status: status, uids: everyone)
            XCTAssertEqual(try AllowedTargetUsers.decode(reply.encode()), reply)
        }
        XCTAssertThrowsError(try AllowedTargetUsersChange.decode(change.encode() + Data([0])))
        XCTAssertThrowsError(try AllowedTargetUsersChange.decode(AllowedTargetUsers(status: .current, uids: []).encode()))
        XCTAssertThrowsError(try AllowedTargetUsers.decode(change.encode()))
        XCTAssertThrowsError(try AllowedTargetUsers.decode(Data()))
    }

    func testAListNeedsOneToSixtyFourRealUsers() {
        XCTAssertThrowsError(try AllowedTargetUsersChange(shown: [0], new: []))
        XCTAssertThrowsError(try AllowedTargetUsersChange(shown: [0], new: [UInt32.max]))
        XCTAssertThrowsError(try AllowedTargetUsersChange(shown: [0], new: Set(0..<65)))
        XCTAssertNoThrow(try AllowedTargetUsersChange(shown: [], new: Set(0..<64)))
    }

    func testTheStoreAcceptsOnlyThePolicyFileOfAProtectedDirectory() {
        XCTAssertNoThrow(try AllowedTargetUserStore(path: "/Library/Example/command-policy.cbor"))
        for path in ["command-policy.cbor", "/command-policy.cbor", "/Library/Example/other.cbor"] {
            XCTAssertThrowsError(try AllowedTargetUserStore(path: path), path)
        }
    }
}
