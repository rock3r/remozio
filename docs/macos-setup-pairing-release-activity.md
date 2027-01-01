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

### Update record

An update in place changes the installed app, its services and the machine store. A power cut can stop it at any point.
`machine-update.json` in the protected machine folder says what the update is about to do. The disk says what happened.
Nothing in production creates this file yet.

| Phase | Next step of the update | After an interruption |
| --- | --- | --- |
| Staged | Check the copy of the new version | Delete the copy |
| Closing | Refuse new work and wait until no work is left | Accept work again |
| Stopping | Stop the services and turn them off | Turn on the services that were on before |
| Swapping | Exchange the two apps | Go back |
| Checking | Start the new services only to check them | Go back |
| Going back | Restore the old app and the services that were on before | Continue to go back |
| Saved | Save the new version as the installed one | Continue to the end |
| Starting | Start the new services | Continue to the end |
| Done | Accept work again and delete the old app | Continue to the end |

Remozio writes each phase before it takes the step. After an interruption, it compares the identities of both apps and their folders with the record.
It stops if they are not the old or the new state. The record has no device numbers, because macOS can change them at a restart.

While the file exists, also when Remozio cannot read it:

- The machine store refuses every write. Reading works.
- An uninstall, a first registration, an added account and a repair do not start.
- The Authority refuses new requests, also after a restart. Requests and commands that are already open can end.
  It does not hold the machine lock for this, because the update needs that lock.
- The setup service changes nothing and tells the app that an update runs. It looks for the file before it reads its
  configuration, before each piece of work and once a second. It stays loaded, because root cannot load it again after an unload.
  When the file is gone, its process ends and macOS starts the service of the installed app.

Transport and the push gateway do not read this file, because they do not run as root. An update must control them with their configuration files.
A damaged file also blocks an uninstall and a repair. The code that creates the file must come with a way to recover from that.

The file blocks new requests from the first phase on. So an update creates it only when it is about to start, and not while a new version only waits.
The copy of the new version and its entry in the machine store come before it, because the store refuses writes after it.
The file can be removed only when the disk shows the finished update or the old app.

A release declares in its manifest that its Authority and its setup service can read this file. An update must not install a release without this declaration.

The update exchanges the whole app, so its code must run from outside the app. Root copies `RemozioSetup` from the installed app to
`/Library/Application Support/RemozioUpdate`, a folder that only root can open. The copy gets its final name only after a check of its signature.
The signature must be the one of the installed setup service. The check runs again before each use.

The system job `dev.sebastiano.remozio.macos.update` runs this copy as root. It exists only while an update is open.
macOS starts it again after each restart of the Mac. If other work holds a lock, the job ends and macOS starts it again after 60 seconds.
After any other error it waits for the next restart, so it never uses the processor in a loop.
The job can continue only an update that did not stop a service yet. Then it deletes the copy of the new version and the record.
In every later phase it leaves the record and changes nothing. Nothing in production starts this job yet.

The start makes four things in a fixed order: the checked copy of the code, the job file, the record and the loaded job.
At the end, the job deletes the record and ends. It cannot wait for its own unload, and it must not delete its own code.
So the setup service does the rest when it starts again. It unloads the job, removes the entry of the deleted version from the machine store,
and deletes the job file, the copy and the folder. It also does this at each start of the Mac.

| The Mac stops after | What is left | Next start of the Mac |
| --- | --- | --- |
| The copy | Copy | The setup service deletes it |
| The job file | Copy, job file | The job finds no record and ends. The setup service deletes both |
| The record | Copy, job file, record | The job continues the update |
| The deletion of the record | Copy, job file | As after the job file |
| The deletion of the job file | Copy or empty folder | The setup service deletes it |

The cleanup checks everything first. It changes nothing while a record exists, or if it finds another file, owner, mode or job than expected.
An uninstall uses the same cleanup as its first step. It makes these checks before it accepts the administrator approval and before it closes the door for new work.
Its last step and the recovery package also refuse to finish while the folder or the job exists.

An update does not start while an uninstall or a first registration is open. The last step of an uninstall deletes the whole folder, with this file.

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
