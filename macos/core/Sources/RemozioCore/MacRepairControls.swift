import Foundation
import Observation

/// Asks the setup service to set aside the files that stop it. The service checks again if a repair can work.
@MainActor @Observable
public final class MacRepairControls {
    public enum State: Equatable, Sendable {
        case ready, working
        /// The number of files that Remozio moved to its protected folder.
        case repaired(Int)
        case failed(SetupUninstallReplyError)
    }

    public private(set) var state = State.ready
    @ObservationIgnored private let openChannel: @MainActor () async throws -> MacSetupRecoveryChannel
    @ObservationIgnored private let makeAuthorization: @MainActor () throws -> SetupOperatorAuthorization

    public convenience init() {
        self.init(openChannel: { try await MacAccountSetupConnection.openRecoveryClient(lane: .uninstall) },
                  makeAuthorization: SetupOperatorAuthorization.native)
    }

    init(openChannel: @escaping @MainActor () async throws -> MacSetupRecoveryChannel,
         makeAuthorization: @escaping @MainActor () throws -> SetupOperatorAuthorization, state: State = .ready) {
        self.openChannel = openChannel
        self.makeAuthorization = makeAuthorization
        self.state = state
    }

    public var canStart: Bool {
        switch state {
        case .ready: true
        case .failed(let problem): problem != .notRepairable
        case .working, .repaired: false
        }
    }

    public func repair() async {
        guard canStart else { return }
        state = .working
        do {
            // Check before the authorization prompt, so nobody types a password for a repair that cannot start.
            try await withChannel { _ in }
            let grant = try makeAuthorization()
            defer { grant.close() }
            try await grant.prepare()
            // The prompt can stay open longer than a Setup connection can be idle.
            state = .repaired(try await withChannel { try await $0.repairSavedState(readAuthorization: grant.readForm) })
        } catch { state = .failed(MacUninstallControls.problem(error)) }
    }

    private func withChannel<Value: Sendable>(_ body: (MacSetupRecoveryChannel) async throws -> Value) async throws -> Value {
        let channel = try await openChannel()
        do {
            switch try await channel.uninstallStatus() {
            case .repairAvailable: break
            case .retry: throw SetupUninstallReplyError.repairBusy
            default: throw SetupUninstallReplyError.notRepairable
            }
            let value = try await body(channel)
            await channel.close()
            return value
        } catch {
            await channel.close()
            throw error
        }
    }
}
