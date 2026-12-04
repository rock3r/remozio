import Darwin
import Foundation
import XCTest
@testable import RemozioCore

final class UpdateAdmissionLockIdentityTests: XCTestCase {
    func testLocalFileCheckAllowsTheSamePersistentIdentityAfterDeviceRenumbering() throws {
        let identity = UpdateAdmissionLockIdentity(volumeUUID: UUID(), fileID: 91)
        var before = stat(), after = stat()
        before.st_dev = 16_777_232; before.st_ino = 91
        after.st_dev = 16_777_233; after.st_ino = 91

        try UpdateAdmissionLockIdentity.requireSameFile(before, before)
        try UpdateAdmissionLockIdentity.requireSameFile(after, after)
        XCTAssertThrowsError(try UpdateAdmissionLockIdentity.requireSameFile(before, after)) {
            XCTAssertEqual($0 as? JournalLeaseError, .identityChanged)
        }
        let retained = try JSONDecoder().decode(UpdateAdmissionLockIdentity.self, from: JSONEncoder().encode(identity))
        XCTAssertEqual(retained, UpdateAdmissionLockIdentity(volumeUUID: try XCTUnwrap(identity.volumeUUID), fileID: after.st_ino))
    }

    func testDifferentVolumeOrFileRefusesTheRetainedIdentity() {
        let retained = UpdateAdmissionLockIdentity(volumeUUID: UUID(), fileID: 91)
        XCTAssertNotEqual(retained, UpdateAdmissionLockIdentity(volumeUUID: UUID(), fileID: retained.fileID))
        XCTAssertNotEqual(retained, UpdateAdmissionLockIdentity(volumeUUID: retained.volumeUUID, fileID: 92))
    }

    func testMissingOrHistoricalIdentityCannotOpenAnAdmissionBarrier() throws {
        XCTAssertThrowsError(try UpdateAdmissionLockIdentity(volumeBytes: Data(repeating: 0, count: 16), fileID: 91))
        XCTAssertThrowsError(try UpdateAdmissionLockIdentity(volumeBytes: Data(repeating: 1, count: 15), fileID: 91))
        XCTAssertThrowsError(try UpdateAdmissionLockIdentity(volumeBytes: Data(repeating: 1, count: 16), fileID: 0))
        let historical = try JSONDecoder().decode(UpdateAdmissionLockIdentity.self,
            from: Data(#"{"device":16777232,"inode":91}"#.utf8))
        XCTAssertTrue(historical.isHistorical)
        XCTAssertFalse(historical.isValid)
        let fixture = try UpdateAdmissionTestFixture()
        for refused in [UpdateAdmissionLockIdentity(historicalDevice: 16_777_232, fileID: fixture.identity.fileID),
                        .init(volumeUUID: UUID(), fileID: fixture.identity.fileID)] {
            XCTAssertThrowsError(try fixture.open(expected: refused)) {
                XCTAssertEqual($0 as? JournalLeaseError, .identityChanged)
            }
        }
    }

    func testDescriptorIdentitySurvivesRenameButChangesForAReplacement() throws {
        let fixture = try UpdateAdmissionTestFixture()
        let path = fixture.path
        let original = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard original >= 0 else { throw JournalLeaseError.system(errno) }
        defer { _ = Darwin.close(original) }
        let identity = try UpdateAdmissionLockIdentity.read(from: original)
        XCTAssertTrue(identity.isValid)

        guard rename(path, path + ".previous") == 0 else { throw JournalLeaseError.system(errno) }
        let replacement = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard replacement >= 0 else { throw JournalLeaseError.system(errno) }
        defer { _ = Darwin.close(replacement) }
        XCTAssertEqual(try UpdateAdmissionLockIdentity.read(from: original), identity)
        let newIdentity = try UpdateAdmissionLockIdentity.read(from: replacement)
        XCTAssertEqual(newIdentity.volumeUUID, identity.volumeUUID)
        XCTAssertNotEqual(newIdentity.fileID, identity.fileID)
    }
}

extension UpdateAdmissionLockIdentity {
    init(testVolume: UInt8, fileID: UInt64) {
        self.init(volumeUUID: UUID(uuid: (testVolume, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)), fileID: fileID)
    }
}
