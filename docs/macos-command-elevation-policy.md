# Independent command elevation policy

The user selected a separate Remozio policy on 11 October 2026.
Setup must disclose this authority and configure explicit account and target-user grants.
Remozio does not inherit sudoers restrictions or execution settings.

| Source | Effect |
| --- | --- |
| Enrolled Mac account and configured target UID | Defines a permitted caller and execution target |
| Mac administrator membership | Grants no automatic Remozio access |
| Exact phone approval | Remains required for each command |
| Empty target set | Disables command elevation for this account |
| Missing, unreadable or revoked policy | Prevents execution without a cached-policy or sudo fallback |

## Policy component

`CommandElevationPolicy` encodes bounded canonical CBOR with a version, independent-policy marker, Mac ID, account ID, caller UID, sorted target UIDs, and disclosure acceptance.
It accepts only version 1. Duplicate targets, unknown fields, unsupported versions and missing disclosure acceptance are rejected.
Target UID 0 is supported only through an explicit grant. The caller must be an ordinary account.
The native resolver uses a bounded passwd buffer and group array, preserves the primary group, and sorts distinct supplementary groups.

The policy checks the authenticated Mac/account scope and caller UID before target resolution.
A capture recheck also requires matching real and effective caller UIDs and a currently allowed target UID.
The policy does not trust the submitted target name or group list. The native resolver obtains the current UID, primary GID, supplementary groups and account name from the OS.
Capture validation rejects changed groups, GID or account name, and fails if the account cannot be resolved.

```mermaid
flowchart TD
    S[Setup disclosure and account selection: pending] --> P[Root-owned account policy]
    P --> A[Check exact scope, caller and requested target]
    Q[Serial receiver: original authenticated attempt] --> A
    A --> C[Capture exact command and OS target]
    C --> B[Phone approval and durable consumption]
    B --> R[Reload policy and recheck captured caller and target]
    R --> E[Existing final identity checks and gated dispatch]
```

The diagram shows the component composition. The application does not yet install or activate protected command dispatch.
The production loader requires existing Root-owned private metadata and protected ancestors.
Decoding arbitrary bytes does not establish installation provenance or grant execution authority.

## Changing the allowed users after setup

The app can read and change the list of target users on its authenticated connection to Root. Mac Settings does not use this yet.
[Issue 1430](https://github.com/rock3r/remozio/issues/1430) adds the Settings row.

Reading needs no password. A change needs an administrator authorization. Root checks it before the change and again inside the history transaction.
The app sends the list that it showed and the new list. Root answers with a status and the list that is in force:

| Status | Meaning |
| --- | --- |
| Changed | The new list is in force |
| Current | The new list equals the old one. Nothing was written |
| Stale | The list is no longer the one that the app showed. Nothing was written |
| Unknown user | An added user does not exist on this Mac. Nothing was written |
| Busy | An update or an uninstall has started. Nothing was written |

A new list has 1 to 64 users. A listed user that no longer exists can stay or be removed.

Root makes a change in this order, under the lock that also covers new requests:

1. It adds the event `targetUsersChanged` to the history. The event does not name the users.
2. It replaces the policy file in one step, and only if the file still holds the old policy.
3. It reads the file again and ends each waiting request for a user that is no longer in the list.

A crash after step 1 leaves a history entry without a change. No change can exist without its entry.
A crash after step 2 leaves no waiting request to end, because Root keeps waiting requests only in memory.
A request reads the list again under the same lock, directly before Root stores it. So a request that arrives during a change is either ended by the change or refused.
A command that is approved but not started is stopped by the existing checks before release. A command that already runs keeps running.

After a lost answer, the app must read the list again. It never repeats the change by itself.

Tests cover each status, a denied or missing authorization, a failure before and after the file change, waiting requests for a removed and for a kept user, and a request that arrives during a change.
They use fixture stores and an ordinary account. No test has changed the list of an installed Remozio yet.

## Setup disclosure and remaining integration

Setup must explain that Remozio can allow a command that sudoers would refuse.
The user must choose the enrolled caller account and allowed target users. Do not infer grants from administrator membership.
Machine-specific grants are scoped to their Mac and account; importing shared setup configuration does not transfer those grants.

`CurrentCommandElevationPolicy` retains only the protected loader and configured Mac, account and caller scope. It reloads grants for each resolution and validation. A failed read has no cached fallback.

The journal admission overload uses the original authenticated handshake scope and caller UID. It checks grants before filesystem capture. It rechecks the capture before and after trusted draft construction, before publishing the request.

The execution overload checks the policy scope against the current journal before creating a controller. It supplies the fresh validator to the existing pre-spawn and pre-release checks. The callback reads the protected policy without journal reentry.

The serial receiver worker has a current-policy constructor. It passes the original authenticated attempt to the journal operation. It retains one receive queue and the shared journal, clock and epoch.
The trusted stream-metadata factory runs after grant checks, inside admission. A factory failure returns typed uncertainty before filesystem capture. Imported resources close; borrowed caller descriptors remain open. An ordinary account cannot construct the production worker.

The [native account credential path](macos-native-account-credentials.md) preserves the full captured identity through native initialization.
Before activating execution, complete protected service registration and the production child measurement in [issue 298](https://github.com/rock3r/remozio/issues/298). Preserve the full OS group identity; do not truncate groups or silently reject Root targets.
The existing enrollment, signature, capture, caller-lifetime, durable-consumption and execution checks remain required.
The 1Password and Little Snitch adapter contracts remain unchanged.

Tests cover scope and account isolation, target removal, disabled grants, captured caller changes, rejected encodings and unprivileged protected-file loading.
Journal fixtures also cover policy rejection before capture, actual OS credential capture, revocation during draft construction and read failures at each admission check. They verify that failed admission creates no request reservation or audit event. Receiver fixtures also cover grant revocation between requests, stream-metadata failure, typed replies and a healthy queue after denial.
These fixtures use internal identity seams; they do not prove installed Root execution.
No privileged service was installed or launched for these checks.

## Protected command startup record

`AuthorityCommandStartupConfiguration` composes the existing request, wake and presence configuration.
It derives the Mac ID, account ID and caller UID from that record.
The command service has a distinct name. Its protected policy must match the same scope.
An empty target set is valid and disables command elevation.

The version 1 record uses canonical CBOR. Unknown fields, unsupported versions and noncanonical encodings fail.
It advertises the implemented mapped terminal and pipe profiles, with current-job controls and capture schema 3.
It does not advertise legacy profiles.

The record bounds admission sizes, sessions, reply waits, ancestry and the minimal environment.
An ancestry limit of zero disables ancestry capture.
The approval lifetime is configurable. It does not limit command runtime.
Descriptions redact the paths and environment.
The production loader requires a Root-private file with protected ancestors.

Decoding this record does not prove installation or grant execution authority.
It does not register a service or start a receiver.
Protected registration and dispatch integration remain pending.
The native target-group experiment remains an activation gate.

Nine tests cover canonical decoding, protocol declarations, scope, bounds, redaction and ordinary-account loading refusal.
Startup also sizes pipe and terminal records with the actual codecs, including its configured environment and the request wrapper.
This rejects permanently unusable budgets. Larger command records remain subject to the configured limits.
The sizing examples carry no OS provenance or execution authority.
