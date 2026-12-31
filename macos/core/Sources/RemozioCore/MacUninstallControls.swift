import Darwin
import Foundation
import Observation

@MainActor @Observable
public final class MacUninstallControls {
    public enum RemovalResult: Equatable, Sendable {
        case completed(fullDiskAccessReset: Bool)
        case unconfirmed
    }

    public private(set) var status: UninstallDrainStatus?
    public private(set) var failure: SetupUninstallReplyError?
    public private(set) var busy = false
    public private(set) var removing = false
    private var confirmed = false
    public private(set) var removalResult: RemovalResult?
    @ObservationIgnored private var current: MacSetupRecoveryChannel?
    @ObservationIgnored private var closed = false
    @ObservationIgnored private let openChannel: @MainActor () async throws -> MacSetupRecoveryChannel
    @ObservationIgnored private let makeAuthorization: @MainActor () throws -> SetupOperatorAuthorization
    @ObservationIgnored private let finishRemoval: @MainActor (UUID, FileHandle) async throws -> Bool

    public convenience init() {
        self.init(openChannel: { try await MacAccountSetupConnection.openRecoveryClient(lane: .uninstall) },
                  makeAuthorization: SetupOperatorAuthorization.native, finishRemoval: Self.finishNativeRemoval)
    }

    init(openChannel: @escaping @MainActor () async throws -> MacSetupRecoveryChannel,
         makeAuthorization: @escaping @MainActor () throws -> SetupOperatorAuthorization,
         finishRemoval: @escaping @MainActor (UUID, FileHandle) async throws -> Bool = { _, _ in
             throw AdministrativeSetupChannelError.invalidMessage
         }) {
        self.openChannel = openChannel
        self.makeAuthorization = makeAuthorization
        self.finishRemoval = finishRemoval
    }

    public var canStart: Bool {
        !busy && !closed && failure == nil && (status == .inactive || status == .activityTimedOut)
    }

    /// A check changes nothing, so it can always be left. After the user confirms, only a failure ends the attempt.
    public var canCancel: Bool { !removing && !confirmed }

    /// Keeps the last failure until the new answer is here.
    public func refresh() async {
        guard !busy, !closed, removalResult == nil else { return }
        busy = true
        defer { busy = false }
        do {
            let channel = try await connection()
            let observation = try await channel.uninstallStatus()
            guard !closed else { return await disconnect() }
            status = observation
            failure = nil
            if observation == .admissionClosed || observation == .activityQuiesced || observation == .removalCommitted {
                try await finishOperation(on: channel)
            } else {
                await disconnect()
            }
        } catch { await report(error) }
    }

    public func uninstall() async {
        guard canStart else { return }
        busy = true
        confirmed = true
        failure = nil
        removalResult = nil
        defer { busy = false; confirmed = false }
        do {
            // Recheck the authenticated service before showing an authorization prompt.
            let preflight = try await connection()
            try await requireStartable(on: preflight)
            await disconnect()
            let channel = try await begin()
            try await finishOperation(on: channel)
        } catch { await report(error) }
    }

    private func requireStartable(on channel: MacSetupRecoveryChannel) async throws {
        let observation = try await channel.uninstallStatus()
        status = observation
        guard observation == .inactive || observation == .activityTimedOut else {
            throw SetupUninstallReplyError.alreadyStarted
        }
    }

    private func begin() async throws -> MacSetupRecoveryChannel {
        try Task.checkCancellation()
        guard !closed else { throw AdministrativeSetupChannelError.closed }
        let grant = try makeAuthorization()
        defer { grant.close() }
        try await grant.prepare()
        // The authorization prompt can stay open longer than the Setup connection's idle lifetime.
        let channel = try await connection()
        try await requireStartable(on: channel)
        status = try await channel.uninstallBegin(readAuthorization: grant.readForm)
        return channel
    }

    private func finishOperation(on channel: MacSetupRecoveryChannel) async throws {
        removing = true
        defer { removing = false; if closed { close() } }
        let deadline = ContinuousClock.now + .seconds(600)
        var remainingSteps = UninstallRemovalPlan.maximumEffects
        while ContinuousClock.now < deadline, remainingSteps > 0 {
            try Task.checkCancellation()
            let observed = try await channel.uninstallStatus()
            status = observed
            switch observed {
            case .admissionClosed, .retry:
                try await Task.sleep(for: .seconds(1))
            case .activityQuiesced, .removalCommitted:
                remainingSteps -= 1
                if let finalizer = try await channel.uninstallAdvance() {
                    status = .removalCommitted
                    defer { try? finalizer.endpoint.close() }
                    do {
                        let reset = try await finishRemoval(finalizer.attempt, finalizer.endpoint)
                        removalResult = .completed(fullDiskAccessReset: reset)
                    } catch { removalResult = .unconfirmed }
                    await disconnect()
                    return
                }
            case .activityTimedOut:
                throw SetupUninstallReplyError.activityTimedOut
            case .inactive, .cancelOnly, .recoveryRequired, .repairRequired, .repairAvailable:
                throw SetupUninstallReplyError.uninstallRecoveryRequired
            }
        }
        throw AdministrativeSetupChannelError.timedOut
    }

    public func close() {
        closed = true
        guard !removing else { return }
        let previous = current
        current = nil
        Task { await previous?.close() }
    }

    public func reportCompletionAfterDismissal(_ report: (Bool) -> Void) {
        guard closed, case let .completed(fullDiskAccessReset)? = removalResult else { return }
        removalResult = nil
        report(fullDiskAccessReset)
    }

    private func connection() async throws -> MacSetupRecoveryChannel {
        if let current { return current }
        guard !closed, !Task.isCancelled else { throw AdministrativeSetupChannelError.closed }
        let opened = try await openChannel()
        guard !closed, !Task.isCancelled else {
            await opened.close()
            throw AdministrativeSetupChannelError.closed
        }
        current = opened
        return opened
    }

    private func disconnect() async {
        let previous = current
        current = nil
        await previous?.close()
    }

    private func report(_ error: any Error) async {
        failure = Self.problem(error)
        await disconnect()
    }

    private static func finishNativeRemoval(_ attempt: UUID, _ endpoint: FileHandle) async throws -> Bool {
        let fd = fcntl(endpoint.fileDescriptor, F_DUPFD_CLOEXEC, 32)
        guard fd >= 0 else { throw JournalLeaseError.system(errno) }
        let channel = try UninstallFinalizerChannel(taking: fd)
        try endpoint.close()
        let deadline = ContinuousClock.now + UninstallFinalizerExecution.maximumLifetime
        try UninstallFinalizerServiceManagement.unregisterLoginItem(
            verifyInstalledApp: MacAccountSetupConnection.requireInstalledUninstallDriver)
        try UninstallFinalizerServiceManagement.unregisterSetup(deadline: deadline,
            verifyInstalledApp: MacAccountSetupConnection.requireInstalledUninstallDriver)
        return try await channel.waitForCompletion(attempt: attempt, until: deadline)
    }

    static func problem(_ error: any Error) -> SetupUninstallReplyError {
        if let failure = error as? SetupUninstallReplyError { return failure }
        if error is SetupAdministratorAuthorizationError { return .authorizationDenied }
        return .unavailable
    }
}

/// Tells the main window that an earlier uninstall stopped halfway, for example because the Mac restarted.
/// It only reads. `MacUninstallControls` continues the uninstall when its sheet opens.
@MainActor @Observable
public final class MacUnfinishedUninstall {
    public private(set) var found = false
    /// No uninstall started, but the service refuses to use the saved state of Remozio.
    public private(set) var needsRepair = false
    /// Remozio can do that repair itself.
    public private(set) var canRepair = false
    /// False until the service answers. Several failed reads count as an answer, because a broken service never gives one.
    public private(set) var checked = false
    @ObservationIgnored private let openChannel: @MainActor () async throws -> MacSetupRecoveryChannel
    @ObservationIgnored private let pause: @MainActor () async throws -> Void

    public convenience init() {
        self.init(openChannel: { try await MacAccountSetupConnection.openRecoveryClient(lane: .uninstall) },
                  pause: { try await Task.sleep(for: .seconds(10)) })
    }

    init(openChannel: @escaping @MainActor () async throws -> MacSetupRecoveryChannel, pause: @escaping @MainActor () async throws -> Void) {
        self.openChannel = openChannel
        self.pause = pause
    }

    /// Looks until the service says that no uninstall is waiting, or until the task is cancelled.
    /// After a restart the service first answers nobody, and then it can be busy with the uninstall itself.
    /// It can also give up an uninstall and let Remozio work again, so an unfinished one is read again.
    public func watch() async {
        var failures = 0
        while !Task.isCancelled {
            let status = await read()
            failures = status == nil ? failures + 1 : 0
            if failures == 3, !Task.isCancelled { checked = true }
            if let status, status != .retry {
                guard !Task.isCancelled else { return }
                // The other states either need no attention or cannot continue from the app.
                canRepair = status == .repairAvailable
                needsRepair = canRepair || status == .repairRequired
                found = status == .admissionClosed || status == .activityQuiesced || status == .removalCommitted
                checked = true
                if !found { return }
            }
            do { try await pause() } catch { return }
        }
    }

    /// The saved state passed the checks again, so an earlier answer about a repair no longer counts.
    public func setupCouldBeRead() { needsRepair = false; canRepair = false }

    private func read() async -> UninstallDrainStatus? {
        guard let channel = try? await openChannel() else { return nil }
        let status = try? await channel.uninstallStatus()
        await channel.close()
        return status
    }
}
