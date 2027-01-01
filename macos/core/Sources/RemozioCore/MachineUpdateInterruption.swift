import Foundation

/// Compares the record with the disk after an interruption and names the next action. It changes nothing.
enum MachineUpdateInterruption {
    enum Layout: Equatable, CaseIterable {
        /// The old app is installed and the new app is the staged copy.
        case old
        /// The old app is installed and there is no staged copy.
        case oldOnly
        /// The new app is installed and the old app is kept.
        case new
        /// The new app is installed and the old app is deleted.
        case newOnly
        /// Anything else. The owner must not guess.
        case neither
    }

    enum Action: Equatable {
        /// Delete the staged copy. Nothing else changed.
        case discardCopy
        /// Open admission again and delete the staged copy.
        case openAdmission
        /// Turn on the services that were on before, open admission and delete the staged copy.
        case turnOnServices
        /// Write "going back" first. Then restore the old app.
        case goBack
        case continueGoingBack
        /// Repeat the steps of this phase and continue to the end.
        case goForward
        /// The disk does not fit the record. Keep admission closed and ask for a repair.
        case stop
    }

    static func layout(_ record: MachineUpdateRecord, installed: UpdateAdmissionLockIdentity?,
                       prepared: UpdateAdmissionLockIdentity?) -> Layout {
        let old = record.previous.bundle, new = record.candidate.bundle
        switch (installed, prepared) {
        case (old, new): return .old
        case (old, nil): return .oldOnly
        case (new, old): return .new
        case (new, nil): return .newOnly
        default: return .neither
        }
    }

    /// Another folder at a recorded path counts as "neither", also when it holds an app with the right name.
    static func layout(_ record: MachineUpdateRecord, installed: ReleaseDestinationLease,
                       prepared: ReleaseDestinationLease) throws -> Layout {
        guard installed.path == record.installed.parent, prepared.path == record.prepared.parent,
              try installed.storedAncestry() == record.installed.ancestry,
              try prepared.storedAncestry() == record.prepared.ancestry else { return .neither }
        func identity(_ directory: ReleaseDestinationLease, _ name: String) throws -> UpdateAdmissionLockIdentity? {
            try directory.preparationCopyExists(name: name) ? directory.storedCopyIdentity(name: name) : nil
        }
        return layout(record, installed: try identity(installed, record.installed.name),
            prepared: try identity(prepared, record.prepared.name))
    }

    static func action(_ phase: MachineUpdateRecord.Phase, layout: Layout) -> Action {
        switch (phase, layout) {
        case (.staged, .old), (.staged, .oldOnly): .discardCopy
        case (.closing, .old), (.closing, .oldOnly): .openAdmission
        case (.stopping, .old), (.stopping, .oldOnly): .turnOnServices
        case (.swapping, .old), (.swapping, .new), (.checking, .old), (.checking, .new): .goBack
        case (.goingBack, .old), (.goingBack, .oldOnly), (.goingBack, .new): .continueGoingBack
        // The owner deletes the old app only in "done".
        case (.saved, .new), (.starting, .new), (.done, .new), (.done, .newOnly): .goForward
        default: .stop
        }
    }
}
