import Darwin
import Foundation

/// Keeps the setup service alive, but idle, while an update record exists.
///
/// macOS starts this service again at each boot, and root cannot load it again after an unload. So the service stays
/// loaded during an update. It looks for the record before it reads anything else: after the exchange of the apps, the
/// installed app and the configuration file do not match, and a normal start would fail again and again.
public enum AdministrativeSetupUpdateHold {
    /// Returns false when there is no update. Returns true after an update ended. Then this process must end, because its
    /// code can be from the old app. launchd starts the installed service again.
    public static func waitWhileUpdating(report: (String) -> Void) async throws -> Bool {
        guard getuid() == 0, geteuid() == 0 else { throw JournalLeaseError.rootRequired }
        return try await wait(isUpdating: { try isUpdating(machineDirectory: MachineBootstrap.machineDirectory) }, answer: {
            report("Remozio is being updated. Setup changes nothing until the update ends.")
            do {
                let listener = try listener()
                return { listener.close() }
            } catch {
                // Only the app that this configuration names can ask. Without it, Setup still waits.
                report("Setup cannot tell the app about the update.")
                return {}
            }
        }, sleep: { try await ContinuousClock().sleep(for: .seconds(1), tolerance: .milliseconds(100)) })
    }

    /// An unreadable record is a file with the right name, so it counts. An error before the hold stops the start of the
    /// service. An error during the hold does not end it.
    static func wait(isUpdating: () throws -> Bool, answer: () -> () -> Void, sleep: () async throws -> Void) async throws -> Bool {
        guard try isUpdating() else { return false }
        let close = answer()
        defer { close() }
        repeat { try await sleep() } while (try? isUpdating()) ?? true
        return true
    }

    static func isUpdating(machineDirectory: String) throws -> Bool {
        let directory = try ReleaseDestinationLease.acquire(path: machineDirectory)
        defer { directory.close() }
        return try directory.withDirectory { try MachineUpdateRecord.isPresent(parent: $0) }
    }

    private static func listener() throws -> AdministrativeSetupXPCListener {
        let configuration = try AdministrativeSetupConfiguration.load(path: AdministrativeSetupConfiguration.startupPath)
        let app = configuration.codePolicy.entries.first { $0.role == .app }!
        let listener = try AdministrativeSetupXPCListener(serviceName: AdministrativeSetupConfiguration.serviceName,
            teamID: app.teamID, appIdentifier: app.identifier, appHashes: [app.codeDirectoryHash],
            routing: .init(validateStartup: {}), validateStartup: {}, maximumConnections: configuration.maximumConnections,
            handshakeTimeoutMilliseconds: configuration.installedConnectionTimeoutMilliseconds, onlyReportsUpdate: true)
        try listener.start()
        return listener
    }

    /// The uninstall window gets the same answers as from a service that is busy.
    final class Uninstall: SetupUninstallLane {
        func begin(authorization: Data) throws -> Data { throw SetupRepairError.busy }
        func status() throws -> Data { try SetupUninstallWire.status(.retry) }
        func advance() throws -> UninstallFinalizerHandoff.Armed? { throw SetupRepairError.busy }
        func repair(authorization: Data) throws -> Data { throw SetupRepairError.busy }
        func close() {}
    }
}
