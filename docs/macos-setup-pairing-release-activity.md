# Setup and pairing release activity

The installed setup host and Root pairing endpoint hold references in the machine activity barrier.
A future installer can use this barrier to detect their active operations.
It does not enable update activation.

## Administrative setup

```mermaid
sequenceDiagram
    participant App
    participant Setup as Installed setup host
    participant Activity as Machine activity file
    participant Store as Machine writer
    App->>Setup: Existing authenticated setup operation
    Setup->>Activity: Acquire shared activity
    Setup->>Store: Open and verify current installation
    Setup->>Store: Prepare or inspect account state
    Setup->>Store: Close writer
    opt Explicit service activation
        Setup->>Activity: Exchange shared for exclusive activity
        Setup->>Store: Save the update admission registration
        Setup->>Activity: Take shared activity again
        Setup->>Setup: Register exact retained jobs
        Note over Setup,Store: Writer scopes reopen for verification
    end
    Setup-->>App: Existing result or failure
    Setup->>Activity: Close activity after the reply callback finishes
```

Startup retains shared activity while it validates the protected release and constructs the setup owner.
Idle setup owners retain no shared lock and no machine writer.
Every scoped operation acquires activity before opening its writer.
The native endpoint retains another reference through authorization, response encoding, and the reply callback.
Service activation retains activity across both writer scopes and native registration between them.
There is one exception, before the first job starts. See [Update admission registration](#update-admission-registration).
An exclusive owner refuses new setup work before the writer opens. A later explicit retry uses fresh state.
Failures release activity without replaying an operation or changing committed progress.

### Update admission registration

Setup registers the update admission of an account after it saves the account in the inventory and before the first job starts.
Setup gives its shared activity back and takes exclusive activity for this step. It keeps the setup owner lock for the whole time.
All shared references of the same setup operation are not valid during this step. They are valid again after it.
Setup checks the installed release before the exclusive step. Inside the step it only compares.

| Installation | Result |
| --- | --- |
| No registration, and launchd shows that no service is loaded | Setup creates the first registration. |
| A registration without this account | Setup adds the account. |
| No registration, but services already started | Setup saves no registration. Commands and uninstall work. An in-place update needs an uninstall and a new setup first. |
| launchd does not say whether a service is loaded | The step fails and no job starts. |

Open requests, commands, a phone pairing that is not finished, and other Remozio work keep the exclusive lock away. Setup waits up to one second.
Then the run ends with the result "busy" and no job starts. The user can finish the other work and continue.
An uninstall can start while Setup changes the lock. Then Setup stops before the first job.
After an error, Setup recovers a half-finished first registration under the same exclusive lock. After a stop, the next start recovers it.

## Root pairing lifetime

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Staged: Existing administrator-authorized proposal
    Staged --> Staged: Human compares the transcript
    Staged --> Committing: Existing confirmation and biometric proof
    Committing --> Idle: Durable commit and receipt reply finish
    Staged --> Idle: Cancel, disconnect or endpoint destruction
    Staged --> Idle: Original deadline expires or clock becomes invalid
```

Each staged attempt retains an independent shared reference.
Cancelling one connection cannot release another connection's reference.
Each pairing invocation also retains activity through its reply, including commit after the staged reference closes.
A lost reply still requires receipt reconciliation. Activity cleanup cannot undo an enrollment or authorize another commit.

A bounded timer checks the existing continuous authority clock once per second while an attempt remains staged.
Expiry uses the original monotonic deadline, including elapsed time during sleep. It does not extend the transcript or enrollment lifetime.
The timer discards only uncommitted Root setup state. It creates no enrollment, receipt, or automatic retry.
Commit continues to check its own deadline before and after its durable operation.

The pairing access reads the journal's current barrier at invocation time.
This preserves installed startup order: pairing access can be constructed before command registration attaches the machine barrier.

## Evidence and remaining work

Ordinary-owner tests cover idle setup, exclusive refusal, failure cleanup, changed metadata, and both service registration scopes.
Pairing tests cover independent attempts, reply ownership, cancellation, destruction, timer expiry, invalid clock progress, and late barrier attachment.
The existing enrollment, administrator, proof, receipt and checkpoint tests remain required.
These controls use fixture identities and logical registration. They do not establish installed Root behavior or native administrator consent.

No new authorization prompt, biometric operation, pairing reset, automatic drain, or command limit is introduced.
The app, transport, gateway, GUI permits and other role work still need complete coordinated quiescence.
The protected installer still needs activation, compatibility checks, one durable floor commit, and crash recovery before automatic replacement can be enabled.
Candidate services also need a verified activation-specific startup and health path while ordinary admission remains closed.
An exclusive owner currently blocks ordinary shared startup; releasing exclusion before the final checks cannot substitute for that path.
See [authority activity](macos-authority-release-activity.md) for the protected file and native command cleanup boundary.
