import AppKit
import RemozioCore
import SwiftUI

/// The part of the app's connection to Root that this section uses.
protocol AllowedUsersChannel: Sendable {
    func open() async throws
    func allowedTargetUsers() async throws -> AllowedTargetUsers
    /// macOS asks for the administrator password first.
    func changeAllowedTargetUsers(from shown: Set<UInt32>, to new: Set<UInt32>) async throws -> AllowedTargetUsers
    func abort()
}

extension AuthorityPairingChannel: AllowedUsersChannel {}

/// The list of users that approved commands may run as. Root keeps the list; the app only shows it and asks for a change.
@MainActor @Observable
final class AllowedUsersControls {
    enum List: Equatable {
        case checking, notSetUp, failed
        case current(Set<UInt32>)
    }
    enum Notice { case changedMeanwhile, unknownUser, busy, failed }

    private(set) var list = List.checking
    private(set) var users = [MacTargetUser.root]
    private(set) var notice: Notice?
    private(set) var working = false
    var selection: Set<UInt32> = []
    /// The list that the open sheet started from. A later read must not replace it: Root compares it with the current list.
    private var shown: Set<UInt32>?
    @ObservationIgnored private let openChannel: @MainActor () throws -> (any AllowedUsersChannel)?
    @ObservationIgnored private let readUsers: @Sendable () async -> [MacTargetUser]

    /// `openChannel` returns nil while this Mac is not set up.
    init(openChannel: @escaping @MainActor () throws -> (any AllowedUsersChannel)? = AllowedUsersControls.installedChannel,
         readUsers: @escaping @Sendable () async -> [MacTargetUser] = MacTargetUser.current) {
        self.openChannel = openChannel; self.readUsers = readUsers
    }

    static func installedChannel() throws -> (any AllowedUsersChannel)? {
        guard FileManager.default.fileExists(atPath: AuthorityPairingChannel.currentAccountPath) else { return nil }
        return try AuthorityPairingChannel.forCurrentAccount()
    }

    var uids: Set<UInt32>? { if case .current(let uids) = list { uids } else { nil } }
    var canSave: Bool { !working && shown != nil && selection != shown && (1...64).contains(selection.count) }
    var removesUsers: Bool { !(shown ?? []).isSubset(of: selection) }

    /// A listed user that was deleted from the Mac stays visible, so the owner can remove it.
    var choices: [MacTargetUser] {
        let missing = (shown ?? []).union(selection).subtracting(users.map(\.uid)).sorted()
        return users + missing.map { .init(uid: $0, name: TargetUserPicker.names([$0], among: [])) }
    }

    var summary: String {
        switch list {
        case .checking, .notSetUp: String(localized: "Checking…")
        case .failed: String(localized: "Remozio could not reach its background service.")
        case .current(let uids): TargetUserPicker.names(uids, among: users)
        }
    }

    func refresh() async {
        guard !working else { return }
        working = true
        defer { working = false }
        users = await readUsers()
        await read()
    }

    func beginEditing() { shown = uids; selection = uids ?? []; notice = nil }

    /// Returns true when the list on the Mac is the selected one.
    func save() async -> Bool {
        guard canSave, let shown else { return false }
        let wanted = selection
        working = true; notice = nil
        defer { working = false }
        do {
            let reply = try await ask { try await $0.changeAllowedTargetUsers(from: shown, to: wanted) }
            guard let reply else { list = .notSetUp; notice = .failed; return false }
            list = .current(reply.uids); self.shown = reply.uids
            switch reply.status {
            case .changed, .current: return true
            case .stale: selection = reply.uids; notice = .changedMeanwhile
            case .unknownUser: users = await readUsers(); notice = .unknownUser
            case .busy: notice = .busy
            }
        } catch SetupAdministratorAuthorizationError.cancelled {
        } catch {
            // The answer can be lost after Root made the change, so the list decides.
            await read()
            if uids == wanted { return true }
            notice = .failed
        }
        return false
    }

    private func read() async {
        do { list = try await ask { try await $0.allowedTargetUsers() }.map { .current($0.uids) } ?? .notSetUp }
        catch { list = .failed }
    }

    private func ask<Value: Sendable>(_ call: (any AllowedUsersChannel) async throws -> Value) async throws -> Value? {
        guard let channel = try openChannel() else { return nil }
        defer { channel.abort() }
        try await channel.open()
        return try await call(channel)
    }
}

struct AllowedUsersSettingsSection: View {
    @State private var controls = AllowedUsersControls()
    @State private var editing = false

    var body: some View {
        AllowedUsersSettingsRow(controls: controls) { controls.beginEditing(); editing = true }
            .task { await controls.refresh() }
            .onAppActivation { if !editing { Task { await controls.refresh() } } }
            .sheet(isPresented: $editing, onDismiss: { if controls.uids == nil { Task { await controls.refresh() } } }) { AllowedUsersSheet(controls: controls) { editing = false } }
    }
}

struct AllowedUsersSettingsRow: View {
    let controls: AllowedUsersControls
    let open: () -> Void

    var body: some View {
        // Setup asks for the first list, so there is nothing to change before it.
        if controls.list != .notSetUp {
            Section {
                LabeledContent {
                    Button("Change…", action: open).disabled(controls.uids == nil)
                } label: {
                    Text("Commands may run as")
                    Text(controls.summary).lineLimit(2)
                        .foregroundStyle(controls.list == .failed ? Color.orange : Color.secondary)
                }
            }
        }
    }
}

struct AllowedUsersSheet: View {
    @Bindable var controls: AllowedUsersControls
    let close: () -> Void

    private var message: LocalizedStringKey? {
        switch controls.notice {
        case .changedMeanwhile: return "The list changed in the meantime. Check it before you save again."
        case .unknownUser: return "A user that you added no longer exists on this Mac."
        case .busy: return "Remozio is being updated or removed. Try again later."
        case .failed: return "Remozio could not save the list. Try again."
        case nil: break
        }
        if !(1...64).contains(controls.selection.count) { return "Choose between 1 and 64 users." }
        return controls.removesUsers ? "Requests that wait to run as a user you remove are cancelled." : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Allowed users").sheetTitle()
            ScrollView {
                TargetUserPicker(users: controls.choices, selection: $controls.selection)
                    .disabled(controls.working)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: SheetPlacement.scrollHeight(420))
            if let message {
                Text(message).foregroundStyle(controls.notice == nil ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            HStack {
                if controls.working { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).disabled(controls.working)
                Button("Save") { Task { if await controls.save() { close() } } }
                    .keyboardShortcut(.defaultAction).mainAction().disabled(!controls.canSave)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 420)
        .keepsSheetOnScreen()
        .interactiveDismissDisabled(controls.working)
    }
}
