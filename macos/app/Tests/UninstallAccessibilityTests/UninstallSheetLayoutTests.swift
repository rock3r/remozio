import AppKit
import SwiftUI
import XCTest
@testable import RemozioCore
@testable import SetupPreviewSnapshots

/// The sheet keeps its message, buttons and size while it checks again.
@MainActor
final class UninstallSheetLayoutTests: XCTestCase {
    private final class Setup: MacSetupRecoveryChannelDriver, Sendable {
        private let answer: Data
        init(_ answer: Data) { self.answer = answer }
        func activate(onClose: @escaping @Sendable () -> Void) {}
        func peer() throws -> XPCPeerCredentials { .init(processID: 45, userID: 0, auditSessionID: 55) }
        func close() {}
        func send(_ call: MacSetupRecoveryCall, reply: @escaping @Sendable (SetupClientReply) -> Void) { reply(.progress(answer)) }
    }

    func testACheckKeepsTheSizeOfTheSheet() async throws {
        let ready = try SetupUninstallWire.status(.inactive), denied = SetupUninstallWire.failure(.fullDiskAccessDenied)
        for (name, answer) in [("ready", ready), ("disk", denied)] {
            var waiting: [CheckedContinuation<Void, Never>] = []
            let controls = MacUninstallControls(openChannel: {
                await withCheckedContinuation { waiting.append($0) }
                return MacSetupRecoveryChannel(lane: .uninstall, driver: Setup(answer))
            }, makeAuthorization: { throw SetupUninstallReplyError.authorizationDenied })
            let host = NSHostingView(rootView: UninstallSheet(controls: controls).frame(width: 470).background(.background))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }

            func settle(_ step: String, _ condition: () -> Bool) async throws -> CGFloat {
                for _ in 0..<200 where !condition() {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(condition(), "\(name) \(step)")
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
            let first = Task { await controls.refresh() }
            let checking = try await settle("checking") { !waiting.isEmpty }
            XCTAssertTrue(controls.canCancel)
            waiting.removeFirst().resume()
            await first.value
            while let next = waiting.popLast() { next.resume() }
            let answered = try await settle("answered") { !controls.busy }
            XCTAssertEqual(checking, answered, accuracy: 1, name)

            let second = Task { await controls.refresh() }
            let again = try await settle("checking again") { !waiting.isEmpty }
            if answer == denied { XCTAssertEqual(controls.failure, .fullDiskAccessDenied) }
            XCTAssertEqual(again, answered, accuracy: 1, name)
            waiting.removeFirst().resume()
            await second.value
        }
    }
}
