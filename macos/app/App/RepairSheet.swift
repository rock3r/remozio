import RemozioCore
import SwiftUI

/// Sets aside the files that stop Remozio. The main window opens it, and so does the uninstall sheet.
struct RepairSheet: View {
    @Environment(\.dismiss) private var dismiss
    let controls: MacRepairControls
    var onRepaired: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Repair Remozio").sheetTitle()
            // As tall as the longest text, so the sheet keeps its size when the repair ends.
            Group {
                switch controls.state {
                case .ready:
                    Text("Some files next to the saved data of Remozio are not the ones it expects. The repair moves them to a protected folder and does not delete them. Your setup and your paired phones stay.")
                case .working:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text("Repairing Remozio…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                case .repaired(let count): Text(repairedText(count))
                case .failed(let problem): Label(failureText(problem), systemImage: "exclamationmark.triangle")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            HStack {
                Spacer()
                if case .repaired = controls.state {
                    Button("Done") { dismiss() }.mainAction().keyboardShortcut(.defaultAction)
                } else if controls.state == .failed(.notRepairable) {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(controls.state == .working)
                    Button(controls.state == .ready || controls.state == .working ? "Repair" : "Try Again") {
                        Task {
                            await controls.repair()
                            if case .repaired = controls.state { onRepaired() }
                        }
                    }
                    .mainAction().keyboardShortcut(.defaultAction).disabled(!controls.canStart)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(controls.state == .working)
    }

    private func repairedText(_ count: Int) -> LocalizedStringKey {
        switch count {
        case 0: "Remozio is repaired."
        case 1: "Remozio is repaired. One file is now in a protected folder."
        default: "Remozio is repaired. \(count) files are now in a protected folder."
        }
    }

    private func failureText(_ problem: SetupUninstallReplyError) -> LocalizedStringKey {
        switch problem {
        case .authorizationDenied: "macOS did not grant administrator approval."
        case .repairBusy: "Remozio is busy. Try again in a moment."
        case .notRepairable: "Remozio cannot repair this problem. Nothing changed."
        default: "Remozio could not finish the repair. Try again."
        }
    }
}
