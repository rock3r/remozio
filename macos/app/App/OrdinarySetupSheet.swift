import Darwin
import Foundation
import RemozioCore
import SwiftUI

/// The users that approved commands may run as. It shows names, so nobody has to know a user ID.
struct TargetUserPicker: View {
    static let limit: LocalizedStringKey = "Choose between 1 and 64 users to continue."
    let users: [MacTargetUser]
    @Binding var selection: Set<UInt32>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Commands may run as").accessibilityAddTraits(.isHeader)
            ForEach(users.filter { !$0.isSystem }, content: row)
            let system = users.filter(\.isSystem)
            if !system.isEmpty {
                DisclosureGroup("System users") {
                    FocusRingScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) { ForEach(system, content: row) }
                    }
                    .frame(height: 150)
                    // The group cuts what its content draws outside, too. This puts the list below the name of the group.
                    .padding(.leading, 12)
                    .padding(.top, 5)
                }
            }
        }
    }

    private func row(_ user: MacTargetUser) -> some View {
        Toggle(isOn: Binding(get: { selection.contains(user.uid) }, set: { on in
            if on { selection.insert(user.uid) } else { selection.remove(user.uid) }
        })) {
            HStack(spacing: 6) {
                Text(verbatim: user.name)
                Group {
                    if user.uid == 0 { Text("Full control of this Mac") } else { Text(verbatim: user.fullName) }
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// A user that was deleted after setup has no name any more.
    static func names(_ uids: Set<UInt32>, among users: [MacTargetUser]) -> String {
        let known = users.filter { uids.contains($0.uid) }
        let missing = uids.subtracting(known.map(\.uid)).sorted().map { String(localized: "user ID \(String($0))") }
        return (known.map(\.name) + missing).joined(separator: ", ")
    }
}

/// A scroll view cuts what its content draws outside its own bounds. This one leaves space for focus rings at the edges.
struct FocusRingScrollView<Content: View>: View {
    static var space: CGFloat { 5 }
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            content().frame(maxWidth: .infinity, alignment: .leading).padding(Self.space)
        }
        .padding(-Self.space)
    }
}

struct OrdinarySetupSheet<Legacy: View>: View {
    let needsRepair: Bool
    let legacy: () -> Legacy
    @Environment(\.dismiss) private var dismiss
    @State private var controls = MacOrdinarySetupControls()
    @State private var users = [MacTargetUser.root]
    @State private var targets: Set<UInt32> = [0]
    @State private var policyAccepted = false
    @State private var custodyAccepted = false
    @State private var work: Task<Void, Never>?

    init(needsRepair: Bool = false, @ViewBuilder legacy: @escaping () -> Legacy) {
        self.needsRepair = needsRepair
        self.legacy = legacy
    }

    private var request: AccountEnrollmentRequest? {
        let selected = controls.progress.progress?.allowedTargetUIDs ?? targets
        guard !selected.isEmpty else { return nil }
        return try? .init(allowedTargetUIDs: selected, independentPolicyDisclosureAccepted: policyAccepted)
    }

    private var startBlockedReason: LocalizedStringKey? {
        switch controls.missingStartRequirement(policyAccepted: policyAccepted, custodyAccepted: custodyAccepted,
                                                requestIsValid: request != nil, needsRepair: needsRepair) {
        case .progressRead:
            return OrdinarySetupContent.readingProgress
        case .repair:
            return OrdinarySetupContent.needsRepair
        case .serviceReady:
            return "Setup progress is not available yet. Remozio is trying again."
        case .availableProgress:
            return "Setup progress is unavailable. Refresh to try again."
        case .commandPolicyAndFileCustody:
            return "Turn on both choices above to start setup."
        case .commandPolicy:
            return "Turn on the first choice above to continue."
        case .fileCustody:
            return "Turn on the second choice above to continue."
        case .validTargetUIDs:
            return TargetUserPicker.limit
        case .updateEnd:
            return "Remozio is being updated or removed. Try again later."
        case .setupFile:
            return OrdinarySetupContent.importedSetup
        case nil:
            return nil
        }
    }

    var body: some View {
        Group {
            switch controls.mode {
            case .legacy: legacy()
            case .compound:
                OrdinarySetupContent(ownerName: NSFullUserName(), users: users,
                    savedTargets: controls.progress.progress?.allowedTargetUIDs, step: controls.step, rows: controls.rows,
                    notice: controls.notice, working: controls.working && !controls.retrying,
                    retrying: controls.retrying && !needsRepair, reading: controls.reading, completed: controls.completed,
                    continuing: controls.isContinuing, canStart: controls.canStart && request != nil && custodyAccepted,
                    startBlockedReason: startBlockedReason, canCancel: controls.canCancel, canClose: controls.canClose,
                    targets: $targets, policyAccepted: $policyAccepted,
                    custodyAccepted: $custodyAccepted, onRefresh: { run { await controls.refresh() } },
                    onStart: {
                        if let request { run { await controls.start(request, custodyAccepted: custodyAccepted) } }
                    }, onCancel: { controls.cancel() }, onClose: { if controls.canClose { dismiss() } })
            case .checking, .unavailable:
                VStack(alignment: .leading, spacing: 18) {
                    Text("Set up command approvals").font(.title2.weight(.semibold))
                    if controls.mode == .checking && controls.notice == nil {
                        ProgressView("Checking the setup service…")
                    } else {
                        Text("Setup is unavailable. Refresh to check the installed service.")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Refresh") { run { await controls.refresh() } }.disabled(controls.working)
                        Spacer()
                        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                }
                .padding(24).frame(width: 540)
            }
        }
        .interactiveDismissDisabled(controls.mode == .compound && !controls.canClose)
        .task { await controls.load() }
        .task { users = await MacTargetUser.current() }
        .onDisappear { work?.cancel() }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard work == nil else { return }
        work = Task { await action(); work = nil }
    }
}

struct OrdinarySetupContent: View {
    /// The setup service refuses to continue only an account that has a saved import.
    static let importedSetup: LocalizedStringKey = "This setup started with a setup file. To continue, open the same file with Import setup file… in the “…” menu of the main window."

    static let needsRepair: LocalizedStringKey = "Remozio needs a repair before the setup can continue."

    static let readingProgress: LocalizedStringKey = "Reading the setup progress. This can take a minute when the Mac is busy."

    let ownerName: String
    let users: [MacTargetUser]
    let savedTargets: Set<UInt32>?
    let step: MacOrdinarySetupControls.Step
    let rows: [MacOrdinarySetupControls.Row]
    let notice: MacOrdinarySetupControls.Notice?
    let working: Bool
    let retrying: Bool
    let reading: Bool
    let completed: Bool
    let continuing: Bool
    let canStart: Bool
    let startBlockedReason: LocalizedStringKey?
    let canCancel: Bool
    let canClose: Bool
    @Binding var targets: Set<UInt32>
    @Binding var policyAccepted: Bool
    @Binding var custodyAccepted: Bool
    let onRefresh: () -> Void
    let onStart: () -> Void
    let onCancel: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Set up command approvals")
                            .sheetTitle()
                        if let introduction {
                            Text(introduction).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    switch step {
                    case .reading: EmptyView()
                    case .choices: choices
                    case .progress:
                        VStack(spacing: 0) {
                            ForEach(rows) { row in
                                if row.phase != .account { Divider().padding(.leading, 38) }
                                phaseRow(row)
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if let noticeText {
                        Label(noticeText, systemImage: notice == .interrupted ? "exclamationmark.circle" : "info.circle")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: SheetPlacement.scrollHeight(620))
            Divider()
            VStack(alignment: .trailing, spacing: 8) {
                if let startBlockedReason {
                    HStack(spacing: 8) {
                        if reading || retrying { ProgressView().controlSize(.small).accessibilityHidden(true) }
                        Text(startBlockedReason)
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                }
                HStack(spacing: 10) {
                    Button("Refresh", action: onRefresh).disabled(working || retrying)
                    Spacer()
                    if canClose && !completed { Button("Close", action: onClose).keyboardShortcut(.cancelAction) }
                    if canCancel {
                        Button("Cancel setup", action: onCancel)
                    } else if !completed && !working {
                        Button(continuing ? "Continue…" : "Start setup…", action: onStart)
                            .mainAction().keyboardShortcut(.defaultAction).disabled(!canStart)
                    } else if completed && canClose {
                        Button("Done", action: onClose).mainAction().keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var introduction: LocalizedStringKey? {
        if completed { return "Pair a phone to use command approvals." }
        return step == .choices ? "Review the choices below. macOS asks for administrator approval once for each setup run." : nil
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Account owner") { Text(verbatim: ownerName) }
            if let savedTargets {
                LabeledContent("Commands may run as") {
                    Text(verbatim: TargetUserPicker.names(savedTargets, among: users))
                }
            } else {
                TargetUserPicker(users: users, selection: $targets)
            }
            Toggle("Let a paired phone approve commands that run as these users", isOn: $policyAccepted)
            Text("The limits in your sudoers file do not apply.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Keep this Mac’s connection key in a private file", isOn: $custodyAccepted)
            Text("Anyone who can read the file can use this key. The key that signs requests stays in hardware.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .controlSize(.regular)
    }

    private func phaseRow(_ row: MacOrdinarySetupControls.Row) -> some View {
        HStack(spacing: 12) {
            if row.state == .running {
                ProgressView().controlSize(.small).frame(width: 16).accessibilityHidden(true)
            } else {
                Image(systemName: icon(row.state)).foregroundStyle(row.state == .done ? Look.accent : Color.secondary)
                    .frame(width: 16).accessibilityHidden(true)
            }
            Text(title(row.phase)).font(.body.weight(.medium))
            Spacer(minLength: 8)
            Text(detail(row)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func title(_ phase: MacOrdinarySetupControls.Phase) -> LocalizedStringKey {
        switch phase {
        case .account: "Prepare account"
        case .serviceAccounts: "Prepare service accounts"
        case .runtimeFiles: "Prepare runtime files"
        case .startServices: "Start services"
        }
    }
    private func detail(_ row: MacOrdinarySetupControls.Row) -> LocalizedStringKey {
        switch row.state {
        case .unknown: return "Not checked"
        case .pending: return "Pending"
        case .running:
            if let elapsed = row.elapsedMilliseconds {
                let seconds = elapsed / 1000
                return seconds < 60 ? "Running · \(seconds) s" : "Running · \(seconds / 60) min"
            }
            return "Running"
        case .done: return row.phase == .startServices ? "Services started" : "Done"
        case .failed: return "Failed"
        case .incomplete: return "Incomplete"
        case .interrupted: return "Interrupted"
        }
    }
    private func icon(_ state: MacOrdinarySetupControls.State) -> String {
        switch state {
        case .unknown: "questionmark.circle"
        case .pending, .running: "circle"
        case .done: "checkmark.circle.fill"
        case .failed, .interrupted: "exclamationmark.circle"
        case .incomplete: "circle.lefthalf.filled"
        }
    }
    private var noticeText: LocalizedStringKey? {
        switch notice {
        case .authorizing: "Waiting for administrator approval."
        case .running: nil
        case .stopping: "Stopping after the current operation settles."
        case .cancelled: "Administrator approval was cancelled."
        case .authorizationFailed: "macOS did not grant administrator approval."
        case .interrupted: "Setup was interrupted. Continue resumes from saved progress."
        case .incomplete: "Setup did not finish. Continue resumes from saved progress."
        case .busy: "Setup cannot start the services while Remozio is in use. Finish open requests, commands and phone pairing on this Mac, then continue."
        // Until setup completes, the footer shows these next to the disabled button.
        case .retained: nil
        case .updating: "Remozio is being updated or removed. Try again later."
        case .unavailable: completed ? "Setup progress is unavailable. Refresh to try again." : nil
        case nil: nil
        }
    }
}
