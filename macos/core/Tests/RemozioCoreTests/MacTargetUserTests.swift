import XCTest
@testable import RemozioCore

final class MacTargetUserTests: XCTestCase {
    private func record(_ uid: String, _ name: String, full: String = "", hidden: String? = nil) -> MacTargetUser.Record {
        .init(uids: [uid], names: [name], fullNames: [full], hidden: hidden.map { [$0] } ?? [])
    }

    func testListsRootThenPeopleThenSystemUsers() {
        let users = MacTargetUser.list([record("70", "_www"), record("502", "sam", full: "Sam Lee"), record("0", "root"),
            record("501", "alex", full: "Alex Roy"), record("503", "builder", hidden: "1"), record("-2", "nobody"),
            record("600", "_helper")])
        XCTAssertEqual(users.map(\.name), ["root", "alex", "sam", "_helper", "_www", "builder", "nobody"])
        XCTAssertEqual(users.map(\.isSystem), [false, false, false, true, true, true, true])
        XCTAssertEqual(users.last?.uid, 4_294_967_294)
        XCTAssertEqual(users[1].fullName, "Alex Roy")
    }

    func testLeavesOutUsersWithoutOneUsableIDAndName() {
        let users = MacTargetUser.list([record("-1", "none"), record("4294967295", "none"), record("x", "text"),
            record("501", ""), .init(uids: ["501", "502"], names: ["two"], fullNames: [], hidden: []),
            record("510", "first"), record("510", "second")])
        XCTAssertEqual(users.map(\.name), ["root", "first"])
    }

    func testReadsTheUsersOfThisMac() async {
        let users = await MacTargetUser.current()
        XCTAssertEqual(users.first, .root)
        XCTAssertTrue(users.contains { $0.uid == getuid() })
        XCTAssertEqual(Set(users.map(\.uid)).count, users.count)
    }
}
