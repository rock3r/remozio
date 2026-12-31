import AppKit
import RemozioCore
import SwiftUI

extension View {
    /// The window is as high as its content, so nothing scrolls and Uninstall is always visible.
    func settingsWindow() -> some View {
        formStyle(.grouped).scrollDisabled(true).frame(width: 480).fixedSize(horizontal: false, vertical: true)
    }
}

/// Keeps the buttons of a sheet on the screen. A sheet hangs from its window, so a sheet that grows can pass the screen edge.
enum SheetPlacement {
    /// The part of a sheet that scrolls leaves space for the title bar above the sheet and for the buttons below.
    @MainActor static func scrollHeight(_ ideal: CGFloat) -> CGFloat {
        scrollHeight(ideal, screenHeight: (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.height ?? .infinity)
    }

    static func scrollHeight(_ ideal: CGFloat, screenHeight: CGFloat) -> CGFloat { max(200, min(ideal, screenHeight - 200)) }

    /// The new bottom edge of the window, or nil when the sheet already fits. `titleHeight` is the part above the sheet.
    static func windowBottom(_ window: CGRect, titleHeight: CGFloat, sheetHeight: CGFloat, in area: CGRect) -> CGFloat? {
        let missing = area.minY - (window.maxY - titleHeight - sheetHeight)
        let bottom = min(window.minY + missing, area.maxY - window.height)
        return missing > 0 && bottom > window.minY ? bottom : nil
    }
}

extension View {
    /// Moves the window up when this sheet opens or grows below the screen edge.
    func keepsSheetOnScreen() -> some View { background(SheetPlacementView()) }
}

private struct SheetPlacementView: NSViewRepresentable {
    func makeNSView(context: Context) -> PlacingView { PlacingView() }
    func updateNSView(_ view: PlacingView, context: Context) {}

    final class PlacingView: NSView {
        private var opened = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            opened = false
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSWindow.didResizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(open), name: NSWindow.didBecomeKeyNotification, object: window)
        }

        /// Later the user can drag the window anywhere, and coming back to the app must not move it.
        @objc private func open() {
            guard !opened else { return }
            opened = true
            place()
        }

        @objc private func place() {
            guard let window, let parent = window.sheetParent, let area = parent.screen?.visibleFrame,
                  let bottom = SheetPlacement.windowBottom(parent.frame, titleHeight: parent.frame.height - parent.contentLayoutRect.height,
                      sheetHeight: window.frame.height, in: area) else { return }
            parent.setFrameOrigin(CGPoint(x: parent.frame.minX, y: bottom))
        }
    }
}

struct LoginItemDisplay {
    var state: MacLoginItemState
    var changing = false
    var failed = false

    /// The switch says whether the login item is on. This text appears only when that is not the whole answer.
    var problem: LocalizedStringKey? {
        if state == .requiresApproval { return "macOS needs your approval in System Settings first." }
        if failed { return "macOS did not change this setting. Try again." }
        switch state {
        case .notFound: return "macOS cannot find Remozio’s login item. Open Remozio from the Applications folder."
        case .notRegistered, .enabled, .requiresApproval, .unknown: return nil
        }
    }
}

extension MacLoginItemControls {
    var display: LoginItemDisplay { .init(state: state, changing: changing, failed: notice != nil) }
}

struct GeneralSettingsSection: View {
    @Binding var showsMenuBarItem: Bool
    let login: LoginItemDisplay
    let setLogin: @MainActor (Bool) async -> Void
    let openLoginItems: @MainActor () -> Void

    var body: some View {
        Section {
            Toggle("Show in menu bar", isOn: $showsMenuBarItem)
            Toggle(isOn: Binding(get: { login.state.registered }, set: { enabled in Task { await setLogin(enabled) } })) {
                Text("Open at login")
                if let problem = login.problem { Text(problem) }
            }
            .disabled(login.changing)
            if login.state == .requiresApproval {
                HStack { Spacer(); Button("Open System Settings", action: openLoginItems) }
            }
        }
    }
}
