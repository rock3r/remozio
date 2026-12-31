import SwiftUI
@testable import SetupPreviewSnapshots
import XCTest

@MainActor
final class PermissionGuideTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1500, height: 900)
    private let card = CGSize(width: 344, height: 300)

    func testThePanelStandsBesideSystemSettings() {
        let left = CGRect(x: 100, y: 200, width: 720, height: 600)
        XCTAssertEqual(PermissionGuide.frame(card, beside: left, in: screen), CGRect(x: 820, y: 350, width: 344, height: 300))
        let right = CGRect(x: 700, y: 200, width: 720, height: 600)
        XCTAssertEqual(PermissionGuide.frame(card, beside: right, in: screen)?.maxX, right.minX)
    }

    func testThePanelStaysOnTheScreen() throws {
        // Almost as wide as the screen: only the sidebar is covered.
        let wide = CGRect(x: 100, y: 0, width: 1300, height: 900)
        XCTAssertEqual(PermissionGuide.frame(card, beside: wide, in: screen)?.minX, screen.minX)
        for y in [-500.0, 0, 800] {
            let frame = try XCTUnwrap(PermissionGuide.frame(card, beside: CGRect(x: 100, y: y, width: 720, height: 600), in: screen))
            XCTAssertTrue(screen.contains(frame), "\(y)")
        }
        // A second screen can be left of the first one.
        let second = CGRect(x: -1500, y: 0, width: 1500, height: 900)
        XCTAssertTrue(second.contains(try XCTUnwrap(PermissionGuide.frame(card, beside: CGRect(x: -800, y: 100, width: 720, height: 600), in: second))))
    }

    func testThePanelNeverCoversThePasswordWindow() throws {
        let small = CGRect(x: 0, y: 0, width: 1024, height: 860)
        let settings = CGRect(x: 150, y: 100, width: 720, height: 650)
        let password = CGRect(x: 300, y: 350, width: 260, height: 300)
        XCTAssertTrue(try XCTUnwrap(PermissionGuide.frame(card, beside: settings, in: small)).intersects(password))
        let moved = try XCTUnwrap(PermissionGuide.frame(card, beside: settings, in: small, avoiding: [password]))
        XCTAssertFalse(moved.intersects(password))
        XCTAssertTrue(small.contains(moved))
        // With no free place, the panel hides until the other window closes.
        XCTAssertNil(PermissionGuide.frame(card, beside: settings, in: small, avoiding: [settings]))
        // A window elsewhere changes nothing.
        XCTAssertEqual(PermissionGuide.frame(card, beside: settings, in: screen, avoiding: [password]), PermissionGuide.frame(card, beside: settings, in: screen))
    }

    func testEveryGuideFitsBesideTheWindow() {
        for permission in MacPermission.allCases {
            let size = NSHostingView(rootView: PermissionGuideCard(permission: permission, allowed: false, close: {})).fittingSize
            XCTAssertEqual(size.width, 344)
            XCTAssertLessThan(size.height, 520, "\(permission)")
        }
    }
}
