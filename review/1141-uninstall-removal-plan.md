# #1141 PR 3 — macOS uninstall removal and recovery

Design for review. The current drain uses `UninstallDrainCoordinator`, `UninstallDrainJournal` and `SetupUninstallServiceOwner`. Use the audit activity fix from #1155 when implementing the regression test.

## Full Disk Access comes before the drain

Keep Preview read-only. The installed Setup daemon checks removal capability on the authenticated caller’s live path before it issues a removal offer. Check again before `begin` closes admission, under the same caller and preview validation. If the check reports denied or indeterminate, return a typed result and leave admission, the uninstall journal, jobs, files and accounts untouched. The typed tool explains how to grant Remozio Full Disk Access in System Settings. PR 4 owns the app action. A retry takes a fresh preview and uses the existing administrator authorization.

Check again after acquiring live uninstall exclusion, before committing to removal. A permission change during the reversible drain pauses progress and leaves cancellation available. Recovery checks permission again before any remaining effect. A positive preflight is scoped to the current process and attempt. It cannot grant an administrator right or guarantee that permission will still be present when Open Directory deletes a record.

**Open proof.** The signed launchd daemon deleted both test records with Full Disk Access on macOS 26.6.2. The same daemon received Open Directory error 4001 without it. This proves the deletion path on that VM. It does not identify a read-only permission check. Prove a non-mutating check in the signed Setup daemon before enabling removal. Compare no grant, a fresh grant, and revocation. Include a scoped grant if the supported OS offers one, plus any required daemon restart. Check that the denied and indeterminate cases make no durable changes and that the granted result agrees with the subsequent deletion result in the VM. The product must avoid TCC database reads and writes, private TCC APIs, personal file contents, and creating or deleting a probe user. Root identity, an administrator right, and working Directory Services reads do not prove deletion authority. If a reliable check is unavailable on a supported OS, keep removal unavailable there and bring the platform decision back for review.

[VM proof without Full Disk Access](https://github.com/rock3r/remozio/issues/1141#issuecomment-7309679183) · [VM proof with Full Disk Access](https://github.com/rock3r/remozio/issues/1141#issuecomment-7310282642) · [Apple DTS guidance on Full Disk Access checks](https://developer.apple.com/forums/thread/114452) · [Apple guidance on privacy grants](https://support.apple.com/en-us/149699)

## Phases and ownership

| Phase | Owner and effect |
| --- | --- |
| Preview and confirmation | Root derives the exact scope from protected installation state. The caller echoes the offer and digest. Setup validates the existing administrator right and binds approval to the current release, console user, audit session, connection and preview. |
| Admission closed and activity quiesced | Keep the current drain journal and bounded progress. On restart, re-acquire the live update and activity exclusions. A durable quiesced record alone cannot prove live exclusion. Cancellation can reopen admission before removal is committed. |
| Removal committed | Recheck capability, current caller, exact preview and live quiescence. Persist the immutable removal plan before the first removal effect. Serialize commit and cancellation under the existing owner and fence. Cancellation cannot reopen admission after commit. |
| Services stopped | Boot out exact recorded account jobs and wait for absence within a bound. Retire only the recorded service-user domains. Check processes under the dedicated UIDs independently. Keep the authenticated Setup recovery path and distinguish the executing Setup daemon from stray jobs or processes. |
| Directory records removed | Revalidate name, numeric ID, generated UUID, record kind, local node and installation ownership. Verify all recorded users and their UID processes are absent before deleting groups. Check group identity and membership. A mismatch, ambiguous lookup or unexpected dependency stops removal. |
| Plists and receipts removed | Verify the recorded plist identity and digest before deletion. Forget only the exact package receipt IDs from the approved preview. Verify each result and keep Setup available until the preparation phase is complete. |
| Setup unregistered | The installed app calls `SMAppService.unregister()`. Observe Service Management status, launchd job and process state separately. The signed finalizer must already have the exact authorized handoff before unregister. |
| Files removed and verified | The finalizer removes only the protected installation tree and matching Applications shortcut. Keep sufficient protected recovery state outside the tree being removed until postconditions are verified. No general Root command goes through the handoff. Verify registration, jobs, endpoints, processes, records, receipts, shortcut and paths independently. |

Use the [approved uninstall scope and order](https://github.com/rock3r/remozio/issues/1141#issuecomment-7286147701). The signed installed finalizer surviving unregister is a separate required proof. A successful Directory Services experiment does not cover that handoff.

## Journal and recovery

Keep the existing drain fence present for the entire removal. Extend the protected journal with the immutable plan and an ordered, bounded sequence of effect records. Bind the plan to the machine, installation, release, owner, preview digest and protected file identities. Use canonical encoding and the existing verified publication and directory flush conventions. Store no external authorization form or Full Disk Access assertion. The removal cursor is journal state, not caller input.

For each effect, persist intent, confirm the exact current target, perform at most that effect, verify its postcondition, then persist completion. Once removal starts, compare observed state with the sealed plan and the journal’s expected effects. Rebuilding the original preview for equality would reject the changes removal has already made. A replaced target or other unexplained change stops the run and preserves the fence.

After an interruption, reacquire live exclusions and verify fresh authorization on the resumed interactive invocation. If an intended target is independently verified absent and there is no replacement, record completion. If the exact target remains, resume that step with current authorization. If independent verification fails, stay at the same step. A missing, corrupt or inconsistent record fails closed. After commit, never recreate removed users or reopen admission to simulate a rollback.

An Open Directory 4001 stops the current step and reports that deletion was denied. Help the operator check Full Disk Access, but retain other permission errors as actionable failures. Keep the recorded intent, verified earlier completions and the closed fence. Do not advance to the next record, unregister Setup, or delete recovery files. After permission is restored, verify the same record or its absence and resume once. Earlier effects can already be durable. Recovery is consistent without claiming that separate Open Directory deletes are atomic.

## Verification

- Use the ordinary-owner `RuntimeAuditUpgradeOperation` seam and the existing uninstall drain fixture. Pause inside an actual audit store write while the operation owns exclusive activity. Drive drain from a distinct owner on the same activity file. Verify it returns waiting, cannot publish `activityQuiesced`, and does not start removal. Release the write and its activity, then verify quiescence. Use synchronization gates and no timing sleeps. Retain the #1155 test in the other direction, which covers a drain closing admission before audit acquires activity.
- Inject denial and indeterminate capability before admission. Exercise revocation between the initial check and removal commit, and 4001 on both user and group deletion. Inject interruption around intent publication, effect completion and the completion flush. Verify recovery after restart, stale authorization, conflicting identity, duplicate requests and cancellation at the commit boundary.
- On a signed installed build, verify the capability check and delete/recovery path in the disposable VM. Verify actual Setup unregister and the finalizer handoff separately. PR 4 retains the attended install → Setup → uninstall → reinstall → Setup run.

No source or test changes are part of this review.
