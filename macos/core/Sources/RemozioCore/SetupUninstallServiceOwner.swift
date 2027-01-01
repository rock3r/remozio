import Darwin
import Foundation
import Security

/// The installed service owns the drain independent of the XPC connection that started it.
/// The lock serializes the uninstall selectors with the background drain.
final class SetupUninstallServiceOwner: @unchecked Sendable {
    private let lock = NSLock()
    private let openCoordinator: () throws -> UninstallDrainCoordinator
    private let requireFenceAbsent: () throws -> Void
    typealias VerifyHost = @Sendable (SetupUninstallDiagnostics.Operation?) throws -> Void
    typealias ProveHost = @Sendable (SetupUninstallDiagnostics.Operation, SetupUninstallHostProof,
                                     SetupUninstallHostProof.Scope?) throws -> SetupUninstallHostProof.Snapshot?
    /// Setup owns the activity barrier and the host checks that a repair needs.
    struct Repair: Sendable {
        let isAvailable: @Sendable () throws -> Bool
        let perform: @Sendable () throws -> Int
    }
    private let verifyHost: VerifyHost
    private let repair: Repair?
    private let proveHost: ProveHost?
    private let admissionReopened: @Sendable () -> Void
    private let removalPolicy: AuthorityCodePolicy?
    private var coordinator: UninstallDrainCoordinator?
    private var session: UninstallDrainCoordinator.Session?
    private var worker: Task<Void, Never>?
    private var retriedIO = false
    private var quiescenceHeld = false
    private var drainDeadline: ContinuousClock.Instant?
    private var timedOut = false
    private var needsRecovery = false
    private let maximumWait: Duration = .seconds(60)
    private var closed = false

    convenience init(configuration: AdministrativeSetupConfiguration, verifyHost: @escaping VerifyHost,
                     proveHost: @escaping ProveHost, repair: Repair,
                     admissionReopened: @escaping @Sendable () -> Void) {
        self.init(openCoordinator: { try UninstallDrainCoordinator.open(configuration: configuration) },
            requireFenceAbsent: {
                let placement = try ReleaseDestinationLease.acquire(path: configuration.machineDirectory)
                try placement.withDirectory { try UninstallDrainJournal.requireAbsent(parent: $0) }
            }, verifyHost: verifyHost, proveHost: proveHost, repair: repair, admissionReopened: admissionReopened,
            removalPolicy: configuration.codePolicy)
    }

    private init(openCoordinator: @escaping () throws -> UninstallDrainCoordinator,
                 requireFenceAbsent: @escaping () throws -> Void,
                 verifyHost: @escaping VerifyHost, proveHost: ProveHost? = nil, repair: Repair? = nil,
                 admissionReopened: @escaping @Sendable () -> Void, removalPolicy: AuthorityCodePolicy? = nil) {
        self.openCoordinator = openCoordinator; self.requireFenceAbsent = requireFenceAbsent
        self.verifyHost = verifyHost; self.proveHost = proveHost; self.repair = repair
        self.admissionReopened = admissionReopened; self.removalPolicy = removalPolicy
    }

    // Ordinary-owner fixtures drive the same service critical section and worker tick.
    static func openOwned(coordinator: UninstallDrainCoordinator,
                          requireFenceAbsent: @escaping () throws -> Void = { throw UpdateAdmissionBarrierError.busy },
                          repair: Repair? = nil, admissionReopened: @escaping @Sendable () -> Void = {})
        throws -> SetupUninstallServiceOwner {
        try openOwned(opening: { coordinator }, requireFenceAbsent: requireFenceAbsent, repair: repair, admissionReopened: admissionReopened)
    }

    static func openOwned(opening openCoordinator: @escaping () throws -> UninstallDrainCoordinator,
                          requireFenceAbsent: @escaping () throws -> Void = { throw UpdateAdmissionBarrierError.busy },
                          repair: Repair? = nil, admissionReopened: @escaping @Sendable () -> Void = {})
        throws -> SetupUninstallServiceOwner {
        try RuntimeMaintenanceOwnedControl.require()
        return .init(openCoordinator: openCoordinator, requireFenceAbsent: requireFenceAbsent,
            verifyHost: { _ in }, repair: repair, admissionReopened: admissionReopened)
    }

    private func checkedCoordinator(uninstallOperation: SetupUninstallDiagnostics.Operation? = nil,
                                    willOpen: () -> Void = {}) throws -> UninstallDrainCoordinator {
        try checkedCoordinator(verifying: { try verifyHost(uninstallOperation) }, willOpen: willOpen)
    }

    private func checkedCoordinator(verifying check: () throws -> Void,
                                    willOpen: () -> Void) throws -> UninstallDrainCoordinator {
        guard !closed else { throw JournalLeaseError.closed }
        try check()
        if let coordinator { return coordinator }
        willOpen()
        let opened = try openCoordinator()
        coordinator = opened
        return opened
    }

    func start() {
        lock.withLock {
            guard !closed, session == nil, worker == nil else { return }
            // Normal startup performs no open or lock for uninstall. Recover only a retained fence.
            do {
                try requireFenceAbsent()
            } catch UpdateAdmissionBarrierError.busy {
                scheduleDrainLocked()
            } catch {
                // Normal admission checks the same path and fails closed. Status reports the checked read failure.
            }
        }
    }

    /// Setup saves a registration for an installation that had none. Status answers `retry` during `register`, because the
    /// half-written files look like damage. A coordinator from before expects no registration, so the next use opens a new one.
    func duringFirstRegistration(_ register: () throws -> Void) rethrows {
        try lock.withLock {
            defer { if session == nil, worker == nil { coordinator = nil } }
            try register()
        }
    }

    func begin(authorization: Data, invocation: XPCInvocationGuard,
               willStage: (SetupUninstallDiagnostics.Stage) -> Void) throws -> UninstallDrainStatus {
        try lock.withLock {
            guard session == nil else { throw UninstallDrainError.alreadyStarted }
            willStage(.verifyHost)
            let coordinator = try checkedCoordinator(uninstallOperation: .begin) { willStage(.openCoordinator) }
            session = try coordinator.begin(authorization: authorization, invocation: invocation, willStage: willStage)
            timedOut = false
            needsRecovery = false
            drainDeadline = nil
            scheduleDrainLocked()
            return .admissionClosed
        }
    }

    /// Returns the number of files that were set aside. Setup opens normal work again after it.
    func repair(authorization: Data, invocation: XPCInvocationGuard,
                willStage: (SetupUninstallDiagnostics.Stage) -> Void) throws -> Int {
        try lock.withLock {
            willStage(.verifyHost)
            guard !closed else { throw JournalLeaseError.closed }
            try verifyHost(.repair)
            return try repairLocked(authorize: {
                try UninstallDrainCoordinator.requireAdministrator(authorization: authorization, invocation: invocation, willStage: willStage)
            }, willStage: willStage)
        }
    }

    func repairOwned(authorize: () throws -> Void) throws -> Int {
        try RuntimeMaintenanceOwnedControl.require()
        return try lock.withLock { try repairLocked(authorize: authorize, willStage: { _ in }) }
    }

    private func repairLocked(authorize: () throws -> Void, willStage: (SetupUninstallDiagnostics.Stage) -> Void) throws -> Int {
        guard let repair else { throw AdministrativeSetupError.unavailable }
        guard session == nil, worker == nil, !needsRecovery else { throw UninstallDrainError.alreadyStarted }
        try requireFenceAbsent()
        try authorize()
        willStage(.repair)
        let count: Int
        do { count = try repair.perform() }
        catch let error as UpdateAdmissionRepair.Failure {
            Self.recordRepairFailure(error)
            throw SetupRepairError.notRepairable
        } catch where (error as? ReleaseActivityError) == .busy || (error as? JournalLeaseError) == .busy
            || (error as? UpdateAdmissionBarrierError) == .busy || UninstallDrainStatus.readFailure(error) == .retry {
            Self.recordRepairFailure(error)
            throw SetupRepairError.busy
        }
        // The old coordinator was bound to the state before the repair.
        coordinator = nil
        admissionReopened()
        return count
    }

    private static func recordRepairFailure(_ error: any Error) {
        SetupUninstallDiagnostics(.repair, stage: .repair).failed(error, reply: nil)
    }

    func advance(invocation: XPCInvocationGuard, proof: SetupUninstallHostProof,
                 willStage: (SetupUninstallDiagnostics.Stage) -> Void)
        throws -> UninstallFinalizerHandoff.Armed? {
        try lock.withLock {
            willStage(.verifyHost)
            guard let removalPolicy else { throw AdministrativeSetupError.unavailable }
            var snapshot: SetupUninstallHostProof.Snapshot?
            _ = try checkedCoordinator(verifying: {
                if quiescenceHeld, let session, let proveHost {
                    let reused = try proof.tryReuse(scope: { try session.hostProofScope(invocation: invocation) },
                        verify: { scope in _ = try proveHost(.prepareFinalizer, proof, scope) })
                    if !reused { snapshot = try proveHost(.prepareFinalizer, proof, nil) }
                } else {
                    proof.clear()
                    try verifyHost(.prepareFinalizer)
                }
            }) { willStage(.openCoordinator) }
            willStage(.finalizerQuiescence)
            if timedOut { throw UninstallDrainError.activityTimedOut }
            guard !needsRecovery else { throw PackageBootstrapError.uninstallRecoveryRequired }
            guard let session else { throw AdministrativeSetupError.unavailable }
            guard quiescenceHeld else { return nil }
            let armed = try session.prepareFinalizer(invocation: invocation, policy: removalPolicy, beforeArm: {
                proof.clear()
                willStage(.verifyHost)
                try verifyHost(.prepareFinalizer)
            }, willStage: willStage)
            if armed == nil, let snapshot, let scope = try session.hostProofScope(invocation: invocation) {
                proof.retain(snapshot, scope: scope)
            }
            return armed
        }
    }

    func status(invocation: XPCInvocationGuard, proof: SetupUninstallHostProof,
                diagnostic: inout SetupUninstallDiagnostics) throws -> UninstallDrainStatus {
        try withStatusLock {
            do {
                diagnostic.begin(.verifyHost)
                let current: UninstallDrainCoordinator
                if !closed, let proveHost, let session, let coordinator, quiescenceHeld,
                   try proof.tryReuse(scope: { try session.hostProofScope(invocation: invocation) },
                                      verify: { scope in _ = try proveHost(.status, proof, scope) }) {
                    current = coordinator
                } else {
                    proof.clear()
                    current = try checkedCoordinator(uninstallOperation: .status) { diagnostic.begin(.openCoordinator) }
                }
                let status = statusLocked(try current.status(invocation: invocation) { diagnostic.begin($0) })
                if status != .removalCommitted { proof.clear() }
                return status
            } catch let error where error is XPCPeerPolicyError || error is UninstallRemovalPermission ||
                (error as? UninstallDrainError) == .wrongPeer {
                throw error
            } catch {
                proof.clear()
                diagnostic.failed(error, reply: nil, fallback: true)
                let readFailure = UninstallDrainStatus.readFailure(error)
                // Refuse an unreadable scope even when registration cannot be reconstructed at startup.
                guard !closed else { throw JournalLeaseError.closed }
                diagnostic.begin(.fallbackHost)
                try verifyHost(.status)
                diagnostic.begin(.fallbackOperator)
                try UninstallDrainCoordinator.requireOperator(invocation)
                diagnostic.begin(.fallbackFence)
                return Self.status(readFailure: readFailure, requireFenceAbsent: requireFenceAbsent, repairIsAvailable: repairIsAvailable)
            }
        } busy: {
            diagnostic.begin(.operatorIdentity)
            try UninstallDrainCoordinator.requireOperator(invocation)
            return .retry
        }
    }

    /// An uninstall record means that an uninstall must be recovered. Without one, Remozio itself needs a repair.
    static func status(readFailure: UninstallDrainStatus, requireFenceAbsent: () throws -> Void,
                       repairIsAvailable: () -> Bool = { false }) -> UninstallDrainStatus {
        do {
            try requireFenceAbsent()
            guard readFailure == .recoveryRequired else { return readFailure }
            return repairIsAvailable() ? .repairAvailable : .repairRequired
        } catch UpdateAdmissionBarrierError.busy { return readFailure }
        catch { return .readFailure(error) }
    }

    /// A state that cannot be read cannot be repaired either.
    private func repairIsAvailable() -> Bool { (try? repair?.isAvailable()) ?? false }

    private func statusLocked(_ status: UninstallDrainStatus) -> UninstallDrainStatus {
        guard !needsRecovery else { return .recoveryRequired }
        guard !quiescenceHeld else { return status }
        switch status {
        case .inactive where timedOut: return .activityTimedOut
        case .admissionClosed, .activityQuiesced, .removalCommitted:
            // A verified read can resume a parked worker. The durable fence remains closed.
            scheduleDrainLocked()
            return .admissionClosed
        case .recoveryRequired:
            // An open coordinator reports its own failed read, also when no uninstall started.
            return Self.status(readFailure: status, requireFenceAbsent: requireFenceAbsent, repairIsAvailable: repairIsAvailable)
        case .inactive, .retry, .repairRequired, .repairAvailable, .cancelOnly, .activityTimedOut:
            return status
        }
    }

    func statusOwned() throws -> UninstallDrainStatus {
        try RuntimeMaintenanceOwnedControl.require()
        return try withStatusLock {
            statusLocked(try checkedCoordinator().statusOwned())
        } busy: {
            .retry
        }
    }

    private func withStatusLock(_ read: () throws -> UninstallDrainStatus,
                                busy: () throws -> UninstallDrainStatus) rethrows -> UninstallDrainStatus {
        guard lock.try() else { return try busy() }
        defer { lock.unlock() }
        return try read()
    }

    func cancelOwned(observe: () throws -> UninstallDrainCoordinator.Caller, authorizeRecovery: () throws -> Void) throws {
        try RuntimeMaintenanceOwnedControl.require()
        _ = try lock.withLock {
            try cancelLocked { try $0.cancelOwned(observe: observe, authorizeRecovery: authorizeRecovery) }
        }
    }

    func drainOnceOwned() throws -> Bool {
        try RuntimeMaintenanceOwnedControl.require()
        return drainOnce()
    }

    private func cancelLocked(_ perform: (UninstallDrainCoordinator.Session) throws -> Void) throws -> UninstallDrainStatus {
        let coordinator = try checkedCoordinator()
        if let session {
            try perform(session)
        } else if let temporary = try coordinator.resumeForCancellation() {
            // A cancellation-only session must never become the worker's service-owned drain.
            defer { temporary.close() }
            try perform(temporary)
        } else {
            return .inactive
        }
        session = nil
        quiescenceHeld = false
        worker?.cancel(); worker = nil
        admissionReopened()
        return .inactive
    }

    func disconnected(_ incarnation: UUID) {
        lock.withLock { session?.detachCaller(incarnation) }
    }

    func close() {
        lock.withLock {
            closed = true
            worker?.cancel(); worker = nil
            session?.close(); session = nil
        }
    }

    private func scheduleDrainLocked() {
        guard worker == nil else { return }
        retriedIO = false
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.drainOnce() == true else { return }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func drainOnce() -> Bool {
        lock.withLock {
            // A cancelled tick may have already been waiting for this lock when Cancel finished.
            guard !closed, !Task.isCancelled else { return false }
            let deadline = drainDeadline ?? ContinuousClock.now + maximumWait
            drainDeadline = deadline
            do {
                if session == nil { session = try checkedCoordinator(uninstallOperation: .drain).resume() }
                guard let session else { worker = nil; return false }
                try verifyHost(.drain)
                let progress: UninstallDrainCoordinator.Session.Progress
                do {
                    let diagnostic = SetupUninstallDiagnostics(.drain, stage: .sessionPoll)
                    defer { diagnostic.finishedStage() }
                    progress = try session.poll()
                }
                retriedIO = false
                if progress == .waitingForActivity {
                    if .now >= deadline {
                        try session.abortBeforeRemoval()
                        self.session = nil
                        timedOut = true
                        admissionReopened()
                    } else { return true }
                } else {
                    quiescenceHeld = true
                }
            } catch {
                let deadlineReached = ContinuousClock.now >= deadline
                if UninstallDrainStatus.readFailure(error) == .retry || (error as? UpdateAdmissionBarrierError) == .busy {
                    if !deadlineReached { return true }
                }
                quiescenceHeld = false
                // Give an isolated I/O failure one more tick. Status reads the record independently.
                if !deadlineReached, UninstallDrainStatus.isIOFailure(error), !retriedIO {
                    retriedIO = true
                    return true
                }
                // The fence remains authoritative. The installed recovery path can still inspect the retained operation.
                if deadlineReached { needsRecovery = true }
            }
            worker = nil
            return false
        }
    }
}

protocol SetupUninstallLane: AnyObject {
    func begin(authorization: Data) throws -> Data
    func status() throws -> Data
    func advance() throws -> UninstallFinalizerHandoff.Armed?
    func repair(authorization: Data) throws -> Data
    func close()
}

/// The verified connection can drive an operation owned by Setup.
final class SetupUninstallConnection: SetupUninstallLane {
    private let lock = NSLock()
    private let owner: SetupUninstallServiceOwner
    private let invocation: XPCInvocationGuard
    private let hostProof = SetupUninstallHostProof()
    private var closed = false

    init(owner: SetupUninstallServiceOwner, invocation: XPCInvocationGuard) {
        self.owner = owner; self.invocation = invocation
    }

    func begin(authorization: Data) throws -> Data {
        var diagnostic = SetupUninstallDiagnostics(.begin, stage: .connectionLock)
        do {
            return try lock.withLock {
                guard !closed else { throw JournalLeaseError.closed }
                hostProof.clear()
                guard authorization.count == MemoryLayout<AuthorizationExternalForm>.size else {
                    throw SetupAdministratorAuthorizationError.invalidExternalForm
                }
                diagnostic.begin(.ownerLock)
                let status = try owner.begin(authorization: authorization, invocation: invocation) { diagnostic.begin($0) }
                diagnostic.begin(.response)
                let reply = try SetupUninstallWire.status(status)
                SetupUninstallDiagnostics.recordStatus(status, operation: .begin)
                diagnostic.finishedStage()
                return reply
            }
        } catch {
            diagnostic.failed(error, reply: SetupUninstallReplyError(error))
            throw error
        }
    }

    func repair(authorization: Data) throws -> Data {
        var diagnostic = SetupUninstallDiagnostics(.repair, stage: .connectionLock)
        do {
            return try lock.withLock {
                guard !closed else { throw JournalLeaseError.closed }
                hostProof.clear()
                guard authorization.count == MemoryLayout<AuthorizationExternalForm>.size else {
                    throw SetupAdministratorAuthorizationError.invalidExternalForm
                }
                diagnostic.begin(.ownerLock)
                let count = try owner.repair(authorization: authorization, invocation: invocation) { diagnostic.begin($0) }
                diagnostic.begin(.response)
                let reply = try SetupUninstallWire.repaired(count)
                diagnostic.finishedStage()
                return reply
            }
        } catch {
            diagnostic.failed(error, reply: SetupUninstallReplyError(error))
            throw error
        }
    }

    func advance() throws -> UninstallFinalizerHandoff.Armed? {
        var diagnostic = SetupUninstallDiagnostics(.prepareFinalizer, stage: .connection)
        do {
            let result = try lock.withLock {
                guard !closed else { throw JournalLeaseError.closed }
                return try hostProof.clearingOnFailure {
                    try owner.advance(invocation: invocation, proof: hostProof) { diagnostic.begin($0) }
                }
            }
            diagnostic.finishedStage()
            return result
        } catch {
            diagnostic.failed(error, reply: SetupUninstallReplyError(error))
            throw error
        }
    }

    func status() throws -> Data {
        var diagnostic = SetupUninstallDiagnostics(.status, stage: .connectionLock)
        do {
            return try lock.withLock {
                guard !closed else { throw JournalLeaseError.closed }
                diagnostic.begin(.ownerLock)
                let status = try hostProof.clearingOnFailure {
                    try owner.status(invocation: invocation, proof: hostProof, diagnostic: &diagnostic)
                }
                diagnostic.begin(.response)
                let reply = try SetupUninstallWire.status(status)
                SetupUninstallDiagnostics.recordStatus(status, operation: .status)
                diagnostic.finishedStage()
                return reply
            }
        } catch {
            diagnostic.failed(error, reply: SetupUninstallReplyError(error))
            throw error
        }
    }

    func close() {
        invocation.retireConnection()
        lock.withLock {
            guard !closed else { return }
            closed = true
            hostProof.clear()
            owner.disconnected(invocation.incarnation)
        }
    }
}
