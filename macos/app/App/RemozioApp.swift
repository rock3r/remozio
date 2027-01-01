import AppKit
import RemozioCore
import SwiftUI

@main
struct RemozioApp: App {
    @NSApplicationDelegateAdaptor(RemozioApplicationDelegate.self) private var applicationDelegate
    @State private var presence = PresenceControls()
    @State private var login = MacLoginItemControls()
    @State private var setup = MacSetupServiceControls()
    @State private var uninstall = UninstallFlow()
    @State private var sheets = MainWindowSheets(Self.previewsAccountSetup ? .setup : nil)
    @AppStorage(PortableAppPreferences.menuBarKey) private var showMenuBarExtra = true

    init() { Look.registerFont() }

    private static var previewsAccountSetup: Bool {
        #if DEBUG
        CommandLine.arguments.contains("--preview-account-setup")
        #else
        false
        #endif
    }

    private var menuBarVisibility: Binding<Bool> {
        Binding(get: { applicationDelegate.allowsPreferenceWrites && showMenuBarExtra }, set: { visible in
            // SwiftUI can update the binding while removing the menu bar scene.
            guard applicationDelegate.allowsPreferenceWrites else { return }
            showMenuBarExtra = visible
        })
    }

    var body: some Scene {
        Window("Remozio", id: "main") {
            MainWindow(presence: presence, setup: setup, uninstall: uninstall, sheets: sheets,
                terminateAfterUninstall: applicationDelegate.terminateAfterUninstall)
                .task { presence.start() }
                .windowFullScreenBehavior(.disabled)
        }
        .windowResizability(.contentSize)
        .commands { MainWindowCommands(presence: presence, setup: setup, uninstall: uninstall, sheets: sheets) }
        .onChange(of: showMenuBarExtra) { _, inMenuBar in applicationDelegate.showDockIcon(!inMenuBar) }

        MenuBarExtra(isInserted: menuBarVisibility) {
            RemozioMenu(display: presence.display, setMode: presence.setMode, cancel: presence.cancel)
                .task { presence.start() }
        } label: {
            Image(nsImage: Look.menuBarImage(available: presence.display.available))
        }

        Settings {
            Form {
                GeneralSettingsSection(showsMenuBarItem: menuBarVisibility, login: login.display,
                    setLogin: login.setEnabled, openLoginItems: {
                        login.openSettings()
                        PermissionGuide.shared.show(.background) {
                            login.refresh()
                            return login.state == .enabled
                        }
                    })
                    .task { login.refresh() }
                    .onAppActivation { login.refresh() }
                PresenceSettingsSection(display: presence.display, setMode: presence.setMode)
                    .task { presence.start() }
                AllowedUsersSettingsSection()
                PushRelaySettingsSection()
                UninstallSettingsSection(flow: uninstall, terminate: applicationDelegate.terminateAfterUninstall)
            }
            .settingsWindow()
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
final class RemozioApplicationDelegate: NSObject, NSApplicationDelegate {
    private(set) var allowsPreferenceWrites = true

    /// The menu bar item is enough to reach the app. Without it, the Dock icon is the way back.
    func applicationWillFinishLaunching(_ notification: Notification) {
        showDockIcon(UserDefaults.standard.object(forKey: PortableAppPreferences.menuBarKey) as? Bool == false)
    }

    /// When an app without a Dock icon starts, macOS leaves its window behind the windows of other apps, and refuses a
    /// plain `activate()`. Nobody asked for the window when macOS starts the app at login, so then it stays behind.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let start = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = start?.eventID == kAEOpenApplication
            && start?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin { NSApp.activate(ignoringOtherApps: true) }
    }

    func showDockIcon(_ shown: Bool) {
        let policy: NSApplication.ActivationPolicy = shown ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        let active = NSApp.isActive
        NSApp.setActivationPolicy(policy)
        // When the Dock icon goes away, macOS puts the windows behind those of other apps and refuses a plain `activate()`.
        if active { Task { NSApp.activate(ignoringOtherApps: true) } }
    }

    func terminateAfterUninstall(preferencesDomain: String?) {
        allowsPreferenceWrites = false
        if let preferencesDomain {
            UserDefaults.standard.removePersistentDomain(forName: preferencesDomain)
        }
        NSApp.terminate(nil)
    }

    /// By default, an app with one main window quits when that window closes. The menu bar entry must stay.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct MainWindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let presence: PresenceControls
    let setup: MacSetupServiceControls
    let uninstall: UninstallFlow
    let sheets: MainWindowSheets

    var body: some Commands {
        CommandMenu("Phones") { items(.phones) }
        CommandMenu("Setup") { items(.setup) }
    }

    private func items(_ group: MainWindowMenuItems.Group) -> some View {
        MainWindowMenuItems(sheets: sheets, connected: presence.status != nil, setupEnabled: setup.state == .enabled && uninstall.allowsSetup,
            importEnabled: uninstall.allowsSetup, groups: [group], beforeOpening: { openWindow(id: "main") })
    }
}

private struct MainWindow: View {
    @Environment(\.scenePhase) private var scenePhase
    let presence: PresenceControls
    let setup: MacSetupServiceControls
    let uninstall: UninstallFlow
    @Bindable var sheets: MainWindowSheets
    let terminateAfterUninstall: @MainActor (String?) -> Void
    @State private var rePairControls = MacPairingControls()
    @State private var setupChecked = false
    @State private var services = MacServiceControls()
    @State private var repair = MacRepairControls()
    @State private var savedSetup = MacOrdinarySetupControls()
    /// A sheet that closes starts a new read. The window does not go back to "checking" for it.
    @State private var checkedSetupOnce = false
    @State private var repaired = false
    @State private var phones: PairedPhoneSnapshot?
    @State private var phonesUnavailable = false

    var body: some View {
        MainWindowContent(state: state, notificationsMayBeLate: presence.status != nil && lateNotifications, onAction: perform)
            .toolbar {
                Menu("More", systemImage: "ellipsis") {
                    MainWindowMenuItems(sheets: sheets, connected: presence.status != nil,
                        setupEnabled: setup.state == .enabled && uninstall.allowsSetup, importEnabled: uninstall.allowsSetup)
                    Divider()
                    SettingsLink()
                }
                .menuIndicator(.hidden)
            }
            .task { await refreshSetup() }
            .onAppActivation { Task { await refreshSetup() } }
            .task(id: setup.state) {
                // System Settings can stay next to this window, so the app may not become active after the approval.
                while setup.state == .requiresApproval {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    await setup.refreshAfterApproval()
                }
            }
            .onChange(of: presence.status?.binding) {
                phones = nil
                phonesUnavailable = false
            }
            .task(id: phonesBinding) {
                guard let binding = phonesBinding else { return }
                while !Task.isCancelled {
                    do {
                        let current = try await readPhones(binding)
                        guard !Task.isCancelled, phonesBinding == binding else { return }
                        phones = current
                        phonesUnavailable = false
                    } catch {
                        guard !Task.isCancelled, phonesBinding == binding else { return }
                        phones = nil
                        phonesUnavailable = true
                    }
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                }
            }
            .task(id: servicesReading) {
                guard let reading = servicesReading else { return }
                while !Task.isCancelled {
                    await services.refresh(authorityAnswers: reading.authorityAnswers)
                    let settled = reading.authorityAnswers && services.problem == nil
                    do { try await Task.sleep(for: .seconds(settled ? 30 : 5)) } catch { return }
                }
            }
            .onChange(of: sheets.current) { closed, _ in
                // Setup or import may have finished the setup, so what the window read before does not count any more.
                // After a repair, the first new answer counts again.
                if closed != nil { checkedSetupOnce = !repaired && (checkedSetupOnce || savedSetup.settled); savedSetup = .init(); repaired = false }
            }
            .onChange(of: savedSetup.progress.loaded) { _, loaded in
                if loaded { uninstall.unfinished.setupCouldBeRead() }
            }
            .task(id: readsSavedSetup) {
                guard readsSavedSetup else { return }
                await savedSetup.watchUnfinishedSetup()
            }
            .task(id: checksUninstall) {
                guard checksUninstall else { return }
                await uninstall.unfinished.watch()
            }
            .modifier(UninstallPresentation(flow: uninstall, host: .mainWindow, terminate: terminateAfterUninstall))
            .sheet(item: $sheets.current) { sheet in
                Group {
                    switch sheet {
                    case .pairing: PairingSheet()
                    case .pairedPhones: PairedPhonesSheet(rePairControls: rePairControls)
                    case .repair:
                        RepairSheet(controls: repair) {
                            repaired = true
                            uninstall.unfinished.setupCouldBeRead()
                        }
                    case .setup: OrdinarySetupSheet(needsRepair: needsRepair) { AccountSetupSheet() }
                    case .importSetup:
                        SetupFilePreview(setup: setup, accountPreparation: { AnyView(AccountSetupSheet(importingSetupFile: true)) })
                    }
                }
                .keepsSheetOnScreen()
            }
    }

    private var state: MainWindowState {
        .init(service: setupChecked ? setup.state : nil, operation: setup.operation, notice: setup.notice,
            configured: presence.checked ? presence.configured : nil,
            checkingSetup: checksSetup, unfinishedSetup: savedSetup.hasUnfinishedSetup,
            unfinishedUninstall: uninstall.unfinished.found, needsRepair: needsRepair, canRepair: uninstall.unfinished.canRepair, problem: services.problem,
            destination: presence.status?.routing.destination,
            phones: phones.map { .init($0) }, phonesUnavailable: phonesUnavailable)
    }

    /// The last answer counts until the setup service can read the setup again.
    private var needsRepair: Bool { uninstall.unfinished.needsRepair && (!savedSetup.settled || savedSetup.notice == .unavailable) }

    private var lateNotifications: Bool {
        guard let phones else { return false }
        return !phones.phones.isEmpty && phones.gatewayRevocationStatus.health != .clear
    }

    private func perform(_ action: MainWindowState.Action) {
        switch action {
        case .setUp:
            Task {
                if setup.state != .enabled { await setup.enable() }
                if setup.state == .enabled { sheets.open(.setup) }
            }
        case .openSystemSettings:
            setup.openSettings()
            PermissionGuide.shared.show(.background) { setup.state == .enabled && services.problem != .turnedOff }
        case .tryAgain: Task { await refreshSetup() }
        case .finishSetup, .checkSetup: sheets.open(.setup)
        case .finishUninstall: uninstall.open(from: .mainWindow)
        case .repair:
            repair = .init()
            sheets.open(.repair)
        case .startServices: Task { await services.start() }
        case .pairPhone: sheets.open(.pairing)
        case .showPhones: sheets.open(.pairedPhones)
        }
    }

    private func refreshSetup() async {
        await setup.refresh()
        setupChecked = true
    }

    /// A sheet can use the same connection, so the window does not read while one is open.
    private var phonesBinding: AuthorityPresenceBinding? {
        guard scenePhase == .active, sheets.current == nil else { return nil }
        return presence.status?.binding
    }

    /// A running approval service proves that the setup finished.
    private var readsSavedSetup: Bool {
        scenePhase == .active && sheets.current == nil && !uninstall.showing && !uninstall.unfinished.found
            && setup.state == .enabled && presence.checked && presence.status == nil
    }

    /// During an uninstall the setup service refuses to report the setup. Only then can there be an unfinished one,
    /// so a Mac without one never pays for this check.
    /// An unfinished one is read again, because the setup service can give it up and let Remozio work again.
    private var checksUninstall: Bool {
        if uninstall.unfinished.found { return scenePhase == .active && sheets.current == nil && !uninstall.showing && setup.state == .enabled }
        return readsSavedSetup && savedSetup.notice == .unavailable
    }

    /// After a restart, the setup service needs time before it can say what waits to be finished.
    private var checksSetup: Bool {
        readsSavedSetup && ((!savedSetup.settled && !checkedSetupOnce) || (savedSetup.notice == .unavailable && !uninstall.unfinished.checked))
    }

    private struct ServicesReading: Equatable { let authorityAnswers: Bool }

    /// Only a completed setup has services to report, and only the setup service can report them.
    private var servicesReading: ServicesReading? {
        guard scenePhase == .active, sheets.current == nil, setup.state == .enabled, presence.checked, presence.configured else { return nil }
        return .init(authorityAnswers: presence.status != nil)
    }

    private func readPhones(_ binding: AuthorityPresenceBinding) async throws -> PairedPhoneSnapshot {
        let channel = try AuthorityPairingChannel.forCurrentAccount()
        defer { channel.abort() }
        let context = try await channel.start()
        guard context.macID == binding.macID, context.accountID == binding.accountID else {
            throw AuthorityPairingChannelError.wrongAccount
        }
        return try await channel.pairedPhonesForManagement()
    }
}

private struct AccountSetupSheet: View {
    private let importingSetupFile: Bool
    init(importingSetupFile: Bool = false) { self.importingSetupFile = importingSetupFile }
    @Environment(\.dismiss) private var dismiss
    @State private var controls = MacAccountSetupControls()
    @State private var fileCustodyAccepted = false
    @State private var users = [MacTargetUser.root]
    @State private var targets: Set<UInt32> = [0]
    @State private var accepted = false
    @State private var work: Task<Void, Never>?
    private var request: AccountEnrollmentRequest? {
        if let progress = controls.progress {
            return try? .init(allowedTargetUIDs: progress.allowedTargetUIDs, independentPolicyDisclosureAccepted: true)
        }
        guard !targets.isEmpty else { return nil }
        return try? .init(allowedTargetUIDs: targets, independentPolicyDisclosureAccepted: accepted)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Set up command approvals").sheetTitle()
                    Text("The limits in your sudoers file do not apply to commands that you approve with Remozio.")
                    Text("A paired phone can approve commands from this Mac account. They run as the users below.")
                        .foregroundStyle(.secondary)
                    if let progress = controls.progress {
                        VStack(alignment: .leading, spacing: 12) {
                            // This is the choice from setup. Later, only Settings shows and changes the list.
                            if controls.activation?.jobsRegistered != true {
                                Text("Commands may run as").font(.headline)
                                Text(verbatim: TargetUserPicker.names(progress.allowedTargetUIDs, among: users))
                                    .textSelection(.enabled)
                            }
                            Label("Command permissions saved", systemImage: "checkmark.circle")
                            Label(progress.keyPrepared ? "Authority key prepared" : "Authority key pending",
                                  systemImage: progress.keyPrepared ? "checkmark.circle" : "circle")
                            Label(progress.storagePrepared ? "Account storage prepared" : "Account storage pending",
                                  systemImage: progress.storagePrepared ? "checkmark.circle" : "circle")
                        }
                        if progress.storagePrepared {
                            Label(controls.services?.complete == true ? "Service accounts prepared" : "Service accounts pending",
                                  systemImage: controls.services?.complete == true ? "checkmark.circle" : "circle")
                            Text("Remozio creates two hidden service accounts with disabled login, one for transport and one for push delivery.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if controls.services?.complete == true && !importingSetupFile {
                                Label(controls.runtime?.configurationPublished == true ? "Runtime files prepared" : "Runtime files pending",
                                      systemImage: controls.runtime?.configurationPublished == true ? "checkmark.circle" : "circle")
                                if controls.runtime?.configurationPublished != true {
                                    Toggle("Keep this Mac’s connection key in a private file", isOn: $fileCustodyAccepted)
                                        .fixedSize(horizontal: false, vertical: true).disabled(controls.working || !controls.loaded)
                                    Text("Anyone who can read the file can use this key. The key that signs requests stays in hardware.")
                                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if importingSetupFile {
                                Text("Return to the setup file after the service accounts are prepared. Import will prepare the runtime with the reviewed settings.")
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            } else if controls.runtime?.configurationPublished == true {
                                Label(controls.activation?.jobsRegistered == true ? "Service registration saved" : "Services not registered",
                                      systemImage: controls.activation?.jobsRegistered == true ? "checkmark.circle" : "circle")
                                Text("Start the authority and transport services for this account. Restore keeps the saved identity and registers any missing matching jobs.")
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                Text("The main window checks the live authority connection separately. Pair a phone after the services connect. Configure push notifications separately in Settings.")
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("Preparation does not start services, pair a phone or enable command execution. Configure push notifications separately in Settings.")
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else {
                        TargetUserPicker(users: users, selection: $targets).disabled(controls.working || !controls.loaded)
                        Toggle("Let a paired phone approve commands that run as these users", isOn: $accepted)
                            .fixedSize(horizontal: false, vertical: true).disabled(controls.working || !controls.loaded)
                    }
                    if controls.working { ProgressView("Preparing account setup…").controlSize(.small) }
                    if controls.failed {
                        Label("Could not confirm setup. Refresh to read retained progress before trying again.", systemImage: "exclamationmark.triangle")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: SheetPlacement.scrollHeight(620))
            HStack {
                Button("Refresh") { run { await controls.refresh() } }.disabled(controls.working)
                Spacer()
                Button("Close") { work?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                if controls.progress?.storagePrepared == true {
                    if controls.services?.complete != true {
                        Button("Prepare service accounts…") { run { await controls.prepareServiceAccounts() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!controls.loaded || controls.working || controls.services == nil)
                    } else if importingSetupFile {
                        Button("Return to import") { work?.cancel(); dismiss() }.keyboardShortcut(.defaultAction)
                            .disabled(!controls.loaded || controls.working)
                    } else if controls.runtime?.configurationPublished != true {
                        Button("Prepare runtime files…") { run { await controls.prepareRuntime(fileCustodyAccepted: fileCustodyAccepted) } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!controls.loaded || controls.working || controls.runtime == nil || !fileCustodyAccepted)
                    } else {
                        Button(controls.activation?.jobsRegistered == true ? "Restore services…" : "Start services…") {
                            run { await controls.activateRuntime() }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!controls.loaded || controls.working || controls.activation == nil)
                    }
                } else {
                    Button(controls.progress == nil ? "Prepare account…" : "Continue setup…") {
                        if let request { run { await controls.prepare(request) } }
                    }
                    .keyboardShortcut(.defaultAction).disabled(!controls.loaded || controls.working || request == nil)
                }
            }
        }
        .padding(24).frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
        .task { await controls.refresh() }
        .task { users = await MacTargetUser.current() }
        .onDisappear { work?.cancel() }
    }
    private func run(_ operation: @escaping @MainActor () async -> Void) {
        work?.cancel()
        work = Task { await operation(); work = nil }
    }
}
