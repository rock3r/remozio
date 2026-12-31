import AppKit
import RemozioCore
@testable import SetupPreviewSnapshots
import SwiftUI
import XCTest

@MainActor
final class SettingsTests: XCTestCase {
    private let address = "https://push-relay.example.com"
    private func relay(_ status: PushRelayControlReply.Status, unanswered: Bool = false) -> PushRelayDisplay {
        .init(reply: SampleModel.relayReply(status, endpoint: status == .notConfigured ? nil : address), unanswered: unanswered)
    }

    func testTheRelayRowNamesAWorkingRelayAndMarksOnlyProblems() {
        XCTAssertEqual(relay(.ready).summary, "push-relay.example.com")
        let calm: [PushRelayControlReply.Status] = [.notConfigured, .checking, .ready]
        let problems: [PushRelayControlReply.Status] = [.macNotAllowed, .relayMisconfigured, .clockRejected, .unreachable, .invalidURL, .requestRefused, .accessRefused]
        for status in calm { XCTAssertFalse(relay(status).needsAttention, "\(status)") }
        for status in problems {
            XCTAssertTrue(relay(status).needsAttention, "\(status)")
            XCTAssertNotNil(relay(status).status, "\(status)")
            XCTAssertFalse(relay(status).summary.isEmpty, "\(status)")
        }
        XCTAssertTrue(relay(.checking, unanswered: true).needsAttention)
        XCTAssertFalse(PushRelayDisplay(notSetUp: true).needsAttention)
    }

    func testTheSheetSaysProtectedOnlyWhenTheRelayConfirmsIt() {
        func display(_ status: PushRelayControlReply.Status, token: Bool = true, allowsPhones: Bool = false) -> PushRelayDisplay {
            .init(reply: SampleModel.relayReply(status, endpoint: address, token: token, allowsPhones: allowsPhones))
        }
        let ready = display(.ready, allowsPhones: true), waiting = display(.ready)
        XCTAssertNotEqual(ready.accessStatus, waiting.accessStatus)
        XCTAssertFalse(ready.waitsForAccess)
        XCTAssertTrue(waiting.waitsForAccess)
        XCTAssertTrue(display(.accessRefused).waitsForAccess)
        XCTAssertFalse(display(.ready, token: false).waitsForAccess, "Push alone needs no Access")
        XCTAssertNotEqual(display(.accessRefused).status, display(.accessRefused, token: false).status)
    }

    func testTheSheetShowsTheCommandWhileTheRelayDoesNotAllowThisMac() {
        XCTAssertNotNil(relay(.macNotAllowed).allowCommand)
        XCTAssertNotNil(relay(.checking, unanswered: true).allowCommand)
        XCTAssertNil(relay(.checking).allowCommand)
        XCTAssertNil(relay(.ready).allowCommand)
        XCTAssertNil(PushRelayDisplay(notSetUp: true).allowCommand)
    }

    func testOpenAtLoginSaysOnlyWhatTheSwitchCannotSay() {
        for state in [MacLoginItemState.enabled, .notRegistered] { XCTAssertNil(LoginItemDisplay(state: state).problem) }
        for state in [MacLoginItemState.requiresApproval, .notFound] { XCTAssertNotNil(LoginItemDisplay(state: state).problem) }
        XCTAssertNotNil(LoginItemDisplay(state: .notRegistered, failed: true).problem)
    }

    func testTheAllowedUsersAreShownByNameAndAMissingUserCanBeRemoved() async {
        let controls = SampleAllowedUsers.controls(uids: [0, 777])
        XCTAssertNil(controls.uids)
        await controls.refresh(); controls.beginEditing()
        XCTAssertEqual(controls.summary, "root, user ID 777")
        XCTAssertEqual(controls.choices.last, .init(uid: 777, name: "user ID 777"))
        XCTAssertFalse(controls.canSave, "Nothing changed")
        controls.selection = []
        XCTAssertFalse(controls.canSave, "The list needs a user")
        controls.selection = [0]
        XCTAssertTrue(controls.removesUsers)
        let saved = await controls.save()
        XCTAssertTrue(saved); XCTAssertEqual(controls.uids, [0]); XCTAssertNil(controls.notice)
    }

    func testARefusedChangeKeepsTheSheetOpenAndSaysWhy() async {
        for (answer, notice) in [(AllowedTargetUsers.Status.stale, AllowedUsersControls.Notice.changedMeanwhile), (.unknownUser, .unknownUser), (.busy, .busy)] {
            let controls = SampleAllowedUsers.controls(answer: answer)
            await controls.refresh(); controls.beginEditing()
            controls.selection = [0, 502]
            let saved = await controls.save()
            XCTAssertFalse(saved); XCTAssertEqual(controls.notice, notice); XCTAssertEqual(controls.uids, [0, 501])
            // After a change by someone else, the sheet shows the list of this Mac again.
            XCTAssertEqual(controls.selection, answer == .stale ? [0, 501] : [0, 502])
        }
    }

    func testALostAnswerReadsTheListAndACancelledPasswordSaysNothing() async {
        actor Channel: AllowedUsersChannel {
            let error: any Error, changes: Bool
            var uids: Set<UInt32> = [0]
            init(_ error: any Error, changes: Bool) { self.error = error; self.changes = changes }
            func open() {}
            func allowedTargetUsers() -> AllowedTargetUsers { .init(status: .current, uids: uids) }
            func changeAllowedTargetUsers(from shown: Set<UInt32>, to new: Set<UInt32>) throws -> AllowedTargetUsers {
                if changes { uids = new }
                throw error
            }
            nonisolated func abort() {}
        }
        let lost = AuthorityPairingChannelError.closed
        for (channel, expected, notice) in [(Channel(lost, changes: true), true, nil), (Channel(lost, changes: false), false, .failed),
                (Channel(SetupAdministratorAuthorizationError.cancelled, changes: false), false, nil)] as [(Channel, Bool, AllowedUsersControls.Notice?)] {
            let controls = AllowedUsersControls(openChannel: { channel }, readUsers: { SampleAllowedUsers.users })
            await controls.refresh(); controls.beginEditing()
            controls.selection = [0, 501]
            let saved = await controls.save()
            XCTAssertEqual(saved, expected); XCTAssertEqual(controls.notice, notice)
        }
    }

    func testTheOwnerCanSaveAgainAfterTheServiceWasAway() async {
        actor Channel: AllowedUsersChannel {
            var uids: Set<UInt32> = [0], away = false
            func set(away: Bool) { self.away = away }
            func set(uids: Set<UInt32>) { self.uids = uids }
            func open() throws { if away { throw AuthorityPairingChannelError.closed } }
            func allowedTargetUsers() -> AllowedTargetUsers { .init(status: .current, uids: uids) }
            func changeAllowedTargetUsers(from shown: Set<UInt32>, to new: Set<UInt32>) -> AllowedTargetUsers {
                guard shown == uids else { return .init(status: .stale, uids: uids) }
                uids = new
                return .init(status: .changed, uids: uids)
            }
            nonisolated func abort() {}
        }
        let channel = Channel()
        let controls = AllowedUsersControls(openChannel: { channel }, readUsers: { SampleAllowedUsers.users })
        await controls.refresh(); controls.beginEditing()
        controls.selection = [0, 501]
        await channel.set(away: true)
        var saved = await controls.save()
        XCTAssertFalse(saved); XCTAssertEqual(controls.list, .failed); XCTAssertEqual(controls.notice, .failed)
        XCTAssertTrue(controls.canSave, "The sheet asks to try again")
        await channel.set(away: false)
        saved = await controls.save()
        XCTAssertTrue(saved); XCTAssertEqual(controls.uids, [0, 501])

        // A read that ends while the sheet is open must not hide a change from someone else.
        controls.beginEditing(); controls.selection = [501]
        await channel.set(uids: [0, 502])
        await controls.refresh()
        saved = await controls.save()
        XCTAssertFalse(saved); XCTAssertEqual(controls.notice, .changedMeanwhile); XCTAssertEqual(controls.selection, [0, 502])
    }

    func testAMacWithoutSetupShowsNoRowAndAFailureIsNamed() async {
        let missing = AllowedUsersControls(openChannel: { nil }, readUsers: { [] })
        await missing.refresh()
        XCTAssertEqual(missing.list, .notSetUp)
        let failing = AllowedUsersControls(openChannel: { throw AuthorityPairingChannelError.closed }, readUsers: { [] })
        await failing.refresh()
        XCTAssertEqual(failing.list, .failed); XCTAssertFalse(failing.canSave)
    }

    func testTheWholeWindowFitsWithoutScrollingInItsTallestState() async {
        let users = SampleAllowedUsers.controls(uids: Set(500..<540))
        await users.refresh()
        let window = Form {
            GeneralSettingsSection(showsMenuBarItem: .constant(true), login: .init(state: .requiresApproval), setLogin: { _ in }, openLoginItems: {})
            PresenceSettingsSection(display: .init(mode: .automatic, detail: "Remozio cannot tell if you are at this Mac. You can choose where requests go."), setMode: { _ in })
            AllowedUsersSettingsRow(controls: users, open: {})
            PushRelaySettingsRow(display: relay(.unreachable), open: {})
            UninstallSettingsSection(terminate: { _ in })
        }.settingsWindow()
        let size = NSHostingView(rootView: window).fittingSize
        XCTAssertEqual(size.width, 480)
        XCTAssertGreaterThan(size.height, 300)
        // The smallest MacBook screen setting leaves about 600 points for a window.
        XCTAssertLessThan(size.height, 600)
    }

    func testASheetThatGrowsMovesItsWindowUpAndStaysOnTheScreen() throws {
        let area = CGRect(x: 0, y: 60, width: 1024, height: 800)
        let window = CGRect(x: 300, y: 400, width: 420, height: 180)
        XCTAssertNil(SheetPlacement.windowBottom(window, titleHeight: 52, sheetHeight: 350, in: area))
        let bottom = try XCTUnwrap(SheetPlacement.windowBottom(window, titleHeight: 52, sheetHeight: 600, in: area))
        XCTAssertEqual(bottom + window.height - 52 - 600, area.minY)
        // The title bar never leaves the screen, also when the sheet is too high.
        XCTAssertEqual(SheetPlacement.windowBottom(window, titleHeight: 52, sheetHeight: 900, in: area), area.maxY - window.height)
        XCTAssertEqual(SheetPlacement.scrollHeight(620, screenHeight: 800), 600)
        XCTAssertEqual(SheetPlacement.scrollHeight(620, screenHeight: 1400), 620)
        XCTAssertEqual(SheetPlacement.scrollHeight(620, screenHeight: 550), 350)
    }

    func testARealWindowMovesWhenItsSheetGrows() throws {
        let area = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let window = NSWindow(contentRect: CGRect(x: area.midX, y: area.minY + 250, width: 420, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView: Color.clear.frame(minWidth: 300, minHeight: 100).keepsSheetOnScreen())
        window.orderFront(nil)
        window.beginSheet(sheet)
        defer { window.endSheet(sheet); window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let before = window.frame.minY
        sheet.setContentSize(CGSize(width: 300, height: 550))
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertGreaterThan(window.frame.minY, before)
        XCTAssertGreaterThanOrEqual(sheet.frame.minY, area.minY - 1)
    }
}
