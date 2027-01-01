import AppKit
import Observation
import OSLog
import RemozioCore
import SwiftUI

private enum UninstallUI {
    static let log = Logger(subsystem: "dev.sebastiano.remozio", category: "uninstall-lane")
    static let settingsButton = "uninstall.settings.open"
    static let confirmButton = "uninstall.sheet.confirm"
}

/// The one uninstall that this app can show. Settings starts it, and the main window can finish an earlier one.
@MainActor @Observable
final class UninstallFlow {
    enum Host { case settings, mainWindow }

    let unfinished: MacUnfinishedUninstall
    fileprivate(set) var showing = false
    fileprivate(set) var host: Host?
    fileprivate(set) var controls: MacUninstallControls?
    fileprivate(set) var windowNumber: Int?

    init(unfinished: MacUnfinishedUninstall = MacUnfinishedUninstall()) { self.unfinished = unfinished }

    /// An uninstall has already removed parts of Remozio, so a setup cannot start before it ends.
    var allowsSetup: Bool { !showing && !unfinished.found }

    fileprivate var removalCompleted: Bool {
        if case .completed? = controls?.removalResult { true } else { false }
    }

    /// Two sheets would work on the same uninstall, so a second one never opens.
    func open(from host: Host, controls: MacUninstallControls = MacUninstallControls()) {
        guard !showing, !removalCompleted else { return }
        windowNumber = NSApp.keyWindow?.windowNumber
        self.host = host
        self.controls = controls
        showing = true
    }
}

struct UninstallSettingsSection: View {
    private let makeControls: @MainActor () -> MacUninstallControls
    private let terminate: @MainActor (String?) -> Void
    @State private var flow: UninstallFlow

    init(flow: UninstallFlow = UninstallFlow(), makeControls: @escaping @MainActor () -> MacUninstallControls = { MacUninstallControls() },
         terminate: @escaping @MainActor (String?) -> Void) {
        self.makeControls = makeControls
        self.terminate = terminate
        _flow = State(initialValue: flow)
    }

    var body: some View {
        Section {
            LabeledContent("Remove Remozio from this Mac") {
                Button("Uninstall…") {
                    UninstallUI.log.notice("uninstall_ui event=settings_open")
                    flow.open(from: .settings, controls: makeControls())
                }
                .accessibilityIdentifier(UninstallUI.settingsButton)
                .disabled(flow.removalCompleted || flow.showing)
            }
        }
        .modifier(UninstallPresentation(flow: flow, host: .settings, terminate: terminate))
    }
}

/// Shows the uninstall sheet on one window, and reports a finished removal after the sheet is gone.
struct UninstallPresentation: ViewModifier {
    let flow: UninstallFlow
    let host: UninstallFlow.Host
    let terminate: @MainActor (String?) -> Void
    @State private var completionMessage = String(localized: "Remozio was removed")
    @State private var fullDiskAccessWarning = String(localized: "If Remozio is still listed under Full Disk Access in System Settings, remove it.")
    @State private var preferencesDomain = Bundle.main.bundleIdentifier

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { flow.showing && flow.host == host }, set: { if !$0, flow.host == host { flow.showing = false } }),
                   onDismiss: presentCompletion) {
                if let controls = flow.controls { UninstallSheet(controls: controls) }
            }
            .onChange(of: flow.removalCompleted) { _, completed in
                guard completed, flow.host == host else { return }
                flow.showing = false
                presentCompletion()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { event in
                guard let window = event.object as? NSWindow, window.windowNumber == flow.windowNumber else { return }
                presentCompletion()
            }
    }

    private func presentCompletion() {
        Task { @MainActor in
            let window = flow.windowNumber.flatMap { NSApp.window(withWindowNumber: $0) }
            guard flow.host == host, !flow.showing, window?.attachedSheet == nil, let controls = flow.controls else { return }
            controls.close()
            controls.reportCompletionAfterDismissal { fullDiskAccessReset in
                let alert = NSAlert()
                alert.messageText = completionMessage
                if !fullDiskAccessReset { alert.informativeText = fullDiskAccessWarning }
                // The user can be in another app by now. macOS then refuses a plain `activate()`, and Remozio has no Dock icon.
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
                terminate(preferencesDomain)
            }
        }
    }
}

extension View {
    /// Runs when the user comes back to the app, for example from System Settings. On macOS `scenePhase` stays
    /// `.active` while a window is visible, so it does not report this (#1299).
    func onAppActivation(perform action: @escaping () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in action() }
    }
}

struct UninstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let controls: MacUninstallControls
    @State private var repair: MacRepairControls?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Uninstall Remozio").sheetTitle()
            // As tall as the longest text, so the sheet keeps its size when a check ends.
            Group {
                if controls.removing {
                    progress(controls.status == .removalCommitted ? "Removing files…" : "Stopping Remozio…")
                } else if let failure = controls.failure {
                    Label(failureText(failure), systemImage: "exclamationmark.triangle")
                } else if controls.busy {
                    progress("Checking if Remozio can be removed…")
                } else if controls.status == .retry {
                    Text("Remozio is busy. Try again.")
                } else if controls.status == .repairRequired || controls.status == .repairAvailable {
                    Text("Remozio needs a repair before it can be removed. Its saved data did not pass a safety check.")
                } else if controls.status == .recoveryRequired || controls.status == .cancelOnly || controls.removalResult == .unconfirmed {
                    Text("Use the matching Remozio Uninstall Recovery package to finish removing Remozio.")
                } else {
                    Text("Remozio will stop, end pending requests, and remove the app, its data, and its service accounts from this Mac. To use Remozio again, you must pair your phones again.")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            HStack {
                if controls.failure == .fullDiskAccessDenied {
                    Button("Open Privacy Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles") {
                            openURL(url)
                            PermissionGuide.shared.show(.fullDiskAccess) { controls.canStart }
                        }
                    }
                } else if controls.failure == nil, controls.status == .repairAvailable {
                    Button("Repair…") { repair = .init() }.disabled(controls.busy)
                } else if controls.failure != nil || controls.status == .retry {
                    Button("Try Again") { Task { await controls.refresh() } }.disabled(controls.busy)
                }
                Spacer()
                // The message of the last check stays while the next one runs, so its buttons stay too.
                if controls.busy, controls.failure != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking if Remozio can be removed…")
                }
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(!controls.canCancel)
                Button("Uninstall", role: .destructive) {
                    UninstallUI.log.notice("uninstall_ui event=sheet_confirm")
                    Task { await controls.uninstall() }
                }
                .accessibilityIdentifier(UninstallUI.confirmButton)
                .disabled(!controls.canStart)
            }
        }
        .padding(24)
        .frame(minWidth: 420, idealWidth: 480)
        .interactiveDismissDisabled(!controls.canCancel)
        .task { await controls.refresh() }
        .sheet(isPresented: Binding(get: { repair != nil }, set: { if !$0 { repair = nil } }), onDismiss: { Task { await controls.refresh() } }) {
            if let repair { RepairSheet(controls: repair) }
        }
        .onAppActivation {
            // Only Full Disk Access changes outside the app. Another failure stays until the user tries again.
            guard controls.failure == nil || controls.failure == .fullDiskAccessDenied else { return }
            Task { await controls.refresh() }
        }
        .onDisappear {
            controls.close()
            PermissionGuide.shared.close(.fullDiskAccess)
        }
    }

    private func progress(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func failureText(_ error: SetupUninstallReplyError) -> LocalizedStringKey {
        switch error {
        case .fullDiskAccessDenied: "Grant Full Disk Access to Remozio, then reopen the app and choose Uninstall again."
        case .authorizationDenied: "macOS did not grant administrator approval."
        case .repairBusy: "Remozio is busy. Try again in a moment."
        case .activityTimedOut: "Remozio is still finishing work. Try uninstalling again in a moment."
        case .uninstallRecoveryRequired, .removalCommitted: "Use the matching Remozio Uninstall Recovery package to finish removing Remozio."
        case .shortcutConflict: "The Remozio shortcut changed. Use the matching recovery package."
        case .fullDiskAccessIndeterminate, .fullDiskAccessProbeUnavailable: "Remozio could not check Full Disk Access. Try again."
        default: "Remozio could not confirm the uninstall status. Try again."
        }
    }
}
