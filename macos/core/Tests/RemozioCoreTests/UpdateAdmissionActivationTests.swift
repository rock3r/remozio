import CryptoKit
import Darwin
import Foundation
import Security
import XCTest
@testable import RemozioCore

/// Real protected stores, files and kernel locks for two accounts of one Mac. Job registration and launchd are simulated.
final class UpdateAdmissionActivationFixture {
    enum Fault: Error { case stopped }

    let bound: BoundAdmissionRegistrationFixture
    let second = LocalAccountIdentity(uid: getuid() + 2000, primaryGroupID: getgid(), directoryID: UUID())
    private(set) var secondAccount: AccountPreparationIntent?
    private let jobs: ProtectedSetupDirectory
    private var privateStates: [Data: ProtectedSetupDirectory] = [:]
    private(set) var registrations = [String]()
    var launchd: [String: SetupServiceStatus.State] = [:]
    var inspected = 0
    var onRegister: (() throws -> Void)?
    var stopAtEnrollment = false
    var didStageFirst: (UpdateAdmissionFirstRegistration.Stage) throws -> Void = { _ in }
    var didStageLater: (UpdateAdmissionFileProvisioning.Stage) throws -> Void = { _ in }
    var duringFirstRegistration: SetupUpdateAdmission.FirstRegistrationScope = { try $0() }

    var machine: UpdateCandidateStorageFixture { bound.machine }
    var store: AccountPreparationFixture { machine.f.f }
    var root: String { store.root.path }
    var firstID: Data { machine.account }
    static let running = SetupServiceStatus.State.running(milliseconds: 10, lastExit: nil)

    /// The saved setup file of an import that reached the services step.
    private(set) var proposal: PortableSetup?

    init(imported: Bool = false) throws {
        guard getuid() > 0, getuid() == geteuid() else { throw XCTSkip("Owned setup stores") }
        bound = try .init(machine: .init(enable: false, enroll: false, admission: true, imported: imported), enable: false)
        let root = bound.machine.f.f.root.path
        guard chmod(root, 0o755) == 0 else { throw JournalLeaseError.system(errno) }
        jobs = try .init(anchor: root, relativePath: "activation-jobs", owner: getuid(), visibility: .sharedMetadata)
        // Setup reads the signed release for a new plan. The fixture has no signed bundle, so the plan exists already.
        try machine.store.retainRuntimeActivation(imported ? importedPlan() : machine.f.plan)
        try machine.store.close()
    }
    private func importedPlan() throws -> RuntimeActivationPlan {
        let setup = try PortableSetup(defaults: .init(presence: .init(idleMilliseconds: 540_000, observationLifetimeMilliseconds: 7000,
            unavailableGraceMilliseconds: 45_000), gateway: GatewaySetupForm().settingsSelection()))
        proposal = setup
        let account = machine.f.account, inventory = try XCTUnwrap(machine.store.inventory())
        let intent = try SharedSetupImportIntent(scope: .init(account: account, inventory: inventory), proposal: setup)
        try store.prepare("machine/SharedSetupImport", .sharedSetupImport)
        let journal = try SharedSetupImportJournal(lease: .init(anchor: root, relativeDirectory: "machine/SharedSetupImport",
            owner: getuid(), ancestorOwner: getuid(), databaseName: "setup-import.sqlite"), owner: getuid(),
            macID: account.macID, installationID: account.installationID, initialize: true)
        defer { try? journal.close() }
        try journal.begin(intent)
        return try .init(account: account, initialization: XCTUnwrap(machine.store.initialization(accountID: account.accountID)),
            runtime: machine.store.runtimePreparation(accountID: account.accountID), inventory: inventory,
            gatewaySettingsRelease: machine.release, importIntent: journal.advance(intent, to: .runtimePublished))
    }
    deinit { jobs.close(); privateStates.values.forEach { $0.close() } }

    func read<Value>(_ body: (PreparationIntentStore) throws -> Value) throws -> Value {
        let opened = try store.open()
        defer { try? opened.close() }
        return try body(opened)
    }
    func registration() throws -> UpdateAdmissionRegistrationRecord? { try read { try $0.updateAdmissionRegistration() } }
    func schema() throws -> Int64 { try read { try $0.retainedRuntimeCompatibilityInputs().schemaVersion } }
    func exists(_ scope: UpdateAdmissionScope) throws -> Bool { FileManager.default.fileExists(atPath: try bound.path(scope)) }
    func hasIntent() throws -> Bool {
        let directory = try bound.directory()
        defer { directory.close() }
        return try UpdateAdmissionFirstRegistrationRecovery.isPending(in: directory)
    }

    /// Another person on this Mac completes every setup step before the services.
    func prepareSecondAccount() throws {
        try read { machine in
            let key = P256.Signing.PrivateKey().publicKey.x963Representation
            let account = try store.resume(machine, store.begin(machine, identity: second), provision: { _ in key })
            let services = try ServiceAccountPlan(account: account, planID: AccountPreparationIntent.randomID(), claims: [
                .init(accountID: account.accountID, role: .transport, number: 20100, userID: UUID(), groupID: UUID()),
                .init(accountID: account.accountID, role: .gateway, number: 20101, userID: UUID(), groupID: UUID())])
            try machine.retainServiceAccountPlan(services); try machine.completeServiceAccountPlan(services)
            let now = Date()
            let material = try RuntimePreparationMaterial.create(services: services, notValidBefore: now.addingTimeInterval(-60),
                notValidAfter: now.addingTimeInterval(600), serviceActivity: .init(services: services,
                    identities: [.transport: .init(testVolume: 1, fileID: 100), .gateway: .init(testVolume: 1, fileID: 101)]),
                auditDeliveryVersion: 1)
            try machine.retainRuntimeMaterial(material.reference); try machine.completeRuntimePublication(material.reference)
            try machine.retainRuntimeActivation(.init(account: account,
                initialization: XCTUnwrap(machine.initialization(accountID: account.accountID)),
                runtime: machine.runtimePreparation(accountID: account.accountID), inventory: XCTUnwrap(machine.inventory()),
                gatewaySettingsRelease: self.machine.release))
            secondAccount = account
        }
    }

    private func privateState(_ accountID: Data) throws -> ProtectedSetupDirectory {
        if let existing = privateStates[accountID] { return existing }
        let name = "activation-private-" + accountID.map { String(format: "%02x", $0) }.joined()
        let created = try ProtectedSetupDirectory(anchor: root, relativePath: name, owner: getuid())
        privateStates[accountID] = created
        return created
    }

    private var operations: RuntimeActivationOperations {
        .init(prepare: { plan, _, _, _, verify, boundary in
            try RuntimeActivationFiles.publish(plan: plan, privateState: self.privateState(plan.accountID), jobs: self.jobs,
                owner: getuid(), verifyCurrent: verify, verifyBoundary: boundary)
        }, validate: { plan, _, _, _, verify, _ in
            for job in [plan.authorityJob, plan.transportJob] {
                try AdministrativeSetupPublication.validateRetained(job.bytes,
                    file: .accountJob(accountID: plan.accountID, role: job.declaration.role), directory: self.jobs,
                    owner: getuid(), verify: verify)
            }
        }, register: { job, verify, _ in
            try verify()
            try self.onRegister?()
            if !self.registrations.contains(job.declaration.label) { self.registrations.append(job.declaration.label) }
            self.launchd[job.declaration.label] = Self.running
        }, didStage: { if self.stopAtEnrollment, $0 == .inventoryEnrolled { throw Fault.stopped } })
    }

    func owner(registers: Bool = true) throws -> SetupAccountOwner {
        let admission = SetupUpdateAdmission(owner: getuid(), installedRelease: machine.release, policy: machine.policy,
            openDirectory: bound.directory, openCustody: {
                try .init(anchor: self.root, relativePath: "machine", owner: getuid(), createIfMissing: false)
            }, validateStore: { _ in }, duringFirstRegistration: { try self.duringFirstRegistration($0) },
            didStageFirst: { try self.didStageFirst($0) }, didStageLater: { try self.didStageLater($0) })
        return try .init(openMachine: { try self.store.open() }, expectedReleaseDigest: store.release,
            resume: { _, _ in throw Fault.stopped }, accountCodePolicy: store.policy, pairingPolicy: .disabled,
            lookupAccount: { uid in
                guard let found = [self.store.identity, self.second].first(where: { $0.uid == uid }) else {
                    throw AdministrativeSetupError.wrongAccount
                }
                return found
            }, activationOperations: operations, releaseActivity: bound.activity(), importedGatewayOperation: .init(
                initialize: { _, _, _, _ in throw Fault.stopped }, activate: { _, _, _, _, _ in throw Fault.stopped }), inspectService: { job in
                self.inspected += 1
                return self.launchd[job.declaration.label] ?? .notLoaded
            }, updateAdmission: registers ? admission : nil)
    }

    @discardableResult
    func activate(_ owner: SetupAccountOwner, uid: uid_t = getuid()) throws -> SetupActivationProgress {
        try owner.resumeActivation(callerUID: uid, expected: XCTUnwrap(owner.activationProgress(callerUID: uid)))
    }
    func run(_ owner: SetupAccountOwner) throws -> SetupRunWire.Outcome {
        let request = try SetupRunWire.Request(targetUID: getuid(),
            enrollment: .init(allowedTargetUIDs: [0], independentPolicyDisclosureAccepted: true), fileCustodyAccepted: true)
        return try owner.executeSetupRunOwned(owner.setupRunBinding(request,
            peer: .init(processID: getpid(), userID: getuid(), auditSessionID: 1), incarnation: UUID(), retainedTarget: nil))
    }

    func caller() -> UninstallDrainCoordinator.Caller {
        .init(peer: .init(processID: 456, userID: 501, auditSessionID: 9), incarnation: UUID(), consoleUID: 501, directoryID: UUID())
    }
    /// Selects the boundary as production does: from the registration that the installation has at this time.
    func openUninstall() throws -> UninstallDrainCoordinator {
        let inventory = try read { try XCTUnwrap($0.inventory()) }
        let preview = UninstallPreview(macID: inventory.macID, installationID: inventory.installationID,
            inventoryRevision: inventory.revision, releaseDigest: inventory.releaseDigest, bundlePath: MachineBootstrap.bundlePath,
            bundleIdentity: .init(testVolume: 1, fileID: 20), protectedRootPath: "/synthetic/remozio",
            applicationEntryIdentity: nil, accounts: [], dedicatedAccounts: [], recordedJobs: [])
        let placement = try bound.directory()
        defer { placement.close() }
        let retained = try PreparationIntentStore(lease: .init(anchor: root, relativeDirectory: "machine", owner: getuid(),
            fileAccess: .readOnlySnapshot), macID: inventory.macID, maximumRecords: 64, initialize: false, opening: .retainedPolicyVerification)
        defer { try? retained.close() }
        if let registration = try retained.uninstallAdmissionRegistration(in: placement, installationID: inventory.installationID,
            releaseDigest: inventory.releaseDigest) {
            return try .openOwned(anchor: root, relativeDirectory: "machine", expected: registration.machine, capture: { preview })
        }
        return try .openLegacyOwned(anchor: root, relativeDirectory: "machine", macID: inventory.macID,
            installationID: inventory.installationID, releaseDigest: inventory.releaseDigest, capture: { preview })
    }
    func assertUninstallDrains(file: StaticString = #filePath, line: UInt = #line) throws {
        let peer = caller(), session = try openUninstall().beginOwned(observe: { peer }) {}
        XCTAssertEqual(try session.poll(), .activityQuiesced, file: file, line: line)
        try session.cancelOwned(observe: { peer })
        session.close()
    }

    /// A process that ends leaves its files behind. Startup then recovers, as `AdministrativeSetupService` does.
    func recoverAtStartup() throws -> UpdateAdmissionFirstRegistrationRecovery.Outcome {
        try withExclusive { directory, custody, token in
            try read { try UpdateAdmissionFirstRegistrationRecovery.recoverInLease(directory: directory, custody: custody,
                owner: getuid(), activity: token, store: $0, verifyHost: { try $0.compareRelease(self.machine.release) }) }
        }
    }
    func withExclusive<Value>(_ body: (ReleaseDestinationLease, ProtectedSetupDirectory, ReleaseActivityToken) throws -> Value) throws -> Value {
        let token = try bound.activity().acquireFirstUpdateAdmissionProvisioning(), directory = try bound.directory()
        let custody = try ProtectedSetupDirectory(anchor: root, relativePath: "machine", owner: getuid(), createIfMissing: false)
        defer { custody.close(); directory.close(); token.close() }
        return try body(directory, custody, token)
    }
}

final class UpdateAdmissionActivationTests: XCTestCase {
    private typealias Fixture = UpdateAdmissionActivationFixture
    private typealias Fault = UpdateAdmissionActivationFixture.Fault

    private func assertStopped(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? Fault, .stopped, file: file, line: line)
        }
    }

    // MARK: First and later accounts

    func testTheFirstAccountIsRegisteredAfterTheInventoryAndBeforeItsFirstJob() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        let other = try f.bound.activity()
        f.onRegister = {
            XCTAssertEqual(try f.registration()?.accounts.map(\.accountID), [f.firstID])
            XCTAssertFalse(try f.hasIntent())
            XCTAssertThrowsError(try other.acquireExclusive()) { XCTAssertEqual($0 as? ReleaseActivityError, .busy) }
            try other.acquireShared().close()
        }
        XCTAssertTrue(try f.activate(owner).jobsRegistered)
        XCTAssertEqual(f.registrations.count, 2)
        XCTAssertEqual(try f.schema(), 16)
        // Activation returned every reference.
        try other.acquireExclusive().close()
        try f.assertUninstallDrains()
    }

    func testARepeatedActivationKeepsTheRegistrationAndNeedsNoExclusiveLock() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        try f.activate(owner)
        let before = try f.registration(), other = try f.bound.activity().acquireShared()
        defer { other.close() }
        XCTAssertTrue(try f.activate(owner).jobsRegistered)
        XCTAssertEqual(try f.registration(), before)
    }

    func testALaterAccountKeepsTheMachineLockAndTheLockOfTheFirstAccount() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        try f.activate(owner)
        let first = try XCTUnwrap(f.registration())
        try f.prepareSecondAccount()
        f.inspected = 0
        XCTAssertTrue(try f.activate(owner, uid: f.second.uid).jobsRegistered)
        let both = try XCTUnwrap(f.registration())
        XCTAssertEqual(both.machine, first.machine)
        XCTAssertTrue(both.accounts.contains(first.accounts[0]))
        XCTAssertEqual(Set(both.accounts.map(\.accountID)), [f.firstID, try XCTUnwrap(f.secondAccount).accountID])
        XCTAssertEqual(f.inspected, 0)
        XCTAssertEqual(f.registrations.count, 4)
        try f.assertUninstallDrains()
    }

    func testACompleteSetupRunRegistersALaterAccount() throws {
        let f = try Fixture()
        try f.prepareSecondAccount()
        let owner = try f.owner()
        defer { try? owner.close() }
        try f.activate(owner, uid: f.second.uid)
        XCTAssertEqual(try f.run(owner), .completed)
        XCTAssertEqual(try f.registration()?.accounts.count, 2)
    }

    // MARK: Services that an older build started

    func testServicesThatStartedWithoutARegistrationKeepTheMacUnregistered() throws {
        for partly in [false, true] {
            let f = try Fixture(), old = try f.owner(registers: false)
            if partly {
                // The Authority runs, but Setup stopped before it saved that both jobs are registered.
                f.onRegister = { if !f.registrations.isEmpty { throw Fault.stopped } }
                assertStopped { try f.activate(old) }
                f.onRegister = nil
                XCTAssertFalse(try f.read { try $0.runtimeActivation(accountID: f.firstID).jobsRegistered })
            } else { try f.activate(old) }
            try old.close()
            try f.prepareSecondAccount()
            let owner = try f.owner()
            defer { try? owner.close() }
            XCTAssertTrue(try f.activate(owner, uid: f.second.uid).jobsRegistered)
            XCTAssertTrue(try f.activate(owner).jobsRegistered)
            XCTAssertNil(try f.registration())
            XCTAssertFalse(try f.exists(.machine))
            XCTAssertEqual(f.registrations.count, 4)
            try f.assertUninstallDrains()
        }
    }

    func testAnEnrolledAccountWhoseJobsAreNotLoadedIsRegisteredTogetherWithTheNextOne() throws {
        let f = try Fixture(), old = try f.owner(registers: false)
        f.stopAtEnrollment = true
        assertStopped { try f.activate(old) }
        f.stopAtEnrollment = false
        try old.close(); try f.prepareSecondAccount()
        let owner = try f.owner()
        defer { try? owner.close() }
        try f.activate(owner, uid: f.second.uid)
        XCTAssertEqual(try f.registration()?.accounts.count, 2)
        XCTAssertTrue(try f.activate(owner).jobsRegistered)
    }

    func testAnUnknownServiceStateStartsNoJobAndSavesNoRegistration() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        f.launchd[f.machine.f.plan.authorityJob.declaration.label] = .unknown
        XCTAssertThrowsError(try f.activate(owner)) { XCTAssertEqual($0 as? SetupUpdateAdmission.Failure, .unknownServiceState) }
        XCTAssertTrue(f.registrations.isEmpty); XCTAssertNil(try f.registration())
        f.launchd = [:]
        try f.activate(owner)
        XCTAssertNotNil(try f.registration())
    }

    func testEveryLoadedStateCountsAsStartedAndAnAccountWithoutAPlanToo() throws {
        let f = try Fixture(), job = f.machine.f.plan.authorityJob
        func selection(_ jobs: [[InstalledAccountJobManifest]?], _ state: SetupServiceStatus.State) throws -> SetupUpdateAdmission.Selection {
            try SetupUpdateAdmission.selection(accountID: f.firstID, registration: nil, jobs: jobs, inspect: { _ in state })
        }
        for state: SetupServiceStatus.State in [.starting, Fixture.running, .stopped(lastExit: nil), .conflicting] {
            XCTAssertEqual(try selection([[job]], state), .startedWithoutRegistration)
        }
        XCTAssertEqual(try selection([[job]], .notLoaded), .first)
        XCTAssertEqual(try selection([[job], nil], .notLoaded), .startedWithoutRegistration)
    }

    // MARK: Other work

    func testOtherWorkMakesTheRunBusyAndStartsNoJobUntilItEnds() throws {
        for later in [false, true] {
            let f = try Fixture(), owner = try f.owner()
            defer { try? owner.close() }
            if later { try f.prepareSecondAccount(); try f.activate(owner, uid: f.second.uid) }
            let before = f.registrations.count
            // An open request on the first account, or its command that still runs, holds a shared reference.
            let request = try f.bound.activity().acquireShared()
            let started = ContinuousClock.now
            XCTAssertEqual(try f.run(owner), .busy)
            XCTAssertLessThan(started.duration(to: .now), .seconds(10))
            XCTAssertEqual(f.registrations.count, before)
            XCTAssertFalse(try f.hasIntent())
            XCTAssertEqual(try f.registration()?.accounts.count, later ? 1 : nil)
            try request.validate()
            request.close()
            XCTAssertEqual(try f.run(owner), .completed)
            XCTAssertEqual(try f.registration()?.accounts.count, later ? 2 : 1)
        }
    }

    func testARequestThatEndsDuringTheWaitLetsTheRunContinue() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        let request = try f.bound.activity().acquireShared()
        f.duringFirstRegistration = { register in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { request.close() }
            try register()
        }
        XCTAssertEqual(try f.run(owner), .completed)
    }

    func testARequestOnTheFirstAccountDuringTheSecondRegistrationIsRefusedForAMoment() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        try f.activate(owner); try f.prepareSecondAccount()
        let authority = try f.bound.activity()
        var refused = 0
        f.didStageLater = { _ in
            XCTAssertThrowsError(try authority.acquireShared()) { XCTAssertEqual($0 as? ReleaseActivityError, .busy) }
            // A registered Authority reads the machine store for each new request and does not wait for it.
            XCTAssertThrowsError(try f.store.open()) { XCTAssertEqual($0 as? JournalLeaseError, .busy) }
            refused += 1
        }
        f.onRegister = { try authority.acquireShared().close(); try f.read { _ in } }
        try f.activate(owner, uid: f.second.uid)
        XCTAssertGreaterThan(refused, 0)
        try authority.acquireShared().close()
    }

    // MARK: Stops and errors

    private func stop(_ name: String, at stage: UpdateAdmissionFirstRegistration.Stage) throws {
        switch (name, stage) {
        case ("staged", .file(.staged)), ("intent", .intentRetained), ("machine", .file(.published(.machine))),
             ("account", .file(.published(.account))), ("row", .rowWritten): throw Fault.stopped
        default: return
        }
    }

    func testAnErrorAtAnyStageOfTheFirstRegistrationIsRecoveredWithoutARestart() throws {
        for name in ["staged", "intent", "machine", "account", "row"] {
            let f = try Fixture(), owner = try f.owner()
            defer { try? owner.close() }
            f.didStageFirst = { try self.stop(name, at: $0) }
            XCTAssertEqual(try f.run(owner), .failed, name)
            XCTAssertTrue(f.registrations.isEmpty, name)
            XCTAssertFalse(try f.hasIntent(), name)
            XCTAssertNil(try f.registration(), name)
            XCTAssertFalse(try f.exists(.machine), name)
            // New work and an uninstall can start again in the same process.
            try f.bound.activity().acquireShared().close()
            try f.assertUninstallDrains()
            f.didStageFirst = { _ in }
            XCTAssertEqual(try f.run(owner), .completed, name)
            XCTAssertNotNil(try f.registration(), name)
        }
    }

    func testAStopAtAnyStageOfTheFirstRegistrationIsRecoveredAtStartup() throws {
        for name in ["staged", "intent", "machine", "account", "row"] {
            let f = try Fixture(), stopped = try f.owner()
            f.stopAtEnrollment = true
            assertStopped { try f.activate(stopped) }
            f.stopAtEnrollment = false
            try stopped.close()
            assertStopped {
                try f.withExclusive { directory, custody, token in
                    try f.read { _ = try UpdateAdmissionFirstRegistration.prepareInLease(directory: directory, custody: custody,
                        owner: getuid(), activity: token, store: $0, installedRelease: f.machine.release, policy: f.machine.policy,
                        verifyCurrent: {}, didStage: { try self.stop(name, at: $0) }) }
                }
            }
            XCTAssertEqual(try f.recoverAtStartup(), name == "staged" ? .absent : .aborted, name)
            let owner = try f.owner()
            defer { try? owner.close() }
            XCTAssertEqual(try f.run(owner), .completed, name)
            XCTAssertNotNil(try f.registration(), name)
        }
    }

    func testAStopAfterTheRegistrationContinuesWithTheSameOne() throws {
        let f = try Fixture(), stopped = try f.owner()
        f.onRegister = { throw Fault.stopped }
        assertStopped { try f.activate(stopped) }
        let saved = try XCTUnwrap(f.registration())
        try stopped.close(); f.onRegister = nil
        let owner = try f.owner()
        defer { try? owner.close() }
        XCTAssertEqual(try f.run(owner), .completed)
        XCTAssertEqual(try f.registration(), saved)
    }

    func testAStopBeforeALaterAccountIsSavedLeavesAFileThatSetupAdoptsAndUninstallAccepts() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        try f.activate(owner)
        let first = try f.registration()
        try f.prepareSecondAccount()
        let scope = UpdateAdmissionScope.account(try XCTUnwrap(f.secondAccount).accountID)
        f.didStageLater = { if case .published = $0 { throw Fault.stopped } }
        assertStopped { try f.activate(owner, uid: f.second.uid) }
        XCTAssertTrue(try f.exists(scope))
        XCTAssertEqual(try f.registration(), first)
        XCTAssertEqual(f.registrations.count, 2)
        try f.bound.activity().acquireShared().close()
        try f.assertUninstallDrains()
        var before = stat(); XCTAssertEqual(lstat(try f.bound.path(scope), &before), 0)
        f.didStageLater = { _ in }
        XCTAssertTrue(try f.activate(owner, uid: f.second.uid).jobsRegistered)
        let added = try XCTUnwrap(f.registration()?.accounts.first { .account($0.accountID) == scope })
        XCTAssertEqual(added.identity.fileID, before.st_ino)
        try f.assertUninstallDrains()
    }

    // MARK: Uninstall

    func testAnUninstallThatStartsInTheGapStopsSetupBeforeAJob() throws {
        for after in [false, true] {
            let f = try Fixture(), owner = try f.owner()
            defer { try? owner.close() }
            let peer = f.caller()
            var session: UninstallDrainCoordinator.Session?
            let begin = { session = try f.openUninstall().beginOwned(observe: { peer }) {} }
            if after {
                // The first registration ended. The uninstall starts before Setup registers a job.
                f.onRegister = { try begin(); throw Fault.stopped }
            } else {
                f.duringFirstRegistration = { register in try begin(); try register() }
            }
            XCTAssertEqual(try f.run(owner), .failed)
            XCTAssertTrue(f.registrations.isEmpty)
            XCTAssertEqual(try f.registration() != nil, after)
            XCTAssertFalse(try f.hasIntent())
            let started = try XCTUnwrap(session)
            XCTAssertEqual(try started.poll(), .activityQuiesced)
            XCTAssertThrowsError(try f.run(owner))
            try started.cancelOwned(observe: { peer })
            f.onRegister = nil; f.duringFirstRegistration = { try $0() }
            XCTAssertEqual(try f.run(owner), .completed)
        }
    }

    func testAnUninstallCheckFromBeforeTheFirstRegistrationDoesNotBlockAnUninstallAfterIt() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        var opened = 0
        let uninstall = try SetupUninstallServiceOwner.openOwned(opening: { opened += 1; return try f.openUninstall() })
        f.duringFirstRegistration = { try uninstall.duringFirstRegistration($0) }
        f.didStageFirst = { _ in XCTAssertEqual(try uninstall.statusOwned(), .retry) }
        XCTAssertEqual(try uninstall.statusOwned(), .inactive)
        try f.activate(owner)
        XCTAssertEqual(try uninstall.statusOwned(), .inactive)
        XCTAssertEqual(opened, 2)
        try f.assertUninstallDrains()
    }

    // MARK: Callers

    private final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?
        var value: Data? { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    }

    func testTheActivationCallOfTheServiceHandsOverItsOwnActivity() throws {
        let f = try Fixture(), owner = try f.owner()
        defer { try? owner.close() }
        let progress = try XCTUnwrap(owner.activationProgress(callerUID: getuid())).bytes
        let form = Data(repeating: 0, count: MemoryLayout<AuthorizationExternalForm>.size)
        func activate() -> Data? {
            let endpoint = AdministrativeSetupXPCEndpoint(owner: owner, verify: { getuid() }, authorize: { _ in }, invalidate: {})
            defer { endpoint.close() }
            let replies = Replies()
            endpoint.activationHello { XCTAssertNotEqual($0, 0) }
            endpoint.activateRuntime(progress, authorization: form) { replies.value = $0 }
            return replies.value
        }
        let request = try f.bound.activity().acquireShared()
        XCTAssertNil(activate())
        XCTAssertTrue(f.registrations.isEmpty)
        request.close()
        XCTAssertNotNil(activate())
        XCTAssertNotNil(try f.registration())
        XCTAssertEqual(f.registrations.count, 2)
    }

    func testAnImportHandsOverTheActivityOfItsReplyAndOfItsReservation() async throws {
        let f = try Fixture(imported: true), owner = try f.owner()
        defer { try? owner.close() }
        let form = Data(repeating: 0, count: MemoryLayout<AuthorizationExternalForm>.size)
        func activate() async throws -> Data? {
            // The first attempt already saves the account in the inventory, so each attempt reads the progress again.
            let expected = try XCTUnwrap(owner.portableImportProgress(callerUID: getuid()))
            let request = try SetupPortableImportOperation(action: .activateRuntime, expected: expected, proposal: XCTUnwrap(f.proposal)).bytes
            let endpoint = AdministrativeSetupXPCEndpoint(owner: owner, verify: { getuid() }, authorize: { _ in }, invalidate: {})
            defer { endpoint.close() }
            endpoint.portableImportHello { XCTAssertNotEqual($0, 0) }
            return await withCheckedContinuation { reply in
                endpoint.performPortableImport(request, authorization: form) { reply.resume(returning: $0) }
            }
        }
        let other = try f.bound.activity().acquireShared()
        let refused = try await activate()
        XCTAssertNil(refused); XCTAssertTrue(f.registrations.isEmpty)
        other.close()
        let completed = try await activate()
        XCTAssertNotNil(completed)
        XCTAssertNotNil(try f.registration()); XCTAssertEqual(f.registrations.count, 2)
    }
}
