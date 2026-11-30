# One administrator authorization for Mac setup

## Authorization

Use one Root-owned setup run. Before prompting, show the app caller the owner, target account, requested command policy, and transport TLS file custody. The caller must accept the choices before the run starts.

The app opens one authenticated connection and requests the administrator right once. It exports the external form only after the Root handshake. Root checks current rights on that invocation and consumes the offer to admit one ordered run. Close the Authorization Services references after admission. Keep only the run scope in Root memory.

Bind the run to the authenticated peer and connection incarnation, installation and release, owner and target, and ordered plan. Root alone selects the next operation. Before each effect, check the live run scope and keep the existing checks for protected code, admission, the current frame, and exact revision. Admit at most one run per installation. Refuse a second admission while the active run or its worker still owns setup.

Start with a 35-minute absolute monotonic deadline from admission. Use the installed measurement in PR 4 to set the final value. The owner schedules the next step automatically. Revoke after 60 seconds of inactivity while waiting to start a step. The inactivity timer never runs while a worker owns a step.

Native freshness applies when Root admits the compound operation. The deadline applies to the admitted run, which can continue after the native authorization used to start it expires. Its authority covers only the next planned step on that connection. Standalone commands and repair still need their own current native rights. Keep the existing administrator right and its 300-second maximum unchanged. No credential or grant enters storage, replies, or logs. [Administrator authorization](https://github.com/rock3r/remozio/blob/484d28b6/docs/macos-setup-administrator-authorization.md)

## Timing

On the attended build `413c3dcf`, runtime files took about 18 minutes. Start services was still running after more than eight minutes. The client showed an error after 60 seconds while Root continued. Those two stages alone exceeded 300 seconds on that build. [Attended timing](https://github.com/rock3r/remozio/issues/1096#issuecomment-7244357706)

The sample found repeated full signed-release inspection in nested validation callbacks. The separate fix pins protected metadata during repeated checks and verifies signatures at durable boundaries. Its installed timing remains unverified. [Performance fix](https://github.com/rock3r/remozio/pull/1098)

The 35-minute proposal gives room above the observed 26-minute lower bound for account preparation and final readback. It is provisional until the intended installed build has a full measurement. Record each phase, total elapsed time, and prompt count. If a phase stays slow, track its samples in a separate performance issue. Keep such work out of #1096.

## Interruption and recovery

Revoke on cancel, process exit, connection loss, expiry, inactivity, phase failure, policy change, or release change. Also revoke at logout, a fast user switch, a change of console user, or the end of the audit session. Screen lock alone does not revoke a run.

Let in-flight work settle at its existing durable boundary when Setup is still running. The Setup daemon loses the run if it restarts. A lost reply does not repeat a writer. On expiry or interruption, show the interrupted phase. Continue reads protected progress and requests a new administrator authorization and run for the remaining phases. Cover daemon loss and fresh authorization in a recovery test.

Audit admission, each step and result, and revocation with cause and deadline. Record no secret, external form, or grant identifier. Installer and macOS Background Activity approvals remain separate.

## Progress and repair

Show Prepare account, Prepare service accounts, Prepare runtime files, and Start services with pending, running, done, or failed state. Keep required consent and the current stage visible above the action buttons. Publish a redacted progress snapshot on the authenticated status lane without waiting on the running owner. A response timeout shows the last known running stage until status confirms the outcome. A completed setup shows Done.

Root selects the ordinary or retained activation path from protected state. For retained activation, v14 start or resume reports completed only after authenticating both current processes. The UI offers Repair services only for `ordinaryProcessMissing` or `ordinaryNotResponding`. Repair is a separate user action with fresh admin authorization and a fresh same-connection offer. After reconnecting, observe with start before offering repair. [Retained activation](https://github.com/rock3r/remozio/pull/1120), [Observation](https://github.com/rock3r/remozio/pull/1124), [Repair](https://github.com/rock3r/remozio/pull/1125), [Attended UI feedback](https://github.com/rock3r/remozio/issues/1096#issuecomment-7244127782)

## Pull requests

1. Publish redacted phase status and timings without blocking on the active owner.
2. Add Root run admission, single-use scope, expiry, and cancellation. Update `docs/macos-setup-administrator-authorization.md` to define native freshness at admission and run scope afterward.
3. Run the ordered stages through the existing preparation and activation owners under that scope.
4. Connect the one-prompt setup sheet and stage list. Verify the prompt count, timing, and recovery on the intended installed build.
5. Connect the explicit repair action and its typed UI outcomes.
