import Foundation
import XCTest
@testable import RemozioCore

final class MainWindowStateTests: XCTestCase {
    private func state(_ service: MacSetupServiceState? = .enabled, operation: MacSetupServiceOperation? = nil,
                       notice: MacSetupServiceNotice? = nil, configured: Bool? = true,
                       problem: MacServiceProblem? = nil, destination: RequestDestination? = nil,
                       phones: MainWindowState.Phones? = nil, phonesUnavailable: Bool = false,
                       checkingSetup: Bool = false, unfinishedSetup: Bool = false, unfinishedUninstall: Bool = false,
                       needsRepair: Bool = false, canRepair: Bool = false) -> MainWindowState {
        .init(service: service, operation: operation, notice: notice, configured: configured, checkingSetup: checkingSetup, unfinishedSetup: unfinishedSetup,
            unfinishedUninstall: unfinishedUninstall, needsRepair: needsRepair, canRepair: canRepair, problem: problem, destination: destination,
            phones: phones, phonesUnavailable: phonesUnavailable)
    }

    func testAMacWithoutARunningServiceOffersTheNextSetupStep() {
        let cases: [(MainWindowState, MainWindowState, MainWindowState.Action?)] = [
            (state(nil), .checking, nil), (state(configured: nil), .checking, nil),
            (state(.requiresInstallation, configured: false), .needsInstallation, nil),
            (state(.notFound), .needsReinstallation, nil),
            (state(.notRegistered, configured: false), .needsSetup, .setUp),
            (state(.notRegistered, operation: .registering), .settingUp, nil),
            (state(.notRegistered, notice: .registrationFailed), .setupFailed, .setUp),
            (state(.requiresApproval), .needsSystemApproval, .openSystemSettings),
            (state(.unavailable, notice: .inspectionFailed), .setupUnavailable, .tryAgain),
            (state(.enabled, configured: false), .needsSetup, .setUp),
            (state(.enabled), .notRunning, .checkSetup),
        ]
        for (actual, expected, action) in cases {
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(actual.action, action, "\(expected)")
        }
        // Coming back to the window reads the setup service again. That must not replace the sentence on screen.
        XCTAssertEqual(state(.notRegistered, operation: .inspecting), .needsSetup)
    }

    func testASetupThatStoppedHalfwayOffersToFinishIt() {
        // The services of an unfinished setup never started, so their problems do not matter yet.
        for (configured, problem): (Bool, MacServiceProblem?) in [(false, nil), (true, nil), (true, .notLoaded(startFailed: false))] {
            let actual = state(configured: configured, problem: problem, unfinishedSetup: true)
            XCTAssertEqual(actual, .setupUnfinished)
            XCTAssertEqual(actual.action, .finishSetup)
        }
        XCTAssertEqual(state(.requiresApproval, unfinishedSetup: true), .needsSystemApproval)
        XCTAssertEqual(state(destination: .phones, phones: .init(usable: 1, needNewPairing: 0), unfinishedSetup: true), .ready(phones: 1))
    }

    func testAnUninstallThatStoppedHalfwayOffersToFinishItBeforeAnythingElse() {
        // A restart can come before or after the uninstall removed the service files, so the Mac can look set up or not.
        for (configured, unfinishedSetup): (Bool, Bool) in [(true, false), (false, false), (true, true), (false, true)] {
            let actual = state(configured: configured, problem: .notLoaded(startFailed: false), unfinishedSetup: unfinishedSetup, unfinishedUninstall: true)
            XCTAssertEqual(actual, .uninstallUnfinished)
            XCTAssertEqual(actual.action, .finishUninstall)
        }
        XCTAssertEqual(state(.requiresApproval, unfinishedUninstall: true), .needsSystemApproval)
    }

    /// Neither the setup nor a restart of the services can repair the saved state, so the window offers no action.
    func testASavedStateThatNeedsARepairComesBeforeTheSetupAndTheServices() {
        for (configured, unfinishedSetup): (Bool, Bool) in [(true, false), (false, false), (true, true)] {
            let actual = state(configured: configured, problem: .keepsStopping(.code(78)), checkingSetup: true,
                unfinishedSetup: unfinishedSetup, needsRepair: true)
            XCTAssertEqual(actual, .needsRepair(canStart: false))
            XCTAssertNil(actual.action)
            XCTAssertFalse(actual.working)
        }
        XCTAssertEqual(state(unfinishedUninstall: true, needsRepair: true), .uninstallUnfinished)
        XCTAssertEqual(state(.requiresApproval, needsRepair: true), .needsSystemApproval)
        XCTAssertNil(MainWindowState.needsRepair(canStart: false).action)
        XCTAssertEqual(state(needsRepair: true, canRepair: true).action, .repair)
        XCTAssertEqual(state(destination: .phones, phones: .init(usable: 1, needNewPairing: 0), needsRepair: true), .ready(phones: 1))
    }

    /// After a restart during an uninstall, "Remozio is not running" sent the user to the setup.
    func testAStoppedRemozioIsReportedOnlyAfterTheSetupServiceAnswered() {
        XCTAssertEqual(state(checkingSetup: true), .checking)
        XCTAssertEqual(state(checkingSetup: true, unfinishedUninstall: true), .uninstallUnfinished)
        XCTAssertEqual(state(checkingSetup: true, unfinishedSetup: true), .setupUnfinished)
        XCTAssertEqual(state(problem: .notLoaded(startFailed: false), checkingSetup: true), .services(.notLoaded(startFailed: false)))
        XCTAssertEqual(state(configured: false, checkingSetup: true), .needsSetup)
        XCTAssertEqual(state(checkingSetup: false), .notRunning)
    }

    func testARunningServiceDependsOnlyOnItsPhones() {
        // The setup service can be off or unknown while approvals already work.
        for service: MacSetupServiceState? in [nil, .notRegistered, .requiresApproval, .unavailable, .enabled] {
            func running(_ phones: MainWindowState.Phones?, unavailable: Bool = false,
                         to destination: RequestDestination = .phones) -> MainWindowState {
                state(service, destination: destination, phones: phones, phonesUnavailable: unavailable)
            }
            XCTAssertEqual(running(nil), .checkingPhones)
            XCTAssertEqual(running(nil, unavailable: true), .phonesUnavailable)
            XCTAssertEqual(running(.init(usable: 0, needNewPairing: 0)), .noPhone)
            XCTAssertEqual(running(.init(usable: 0, needNewPairing: 1)), .needsNewPairing)
            XCTAssertEqual(running(.init(usable: 1, needNewPairing: 1)), .ready(phones: 1))
            XCTAssertEqual(running(.init(usable: 1, needNewPairing: 0, name: "Pixel")), .ready(phones: 1, name: "Pixel"))
            XCTAssertEqual(running(.init(usable: 2, needNewPairing: 0)), .ready(phones: 2))
            // A Mac without a usable phone is not ready, also when its owner sits in front of it.
            XCTAssertEqual(running(.init(usable: 1, needNewPairing: 0), to: .localMac), .readyOnThisMac)
            XCTAssertEqual(running(.init(usable: 0, needNewPairing: 0), to: .localMac), .noPhone)
        }
        XCTAssertEqual(MainWindowState.noPhone.action, .pairPhone)
        XCTAssertEqual(MainWindowState.needsNewPairing.action, .showPhones)
        for ready in [MainWindowState.ready(phones: 1), .readyOnThisMac, .checkingPhones, .phonesUnavailable] { XCTAssertNil(ready.action) }
    }

    func testOnlyAMissingServiceOffersAStart() {
        let cases: [(MacServiceProblem, MainWindowState.Action?)] = [
            (.notLoaded(startFailed: false), .startServices), (.notLoaded(startFailed: true), .startServices),
            (.turnedOff, .openSystemSettings), (.keepsStopping(.code(78)), .checkSetup), (.notAnswering, .checkSetup),
            (.conflicting, nil), (.starting, nil),
        ]
        for (problem, action) in cases {
            XCTAssertEqual(state(problem: problem), .services(problem))
            XCTAssertEqual(state(problem: problem).action, action, "\(problem)")
            XCTAssertEqual(state(problem: problem).working, problem == .starting)
        }
    }

    func testAMacIsNotReadyWhileAServiceIsMissing() {
        let phones = MainWindowState.Phones(usable: 1, needNewPairing: 0), missing = MacServiceProblem.notLoaded(startFailed: false)
        for destination in [RequestDestination.phones, .localMac] {
            XCTAssertEqual(state(problem: missing, destination: destination, phones: phones), .services(missing))
        }
        // Before setup is complete or allowed, the next setup step comes first.
        XCTAssertEqual(state(.requiresApproval, problem: missing), .needsSystemApproval)
        XCTAssertEqual(state(configured: false, problem: missing), .needsSetup)
    }

    func testAPhoneThatNeedsANewPairingIsNotUsable() {
        func phone(_ byte: UInt8) -> DeliveryRecipient {
            .init(phoneID: Data(repeating: byte, count: 16), enrollmentEpoch: Data(repeating: byte, count: 16))
        }
        let snapshot = PairedPhoneSnapshot(macID: Data(count: 16), accountID: Data(count: 16), revision: UUID(),
            phones: [phone(1), phone(2)], rePairablePhones: [phone(3)], revocationAvailability: .available,
            gatewayRevocationHealth: .clear, gatewayInconclusiveSinceUnixMillis: nil, repairNotices: [phone(2): .biometricChanged],
            phoneNames: [phone(1).phoneID: "Pixel 11 Pro", phone(2).phoneID: "Old phone"])
        XCTAssertEqual(MainWindowState.Phones(snapshot), .init(usable: 1, needNewPairing: 1, name: "Pixel 11 Pro"))
        // The snapshot keeps a restricted phone in its own list, not in `phones`.
        let restricted = PairedPhoneSnapshot(macID: Data(count: 16), accountID: Data(count: 16), revision: UUID(),
            phones: [], rePairablePhones: [], revocationAvailability: .available,
            gatewayRevocationHealth: .clear, gatewayInconclusiveSinceUnixMillis: nil,
            phonesRequiringNewPairing: [Data(repeating: 4, count: 16)])
        XCTAssertEqual(state(destination: .phones, phones: .init(restricted)), .needsNewPairing)
    }
}
