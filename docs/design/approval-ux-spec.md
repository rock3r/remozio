# Remozio approval UX spec: notification, approval sheet, and design fixes

Status: proposal for the owner. Written 2026-12-13, after the first real Mac and Pixel 7 Pro run.

This spec builds on the approved plan in issue #1184 ("UX simplification plan: macOS and Android"). It does not replace it. Where this spec uses a rule from #1184, it names the rule.

How to read the certainty marks:

- **[source]** means: read in the repository source at commit `6a94a6ac` (local `main`).
- **[docs]** means: read in the Android developer documentation on 2026-12-13.
- **[spec]** means: read in the published product specification (`site/dist/index.html`).
- **[unverified]** means: believed, but not checked in source, in documentation, or on a device.

Nothing in this spec was run on a device.

---

## 1. Summary of the proposed flow

A request appears as a notification that names the command and the Mac. The notification shows the time left and two actions: **Approve** and **Deny**. A tap on the notification, or on Approve, opens one approval sheet. The sheet shows the Mac, the command, the folder, the target user, and the time left. All other detail is collapsed under **Details**. Approve takes one tap and then the system biometric prompt. Deny takes one tap and no biometrics. An approval can never finish from the notification shade: the biometric prompt always runs inside the app. When a request expires before the user saw it, the phone keeps a quiet "Missed request" notification, so a request never disappears silently.

---

## 2. Product framing

This section answers the questions of the product interview in `skills/design-android-ui/references/product-interview.md`. Nobody could answer in this session, so every line below is marked. The owner must confirm the lines marked (inferred).

| Topic | Answer |
|---|---|
| Users | One developer or administrator who owns both the Mac and the phone. (inferred) |
| Situation | The user types a `remozio sudo -- …` command at the Mac. The phone lies on the desk or is in a pocket. The user's attention is on the Mac, not on the phone. (inferred) |
| Job | Confirm "yes, I just ran this" in a few seconds, or refuse a command the user did not expect. |
| Difference from the obvious alternative | The alternative is typing a password into `sudo`. Remozio moves the decision to a second device and binds it to a biometric. (from README) |
| Frequency | Many times a day for an active user. Pairing happens once. (inferred) This matters for motion: see section 9. |
| Form factors | Android phone first. minSdk and targetSdk are 37. [source: `android/app/build.gradle.kts:21-26`] Wide windows already get a navigation rail and a dialog. |
| Constraints to keep | The security invariants in section 4. The words "Approve" and "Deny". The UX rules of #1184. |
| Evidence on hand | The source, the product specification, issues #1184, #1198, #1199, #1180, and the owner's notes from the 2026-12-13 run. No screenshots, no usage data, no user research. |
| Non-goals | No approval from the lock screen. No approval from the notification shade. No settings for timing. iPhone and Linux are not in scope (#1184). |

Product principles that follow from this:

1. **Readable in two seconds.** The user must see "which Mac, which command, as which user" without scrolling.
2. **The safe choice is always one tap away.** Deny and "do nothing" are always safe.
3. **Nothing ends silently.** Every request ends in a state the user can see later.
4. **The phone repairs itself.** The user does not press Reconnect, Refresh, or Retry in the normal path (#1184 rule 9).

---

## 3. Current flow and its problems

The current flow works, but it hides the request and puts detail before the decision.

### What the code does now

1. A push message wakes the phone. The push carries no request detail. [source: `android/app/src/main/kotlin/dev/sebastiano/remozio/android/push/RemozioMessagingService.kt:17-20, 52-61`]
2. The phone posts a generic notification: "Requests may be waiting. Open Remozio to check." [source: `push/AndroidWakeNotifications.kt:54-65`, `res/values/strings.xml:183`]
3. A background worker fetches a signed snapshot from the Mac. [source: `push/RemozioMessagingService.kt:87-104`, `push/StoredWakeFetches.kt:71-89`]
4. For each pending request the phone posts a second notification. This one opens the right request, but it has the same generic text, and it does not alert again. It times out when the authorization time ends. [source: `requests/CommandRequestNotifications.kt:33-55`, `push/AndroidWakeNotifications.kt:30-37, 62-64`]
5. In the app, the request is a card in the **Requests** list. The card title is the Mac name. The card shows status sentences and a "Review request" text button. It does not show the command. [source: `requests/CommandInboxScreen.kt:81-106`]
6. "Review request" opens the inspector, as a bottom sheet under 600 dp width and as a dialog above. [source: `requests/CommandInspection.kt:80-109`]
7. The inspector shows, in this order: a status card with timing sentences, then the Mac and account, then the executable and directory, then one card per argument, then target IDs, environment, streams, terminal, requester, process ancestry, and binding hashes. The Approve and Decline buttons come after all of that, in a fixed area below the list. [source: `requests/CommandInspection.kt:167-351`, `requests/CommandApprovalControls.kt:302-307`]
8. Approve loads the biometric key, shows the system biometric prompt, signs, and sends. Decline signs with a second key that needs no biometrics. [source: `requests/CommandApprovalControls.kt:214-264`]

### Problems

| Problem | Cause in the code |
|---|---|
| The notification says nothing useful. | Both notifications use `request_notification_generic`. [source: `push/AndroidWakeNotifications.kt:57`] |
| A missed request expires silently. | The notification is cancelled by `setTimeoutAfter(remaining)`. Nothing replaces it. [source: `push/AndroidWakeNotifications.kt:64`, `requests/CommandRequestNotifications.kt:37-47`] |
| Timing text comes first and is always alarming. | The status card is the first list item. "Delivery delay is unknown. This request may be older." shows for every request, because `deliveryDelayUnknown` always returns true. [source: `requests/CommandInspection.kt:169`, `requests/RequestStatusCard.kt:75-82`, `phone/core/src/main/kotlin/dev/remozio/phone/requests/RequestStatusTracker.kt:31-32`] |
| The command is spread over many cards. | Each argument is a separate card labelled "Argument N". [source: `requests/CommandInspection.kt:190-194`] |
| The wording is internal. | Examples: "Waiting on the host", "Remozio authorization expired", "Current host presence is unknown.", "Values use display escaping, not shell syntax." [source: `res/values/strings.xml:24, 152, 164, 412`] This breaks #1184 rule 3. |
| Every biometric failure looks the same. | All prompt errors except cancel become "This decision is unavailable. You can try again." [source: `biometrics/CommandBiometricPrompt.kt:84-88`, `res/values/strings.xml:406`] |
| The phone shows "Disconnected" until the user taps Reconnect. | A connection that ends is started again only by `refresh()` or `reconnect()`. The UI offers a manual Reconnect button. [source: `requests/ForegroundCommandConnections.kt:35-42, 74-83`, `requests/CombinedCommandInboxScreen.kt:135-137`] Whether pairing triggers a refresh at the right moment is [unverified]. |
| The time limit is about 60 seconds. | The owner observed this in the run. The phone only reads the remaining time from signed status. Where the Mac sets the value is [unverified]. The fallback value in the phone code is 60 000 ms. [source: `requests/CommandRequestNotifications.kt:40`] |

---

## 4. Security invariants

The new design changes where information appears. It must not change who can decide, with which key, or when. Each row says what the code does today and what the new design must keep.

| # | Invariant | Where enforced today | Rule for the new design |
|---|---|---|---|
| S1 | Approve is signed by a key that needs a strong biometric for every use. | The approval key is an EC P-256 signing key in Android Keystore. It has `setUserAuthenticationRequired(true)` and `setUserAuthenticationParameters(0, AUTH_BIOMETRIC_STRONG)`. Timeout 0 means one authentication per signature. Device credential (PIN, pattern) is not allowed. StrongBox is tried first. [source: `biometrics/AndroidBiometricKeyCreation.kt:51-58, 80-90`] | Approve always ends in a `BiometricPrompt` with a `CryptoObject`. There is no "remember for N minutes". There is no PIN fallback. |
| S2 | The biometric prompt runs only in a resumed activity of the app. | The prompt allows `BIOMETRIC_STRONG` only and uses a `CryptoObject`. It refuses to start unless the activity is resumed. It cancels on `onStop`. It rejects a result that is not of type biometric. [source: `biometrics/CommandBiometricPrompt.kt:48, 72, 76, 113, 134`] | A notification action can open the sheet and start the prompt. It can never produce a signature by itself. No approval from the shade, a widget, a watch, or a background component. |
| S3 | A new fingerprint or face disables the approval key. | `setInvalidatedByBiometricEnrollment(true)`. The UI then asks the user to pair again. [source: `biometrics/AndroidBiometricKeyCreation.kt:85`, `res/values/strings.xml:419`] | Keep. The sheet explains this in one sentence and offers "Pair again". |
| S4 | The approval key works only while the device is unlocked. | `setUnlockedDeviceRequired(true)`. [source: `biometrics/AndroidBiometricKeyCreation.kt:88`] | Keep. No approval surface over the lock screen. |
| S5 | Decline needs no biometrics. It uses a separate key. | The decision key has `setUserAuthenticationRequired(false)` and `setUnlockedDeviceRequired(false)`. Decline is offered only for this key. [source: `decisions/AndroidDecisionKeyCreation.kt:61-68`, `requests/CommandApprovalControls.kt:68-69, 250-255`] | Deny stays one tap without biometrics. The UI must still require an unlocked phone for Deny (section 5 and 7), because the key itself does not. The product specification's review asked for an unlocked-device rule on this key [spec]. The key does not have it today. See open question Q5. |
| S6 | A decision can start only in a foreground activity with a live connection. | `decide()` returns when the activity is not resumed or the connection is not `CONNECTED`. "No background decision transport exists." [source: `requests/CommandApprovalControls.kt:215-217`, `push/StoredWakeFetches.kt:17`] | Keep for Approve, always. Keep for Deny in milestone 1 (Deny opens the app for a moment). A background Deny is a separate decision: Q5. |
| S7 | The Mac owns the deadline. The phone only shows an upper bound of the time left. | The Mac signs `authorizationRemainingMs` in each status. The phone counts down with a clock that includes sleep. The value can only go down. The phone blocks a decision when the time is 0 or the clock became uncertain. The Mac makes the final check. [source: `phone/core/.../requests/RequestStatusTracker.kt:92-95, 133-135`, `phone/core/.../requests/CommandRequestSession.kt:112-124`, `requests/CommandRequestInspection.kt:24-27`, `macos/core/Sources/RemozioCore/ApprovalRequestCoordinator.swift:67, 762`] | The countdown always comes from this signed value. The UI never shows more time than the tracker gives. The countdown never restarts when the sheet opens, the screen rotates, or the connection returns. |
| S8 | An expired or finished request shows no command detail. | The inspector drops the capture when the phase is terminal. [source: `requests/CommandInspection.kt:77, 179-181`] | Keep. The expired state of the sheet shows the Mac and the result, not the command. |
| S9 | The user sees the exact command. | Each value is shown through `ByteText.quoted`: control characters, format characters (this includes bidirectional controls), unusual spaces, and unassigned characters become visible escapes. Bytes that are not valid UTF-8 become `\xNN`. The text is monospace. A hex view is available. [source: `requests/ByteText.kt:5-56`, `requests/CommandInspection.kt:413-427`] The biometric prompt shows a label only when it is 36 characters or shorter and plain ASCII. Otherwise it shows a fallback sentence. [source: `requests/CommandPromptContext.kt:14-48`] | The summary shows the full executable path and every argument, with the same escaping. Text is never cut with "…". When the command is too long for the summary, the user must open the full command before Approve is enabled (section 6). The command block always uses left-to-right direction. |
| S10 | Consent is bound to the request on screen. | One root host owns the sheet, so a new notification cannot replace a running biometric prompt. Each attempt has a ticket. Stale callbacks are dropped. A decision is never resent without a tap. [source: `requests/CommandInspectionHost.kt:11`, `requests/CommandApprovalControls.kt:79-85, 118-122, 174-188`] | Keep. A second request never replaces the one on screen. Moving to the next request always needs a tap. |
| S11 | The approval window blocks screenshots and overlays. | The sheet and dialog use `SecureFlagPolicy.SecureOn`. The window calls `setHideOverlayWindows(true)`. When that fails, the content is not shown at all. [source: `requests/CommandInspection.kt:78, 86, 97, 119-139`, `AndroidManifest.xml` permission `HIDE_OVERLAY_WINDOWS`] | Keep on the new sheet, in every state that shows a command or a decision control. |
| S12 | Push carries no request content. | The service rejects provider notification fields and data that is not a wake or a token challenge. Detail comes only from the signed session. [source: `push/RemozioMessagingService.kt:17-38, 55`, `requests/CommandRequestNotifications.kt:11`] | The notification text with the command is built only from the signed, fetched request. Until the fetch succeeds, the notification stays generic. |
| S13 | Notification intents carry no authority. | Explicit, immutable `PendingIntent`s. The request is found again in the live session by its identity. [source: `requests/CommandNotificationIntents.kt:8-22`, `push/AndroidWakeNotifications.kt:53`] | Keep. An "approve" or "deny" intent is only a hint about which control the user tapped. It must target a component that other apps cannot start (section 5.4). |
| S14 | The lock screen shows no request content, and no approval surface exists over the lock screen. | Today the notification is `VISIBILITY_PUBLIC`, which is safe only because the text is generic. [source: `push/AndroidWakeNotifications.kt:60`] No code uses `setShowWhenLocked`. The product specification says: notifications hide request content on the lock screen, and "No show-over-keyguard activity is part of this design." [spec] | The detailed notification is `VISIBILITY_PRIVATE` with a generic public version. No activity uses `setShowWhenLocked` or `setTurnScreenOn`. Both notification actions require an unlocked device. |

---

## 5. Incoming-approval notification

One notification per request tells the user what is asked, by which Mac, and how long the Mac waits. It is the main entry point.

### 5.1 Channels

Nobody uses the app yet, so the old channel `pending_requests_v1` is deleted and two new channels replace it.

| Channel | Name shown to the user | Importance | Used for |
|---|---|---|---|
| `approval_requests` | Approval requests | `IMPORTANCE_HIGH` (sound, heads-up) | A pending request. |
| `request_results` | Missed and finished requests | `IMPORTANCE_LOW` (silent, no heads-up) | "Missed request", and the placeholder while the phone loads a request. |

Both channels set lock-screen visibility to private. Category is `CATEGORY_STATUS` today. [source] Keep it. Do not use `CATEGORY_CALL` or `CATEGORY_ALARM`: the request is neither.

### 5.2 Sequence

1. **Wake arrives.** The phone posts a silent placeholder in `request_results`: title "Remozio", text "Checking for a request from your Mac…". This keeps the rule that a high-priority push results in a visible notification [unverified that the rule applies to this app's push setup].
2. **Fetch succeeds.** The phone removes the placeholder and posts the detailed notification in `approval_requests`. It alerts once.
3. **Fetch does not succeed within 5 seconds.** The placeholder becomes an alerting notification in `approval_requests`: title "A Mac needs your approval", text "Open Remozio to see the request." This is today's behaviour with clearer words.
4. **The app is already open and no other sheet is open.** The approval sheet opens by itself. The notification is posted silently (no heads-up over the sheet).

### 5.3 Content of the detailed notification

Example for `/usr/bin/id -u`, target root, Mac named "Studio":

| Part | Text |
|---|---|
| Title | `Run as root on Studio?` |
| Text (expanded with `BigTextStyle`) | `/usr/bin/id -u` |
| Second line of the big text | `in /Users/alex/projects/app` |
| Time | A system countdown chronometer: `setUsesChronometer(true)`, `setChronometerCountDown(true)`, `setWhen(now + time left)`, `setShowWhen(true)`. |
| Action 1 | `Deny` |
| Action 2 | `Approve`, or `Review` (rule below) |
| Small icon | The monochrome app icon. A designed icon comes from the visual identity work (section 10). |

Rules for the text:

- The title pattern is `Run as {target user name} on {Mac name}?`. When the target has no name, use `Run as user {uid} on {Mac name}?`.
- The command line uses the same escaping as the sheet (invariant S9).
- **Short command:** the whole command, with all arguments, is at most 120 characters and has no escaped characters. The notification shows all of it, and action 2 is **Approve**.
- **Long or unusual command:** the notification shows the executable path, then `and {N} arguments`. Action 2 is **Review**. The text never ends in "…" in a way that hides arguments without saying so.
- The request ID, hashes, and delay text never appear in a notification (#1184 rule 3).

Public version (shown on a locked phone): title `Approval request`, text `Unlock to see the request.` No Mac name, no command, no actions with content. See Q4 for the Mac name.

### 5.4 What the actions do

| Action | Behaviour | Why |
|---|---|---|
| Tap on the notification body | Opens the approval sheet. Does nothing else. | Standard Android behaviour (#1184 Part 2). |
| **Approve** | Opens the approval sheet and starts the biometric prompt as soon as the summary is drawn and the Mac is connected. The signature is made inside the app (S1, S2). | The owner asked for one tap plus biometrics. The user already read the full command in the notification, and the sheet behind the prompt shows it again. |
| **Review** | Same as a tap on the body. | The user has not seen the full command yet, so the prompt must not start (S9). |
| **Deny** | Opens the approval sheet in the "Denying…" state, sends the decline, shows "Denied" for about 1.5 seconds, and closes. No confirmation dialog. | One tap, as the owner asked. Deny is the safe direction: the worst result is that the user runs the command again. Milestone 1 keeps the foreground rule S6, so the app appears for a moment. |

Decision: **Deny works from the shade with one tap, but in milestone 1 it brings the app to the front for a moment.** A Deny that never opens the app needs a background decision path, which does not exist today (S6). That is a security decision for the owner (Q5).

Both actions call `setAuthenticationRequired(true)`, so Android asks for the device unlock first when the phone is locked [unverified on Android 17; the API exists since Android 12].

Action intents must go to a component that is **not exported**. `MainActivity` is exported because it is the launcher. [source: `AndroidManifest.xml`] If "start the prompt" or "deny now" were extras on a `MainActivity` intent, any app could send them. Section 6.1 defines a separate, not exported approval activity for this reason.

The spec sentence "No generic notification Approve action that bypasses request inspection" [spec] is kept: Approve appears only when the notification itself showed the whole command, and it still opens the request and requires biometrics. The owner should confirm this reading (Q3).

### 5.5 Live Update (promoted ongoing notification)

Recommendation: request promotion, but do not depend on it. The ordinary notification with the countdown chronometer is the base. Promotion is an improvement that the system or the user can turn off.

Requirements [docs: "Live updates" page on developer.android.com]:

- Manifest permission `android.permission.POST_PROMOTED_NOTIFICATIONS` (not a runtime permission).
- `NotificationCompat.Builder.setRequestPromotedOngoing(true)`.
- `setOngoing(true)`.
- A content title.
- Style is standard, `BigTextStyle`, `CallStyle`, `ProgressStyle`, or `MetricStyle`. This spec uses `BigTextStyle`.
- No custom `RemoteViews`. Not a group summary. Not colorized. The channel is not `IMPORTANCE_MIN`.
- The status bar chip can show text from `setShortCriticalText` or a time from `setWhen`. Proposed chip text: `Approve?`

Points to check on the Pixel (add to #1062):

- The documentation says Live Updates are for activities that are "ongoing, user-initiated, and time-sensitive". The user starts the command on the Mac, not on the phone. Whether this use is accepted is [unverified]. The settings page for promotion names navigation, calls, and ride sharing as the intended uses [docs].
- Whether the chip shows a running countdown from `setWhen` together with the chronometer flags [unverified].
- Whether a promoted notification still shows a heads-up with action buttons [unverified].
- Whether the user can swipe away an ongoing or promoted notification on Android 17 [unverified]. If the user swipes it away, the request stays pending. A swipe is never a Deny.
- `NotificationManager.canPostPromotedNotifications()` tells the app whether the user allows promotion. When it returns false, the app does nothing special.

`Notification.ProgressStyle` is not used. A progress bar that shrinks every second needs an update every second, and it presents the wait as a race. The chronometer is drawn by the system without updates.

### 5.6 Full-screen intent

Recommendation: **do not use a full-screen intent.**

- Since Android 14, the `USE_FULL_SCREEN_INTENT` permission is granted by default only to apps whose main function is calls or alarms. Other apps must send the user to a settings page [unverified for Android 17; this is the Android 14 behaviour].
- A full-screen intent shows an activity over the lock screen. The product specification forbids that (S14).
- A heads-up notification with two actions already covers the unlocked case.

### 5.7 Expiry and missed requests

| Situation | What happens to the notification |
|---|---|
| The user approved or denied. | The notification is removed at once. The sheet shows the result. |
| The request expired while the sheet was open. | The notification is removed. The sheet shows "Expired" (section 6). |
| The request expired and the user never opened it. | The pending notification is replaced by a silent one in `request_results`: title `Missed request from Studio`, text `The request expired. The command did not run.` It stays until the user taps or dismisses it. It times out after 12 hours. A tap opens the Requests screen. |
| The Mac cancelled the request (for example the user pressed Ctrl-C). | The notification is removed silently. No "missed" notification: the user did this. |

The process can die before the deadline. Two safety nets cover this:

1. The pending notification keeps `setTimeoutAfter(time left + 60 seconds)`, so a stale "pending" notification never stays.
2. When the phone posts the pending notification, it also schedules one delayed job (the app already uses WorkManager [source: `push/RemozioMessagingService.kt:65`]) that posts the "Missed request" notification at the deadline, unless the request was decided. Delayed jobs are not exact. A delay of some seconds is acceptable here [unverified how late the job can run in Doze].

The "missed" text contains no command (S8).

### 5.8 Multiple, repeated, offline, and denied permission

| Case | Behaviour |
|---|---|
| Several pending requests | One notification per request. Each has its own text, countdown, and actions. Tag = request identity, as today. [source: `push/AndroidWakeNotifications.kt:39`] From two requests on, add a group summary: `2 approval requests`. The summary has no actions. Sort the children by deadline, earliest first. |
| The same request is delivered again (new wake, reconnect, new status revision) | The notification is updated in place with `setOnlyAlertOnce(true)`. It never alerts twice for one request. The countdown does not restart (S7). |
| The phone is offline, or the Mac cannot be reached | The fetch fails, so only the generic notification of 5.2 step 3 is possible. A tap opens the app, which tries to connect and then shows the sheet or one sentence: `Can't reach Studio. Check that the phone and the Mac are online.` with a `Try again` button. |
| The phone is locked when the wake arrives | The fetch may fail if the phone's stored pairing cannot be read while locked [unverified; the string "Unlock the phone and retry" suggests this, `res/values/strings.xml:423`]. Then the user sees the generic notification and gets the detail after unlocking. |
| Notification permission denied, or the channel is blocked | The app cannot alert. It checks this first (#1184 rule 7): the last pairing screen asks for the permission, and the Requests screen shows a warning row while notifications are off: `Notifications are off. You will not see approval requests.` with the button `Turn on`. The button opens the runtime permission dialog, or the system notification settings when the dialog can no longer be shown. Pending requests still appear in the app when the user opens it. |
| Do Not Disturb | No bypass. The app does not ask for DND access. The request stays in the shade and in the app. |

---

## 6. Approval sheet

One screen holds the whole decision: what, where, as whom, how long, and two buttons.

### 6.1 Container: a bottom sheet in its own small activity

Decision: a `ModalBottomSheet` (width under 600 dp) or a Material dialog (600 dp and wider), hosted in a new, **not exported** `ApprovalActivity` with a translucent window. No full-screen activity. Nothing over the lock screen.

| Option | Verdict | Reason |
|---|---|---|
| `ModalBottomSheet` inside `MainActivity` (today) | Not chosen | After the decision the user is left inside Remozio instead of the app they were using. Action intents would arrive at an exported activity (S13). |
| `ModalBottomSheet` in a not exported, translucent `ApprovalActivity` | **Chosen** | The sheet appears over the app the user was in. When it closes, the user is back where they were. Other apps cannot start it. The whole window is secure (S11). |
| Full-screen activity with `setShowWhenLocked(true)` | Rejected | The approval key needs an unlocked device (S4). The product specification forbids a lock-screen surface (S14). The keyguard would have to be dismissed anyway before biometrics can sign. |

Requirements from the design method ("Android Platform Structure", `skills/design-android-ui/SKILL.md`):

- Use the Material `ModalBottomSheet` and Material dialog. No custom centered web-style modal.
- Predictive back works. Any `BackHandler` is enabled only while there is a state to protect (section 6.4).
- Every touch target is at least 48 dp. The two decision buttons are at least 56 dp high, with at least 12 dp between them.
- Edge-to-edge with correct insets for the navigation bar.
- The layout works at 200 % font scale (section 9).
- The window keeps `SecureFlagPolicy.SecureOn` and `setHideOverlayWindows(true)` (S11).

Engineering note: today the root activity owns the foreground connections for its started lifetime. [source: `requests/ForegroundCommandConnections.kt:45-46`, `MainActivity.kt:107-112`] A second activity needs shared ownership. This is implementation work, not a design question.

### 6.2 Layout, top to bottom

| # | Element | Content | Notes |
|---|---|---|---|
| 1 | Drag handle | | Standard. |
| 2 | Source line | Mac icon, Mac name, for example `Studio` | One line. When two paired Macs share a name, add the account in plain words (see Q6). |
| 3 | Question | `Run this command as root?` | Headline. The target user name is in the question, so it cannot be missed. For a user that is not root: `Run this command as postgres?` |
| 4 | Command block | Full executable path and all arguments, monospace, on a tinted surface | Rules in 6.3. |
| 5 | Folder | `in /Users/alex/projects/app` | #1184 puts the folder in the summary. Full path, same escaping. |
| 6 | Time left | `0:42 left` and a thin bar | Calm style. Section 6.6 gives the rules. |
| 7 | Warning row (only when abnormal) | For example `This request is 45 seconds old. Approve only if you just ran this command.` | Rule in 6.5. |
| 8 | **Details** (collapsed) | One row with a chevron | Content in 6.7. |
| 9 | Buttons | `Deny` (outlined) and `Approve` (filled, with a fingerprint icon) | Side by side when both labels fit on one line. Stacked, Approve on top, when they do not (large font, narrow window). The buttons stay visible without scrolling: the area above them scrolls. |

Text wireframe, main state:

```
┌──────────────────────────────────────────────┐
│                    ────                      │
│  ▭ Studio                                    │
│                                              │
│  Run this command as root?                   │
│                                              │
│  ┌────────────────────────────────────────┐  │
│  │ /usr/bin/id                            │  │
│  │ -u                                     │  │
│  └────────────────────────────────────────┘  │
│  in /Users/alex/projects/app                 │
│                                              │
│  0:42 left  ━━━━━━━━━━━━━━━━━━━──────────    │
│                                              │
│  Details                                  ▾  │
│ ──────────────────────────────────────────── │
│  ┌───────────────┐   ┌────────────────────┐  │
│  │     Deny      │   │  ◉  Approve        │  │
│  └───────────────┘   └────────────────────┘  │
└──────────────────────────────────────────────┘
```

Text wireframe, expired while open:

```
┌──────────────────────────────────────────────┐
│                    ────                      │
│  ▭ Studio                                    │
│                                              │
│  ⏱ This request expired                      │
│                                              │
│  The command did not run. Run it again on    │
│  your Mac if you still need it.              │
│                                              │
│ ──────────────────────────────────────────── │
│  ┌────────────────────────────────────────┐  │
│  │                 Close                  │  │
│  └────────────────────────────────────────┘  │
└──────────────────────────────────────────────┘
```

### 6.3 Command block rules

The block must make the exact command readable, and it must never hide part of it silently.

- Line 1 is the full executable path. The file name is in normal weight, and the folder part is lighter. Both are fully visible.
- Each argument starts on a new line. A long argument wraps. It is never cut.
- An argument that has only the characters `A–Z a–z 0–9 _ . / : = @ % + , -` is shown as it is. Every other argument is shown in quotes with the existing escapes of `ByteText.quoted` (S9).
- An empty argument is shown as `""`.
- When any value contains an escape for a hidden, control, or invalid character, the block shows a line above it: `This command contains hidden or unusual characters.` The escaped parts use the error colour and are also underlined, so colour is not the only signal.
- The block direction is always left to right.
- The block shows up to 8 lines at the current font size. When the command is longer, the block ends with a clear row: `Show full command ({N} arguments)`. Until the user opens it, the Approve button reads `Review full command` and opens the full view instead of the biometric prompt. Deny is always available.
- The hex view ("Show exact bytes" today) moves into Details as `Show exact bytes`.

The sentence "Values use display escaping, not shell syntax." is removed from the summary. Details keeps a plain version: `Each line is one argument. Remozio does not run this through a shell.`

### 6.4 Back and swipe down

Decision: **Back, swipe down, and a tap outside close the sheet without a decision.** The request stays pending. The notification stays in the shade with its countdown.

Reasons:

- A dismiss gesture is easy to make by accident. It must not stop a command the user wants, and it must never approve.
- Predictive back shows a preview that the user can cancel. That only makes sense when back is a harmless action.
- The user may only want to look at the Mac again before deciding.
- "Do nothing" is already safe: the request expires by itself.

One exception: while a signed decision is being sent ("Approving…" or "Denying…"), the sheet does not close on back or swipe. This state is short and has a time limit. The `BackHandler` is enabled only in this state. After the send ends or fails, back works again.

Today, leaving the screen while a decision is being sent cancels the job and leaves the state "uncertain". [source: `requests/CommandApprovalControls.kt:174-188`] The new behaviour avoids that state in the normal path.

### 6.5 Delay and freshness wording rule

Decision: **timing detail moves into Details. A warning appears in the summary only when something is abnormal.**

Why the text exists: the phone cannot measure how long the request travelled. A request that arrives late may not be the command the user just typed. The code says this for every request, because the delay is never measured. [source: `phone/core/.../requests/RequestStatusTracker.kt:31-32`] A warning that always shows teaches the user to ignore it.

| Condition (from the signed status and the phone's clock) | Summary shows | Approve |
|---|---|---|
| Normal: the request was less than 20 seconds old when the phone first showed it, and the clock is usable. | Nothing extra. | Enabled |
| The request was 20 seconds old or more when the phone first showed it. | `This request is {N} seconds old. Approve only if you just ran this command.` | Enabled |
| The Mac marked the observation as late (`lateObservation`). | `Your Mac saw this request late. Approve only if you just ran this command.` | Enabled |
| The phone clock became uncertain (`clockUncertain`). | `Checking the time with your Mac…` The countdown is hidden. | Disabled until a new status arrives (this is today's rule, S7) |

The value 20 seconds is a constant in code, not a setting (#1184 rule 6). The owner can change it (Q2).

In Details, the same facts appear in plain words: `First seen by your Mac at least 12 seconds ago` and `The phone cannot measure how long the request took to arrive.`

### 6.6 Time left: information, not pressure

#1184 rule 2 says: no deadline on a user decision. Today the Mac gives the user about 60 seconds, and the time runs while the user reads. This spec cannot change the protocol, so it does two things:

1. **It asks the owner to change the limit** (Q1). The product specification already says five minutes and "not a reason to force rapid responses" [spec].
2. **It presents the limit calmly.** The row says `0:42 left`. The text is in the normal colour. It does not blink, pulse, or grow. In the last 10 seconds only the weight of the text changes. The bar is thin and uses a neutral colour.

The countdown is the only moving element while the user reads. It moves once per second. It ends by itself. Rule O-003 (endless motion can be stopped) is met, because the motion is finite and slow. It is still motion next to text the user reads, so it stays small.

### 6.7 Details (collapsed by default)

Details opens in place. The sheet grows to full height and scrolls. Order:

1. Timing: first seen, time limit, the delay sentence from 6.5.
2. Requested by: the program that asked (path), signing status in plain words, user ID.
3. Target: user ID, group ID, groups.
4. Environment: one line per variable, `NAME=value`, same escaping. "No variables" when empty.
5. Input and output: where input comes from, terminal or pipes, what happens if the Mac side disconnects.
6. Parent processes.
7. Technical details: request reference, hashes, binding values, and `Show exact bytes`. This group is collapsed again inside Details. It is the only place where IDs and hex appear (#1184 rule 3).

Details uses plain rows with dividers and group headings. It does not use one card per value.

### 6.8 States and exact copy

Every error is one sentence plus one action (#1184 rule 5).

| State | When | What the user sees | Buttons |
|---|---|---|---|
| Loading | The sheet opened from a notification and the request is not loaded yet. | A skeleton in the shape of the summary. It appears only after 300 ms, so a fast load shows no flash (rule T-019). After 5 seconds: `Can't load this request. Check that the phone and the Mac are online.` | `Try again`, `Close` |
| Ready | The request is pending and the Mac is connected. | The layout of 6.2. | `Deny`, `Approve` |
| Ready, long command | The full command was not opened yet. | As above. | `Deny`, `Review full command` |
| Connecting | The request is loaded and the connection to the Mac is not up. The app connects by itself. | A line above the buttons: `Connecting to Studio…` | Both disabled. After 5 seconds the line becomes `Can't reach Studio. Check that the phone and the Mac are online.` with `Try again`. |
| Biometric prompt | The user tapped Approve. | The system prompt. Title `Approve command`. Subtitle `Studio`. Description: the command when it is short and plain (the rule of 5.3), else `Check the command behind this prompt.` Negative button `Cancel`. | System |
| Prompt cancelled | The user cancelled the prompt. | Back to Ready. No message. | `Deny`, `Approve` |
| Approving | The signature was made and is being sent. | The button area becomes one row: a small progress indicator and `Approving…` | None. Back is blocked (6.4). |
| Approved | The Mac confirmed the decision. | A check icon and `Approved`. After about 1.5 seconds the sheet closes and the user is back in the previous app. | None |
| Denying | The user tapped Deny. | `Denying…` | None |
| Denied | The Mac confirmed. | `Denied. The command did not run.` Closes after about 1.5 seconds. | None |
| Expired while open | The time reached 0, or the Mac reported expiry. | `This request expired` and `The command did not run. Run it again on your Mac if you still need it.` The command is no longer shown (S8). | `Close` |
| Cancelled on the Mac | The Mac reported that the request was cancelled. | `This request was cancelled on your Mac.` | `Close` |
| Decided on another phone | The Mac reported a decision from another phone. | `Another phone already answered this request.` | `Close` |
| Send failed, not delivered | The decision was not sent. | `Your answer was not sent. Check the connection and try again.` | `Try again` (sends the same signed answer, no new prompt), `Close` |
| Send failed, unknown | The send may or may not have reached the Mac. | `Your answer may not have reached the Mac. Look at the terminal on your Mac.` | `Send again`, `Close`. Nothing is resent without a tap (S10). |
| Refused by the Mac | The Mac refused because the request changed or the action is not allowed. | `Your Mac refused this answer because the request changed.` | `Close` |
| No fingerprint or face on the phone | `BiometricManager.canAuthenticate(BIOMETRIC_STRONG)` reports none enrolled. | `Fingerprint or face unlock is off on this phone. Turn it on, then pair this Mac again.` Approve is hidden. | `Open settings`, `Deny` |
| Biometrics changed | The key was disabled by a new fingerprint or face (S3). | `Your fingerprints or faces changed, so this phone can no longer approve. Pair this Mac again.` | `Pair again`, `Deny` |
| Locked out, temporary | Too many failed attempts. | `Too many attempts. Try again in 30 seconds.` | `Deny`, `Approve` (enabled again after the lockout) |
| Locked out, permanent | The system needs the PIN first. | `Unlock your phone with your PIN, then try again.` | `Deny`, `Try again` |
| No biometric hardware or other error | Any other prompt error. | `This phone can't confirm with biometrics right now. Try again.` | `Deny`, `Try again` |
| Screen cannot be protected | `setHideOverlayWindows` failed (S11). | `Remozio can't show this request safely on this phone.` | `Close` |

Notes:

- "None enrolled" at approval time means the approval key is already lost: removing all biometrics and adding one again disables the key (S3) [unverified on device: whether removing the last fingerprint alone already disables it]. That is why the copy says "pair this Mac again". Issue #1198 covers the same check at pairing time.
- The lockout time "30 seconds" is the usual Android value [unverified for Android 17]. If the app cannot know the time, use `Too many attempts. Try again later.`
- "Approved" appears when the Mac confirms, not when the phone sends. The phone must not claim a result it did not receive.

---

## 7. Locked screen behaviour, end to end

Nothing can be approved or denied on a locked phone, and the lock screen shows no command.

1. The Mac sends a request. The push wakes the phone.
2. The lock screen shows the public notification: `Approval request` / `Unlock to see the request.` The sound and vibration of the channel play. The screen is not turned on by the app, and there is no full-screen intent (5.6).
3. The user taps the notification, or taps an action. Android asks for the device unlock (fingerprint, face, or PIN). This unlock is not the approval.
4. After the unlock, the approval sheet opens. If the user tapped **Approve** on a short command, the biometric prompt starts. The user touches the sensor a second time. This second touch is the approval (S1). A two-step unlock and approve is intended: the first proves the phone is the user's, and the second signs this command.
5. If the user tapped **Deny**, the decline is sent after the unlock.
6. If the user does nothing, the request expires. The lock screen then shows the public version of the "missed" notification: `Missed approval request` / `Unlock to see more.`

Whether the action buttons are visible on the lock screen when the content is private is [unverified]. The design does not depend on it: a tap on the body always works.

If the phone was locked when the wake arrived, the detail may load only after the unlock (5.8). Then step 4 shows the Loading state first.

---

## 8. Multiple pending requests and the Requests list

The sheet shows one request at a time. The Requests screen becomes a short queue plus recent history. It is no longer the main way to find a request.

### In the sheet

- When more requests are waiting, the source line shows `1 of 3`.
- After a decision, the sheet shows the result and then a row: `2 more requests waiting` with the button `Next request`. The next request never slides under the user's thumb by itself (S10).
- A new request that arrives while the sheet is open does not change the sheet. It only updates the count and posts its own notification silently.

### The Requests screen

Keep the screen. Change what it does.

| Part | Content |
|---|---|
| Warning rows (only when needed) | `Notifications are off…` (5.8). `No Mac paired yet` with the button `Pair a Mac`. |
| **Waiting for you** | One row per pending request: the command (first line of the command block), the Mac, and the time left. A tap opens the sheet. No "Review request" text button: the whole row is the target. |
| **Earlier** | Past requests, newest first: result (Approved, Denied, Expired, Missed), Mac, time. No command text for finished requests (S8). This list is the place where the user sees what was missed. |
| Empty state | `No requests waiting. When you run a command with Remozio on your Mac, it appears here.` |

Remove from this screen: the "Connections" list with Reconnect buttons, "Current host presence is unknown.", and the filter chips with account suffixes. [source: `requests/CombinedCommandInboxScreen.kt:55-68, 97-101, 110-141`] Connection state belongs on the Macs screen, as one status word per Mac.

Whether "Earlier" can be filled from the existing audit data is [unverified]: this spec did not read `audit/AuditScreen.kt` in detail. If it can, the separate "Audit log" tab can merge into this screen later, which leaves three destinations: Requests, Macs, Settings.

---

## 9. Motion, feedback, haptics, and accessibility

The approval sheet is used many times a day, so its motion stays small. Rule IDs are from `STANDARDS.md` in the `android-ux-skills` repository.

### Motion

| Event | Motion | Rule |
|---|---|---|
| Sheet opens and closes | The standard `ModalBottomSheet` motion. No extra entrance animation for the content. | T-009 (frequency sets the ceiling), T-017 (a screen introduces itself once) |
| Back gesture | The standard predictive back preview of the sheet. No custom handler in the normal state. | T-008, T-024 |
| Approved | One motion only: the button row changes into the check icon and the word "Approved". Nothing else on the sheet moves. | T-026 (one hero motion per event) |
| Denied, expired, cancelled, failed | A plain cross-fade to the new text. No bounce, no check animation. | T-027 (a correction is not a celebration) |
| Time left | The number changes once per second. The bar is a simple determinate bar without a spring. | T-004 (no expressive springs on data), O-003 |
| Connecting, loading | A skeleton or a small indicator, shown only after a short delay and held for a minimum time. | T-019 |
| Connection returns in the background, a status update arrives | No banner and no animation. The text changes in place. | T-028 (background work finishes quietly) |
| Buttons | Always react to touch. No button waits for an animation to end. | T-012, T-023 |
| Details opens | The section expands in place with the standard size animation. | T-011 |

Every state has a static carrier: an icon and a text line that are still correct when animations are off (O-001). "Approved" is a word and an icon, not only a colour or a movement. The countdown is a number, not only a bar.

All springs and durations come from the theme's motion scheme, not from literal values at the call site (T-002). The motion scheme is part of the Studio work (section 10).

### Haptics

| Event | Haptic |
|---|---|
| Request arrives | The channel's vibration. The app adds nothing. |
| Tap on Approve or Deny | The normal touch feedback of the button. |
| Approved (confirmed by the Mac) | `HapticFeedbackConstants.CONFIRM` |
| Send failed, expired while open, refused | `HapticFeedbackConstants.REJECT` |
| Denied (the user's own choice) | None beyond the tap. It is not an error. |
| Countdown | None. No ticking. |

### Accessibility

- **TalkBack order:** source line, question, command, folder, time left, warning (if any), Details, Deny, Approve. The question is a heading.
- **Command for TalkBack:** the block is one element. Its description is: `Command. {executable path}. {N} arguments. {argument 1}. {argument 2}. …` Each argument is a separate custom action target or can be reached by line navigation [unverified which works best; test with TalkBack]. Escaped characters are read as their escape text, so hidden characters are heard.
- **Countdown announcements:** the time row is not a live region. TalkBack reads the time when focus reaches it. The app announces politely at 30 seconds and at 10 seconds, and announces "This request expired" once. It never announces every second. The current code already keeps the countdown out of the live region. [source: `requests/RequestStatusCard.kt:65`]
- **Result announcements:** "Approved", "Denied", and each error sentence are polite live regions.
- **Timing:** a fixed 60-second limit is hard for users of screen readers and switch access. This is another reason for Q1.
- **Font scale 200 %:** the buttons stack, Approve on top. The command block keeps wrapping and never cuts text. The summary scrolls above the fixed buttons. If the buttons would take more than half the height, they scroll with the content and stay last.
- **Contrast:** text and icons meet 4.5:1, also on the tinted command surface and in dark theme. The warning row and the escape marks never use colour alone.
- **Touch targets:** at least 48 dp. Decision buttons 56 dp or more, 12 dp apart.
- **Text direction:** the command block is always left to right. The rest of the sheet follows the system direction.

---

## 10. Highest-impact design fixes for the Android app

The app has no visual identity and reads like a status log. These eight fixes are ranked by how much they change the first impression.

| # | Problem | Fix | Where |
|---|---|---|---|
| 1 | The theme is the Material default: dynamic colours only, default type and shapes. Nothing looks chosen. | Define colour roles, a type scale (with a monospace role for commands), shapes, and a motion scheme in a UX Studio session with the owner. | `MainActivity.kt:91-100` |
| 2 | Screens are columns of sentences. State is prose like "Connected to the paired host" next to text buttons. | Show state as one row per item: icon, name, one status word, at most one action. | `requests/CombinedCommandInboxScreen.kt:110-141`, `requests/CommandInboxScreen.kt:43-67` |
| 3 | Strings use internal words: "host", "authority", "target", "observation", "display escaping", seconds as "%s s". | Rewrite all user-facing strings in plain words (#1184 rule 3). Use the copy of this spec for the approval flow. | `res/values/strings.xml:24, 152-177, 405-430` |
| 4 | The request inspector is a long list of cards with the buttons at the end. | Replace it with the approval sheet of section 6. | `requests/CommandInspection.kt:143-352` |
| 5 | The user must press Reconnect, Retry, or Refresh in normal use. | Connect and retry automatically while the app is open. Show a button only after a real failure. | `requests/CombinedCommandInboxScreen.kt:131-137`, `requests/CommandInboxScreen.kt:58-66`, `requests/ForegroundCommandConnections.kt:35-42` |
| 6 | Navigation is built by hand. Page titles are large text inside the content. One screen has a "Back" text button in the content. | Use `NavigationSuiteScaffold`, a `TopAppBar` with the Up arrow, and system back. | `MainActivity.kt:151-184`, `requests/CommandInboxScreen.kt:44-45` |
| 7 | Settings is a test page: local test, clear test, refresh, and warnings about what "allowed" does not mean. | Two rows, as #1184 says: Notifications (state and one button) and Local network (state and one button). Move tests to a debug build. | `push/NotificationSettingsScreen.kt` |
| 8 | Empty and first-run states are one grey sentence, for example "No requests received in this session." | Design the empty states: one short explanation and one action ("Pair a Mac"). | `requests/CombinedCommandInboxScreen.kt:84-91`, `res/values/strings.xml:425` |

### UX Studio session with the owner

The Studio tool needs the owner at a browser, so this spec did not run it. Recommendation: one session with these slices, in this order.

| Slice | What the owner decides | Preview scene |
|---|---|---|
| 1. Colour | Brand colour or dynamic colour. A security prompt that always looks the same is easier to recognise, so a fixed brand palette is the recommendation. Colours for Approve, Deny, warning, and expired. Light and dark. | The approval sheet in Ready state |
| 2. Type | The type scale and the monospace face for commands. Check 200 % font scale. | The approval sheet with a long command |
| 3. Shape and surfaces | Corner sizes, the command surface, rows instead of cards. | Requests screen with one pending and three earlier rows |
| 4. Motion scheme | Standard or expressive scheme, and the limits of section 9. Record the use frequency in `MOTION.md`. | Approved and expired transitions |
| 5. Icon | The notification small icon and the launcher icon. | The notification of section 5.3 |

The decisions should be written to `PRODUCT.md` (from section 2, after the owner confirms it) and `DESIGN.md`, as the design method expects.

---

## 11. Highest-impact design fixes for the Mac app

The Mac app has the same problem as the phone: it lists everything it can do, with internal words, and nothing stands out. #1184 already sets the targets. The ranking below adds file references and the findings of the 2026-12-13 run.

| # | Problem | Fix | Where |
|---|---|---|---|
| 1 | The main window is a scroll view with up to eight buttons of equal weight. | One status line and one main action. Other actions in a menu. The window fits its content and does not scroll (#1184 per-flow target). | `macos/app/App/RemozioApp.swift:207-253` |
| 2 | The status line uses internal words: "This Mac's authority is connected". | Plain status: `Ready. Approvals go to Pixel 7 Pro.` / `Set up Remozio to start.` / `No phone paired yet.` | `macos/app/App/RemozioApp.swift:216` |
| 3 | The "Pair a phone" sheet scrolls and hides the next step (#1199). All steps share one scroll view. The QR code takes 252 pt with its padding. | One step per view, each sized to its content: (1) QR code, (2) compare the code, (3) done. A smaller QR code. "Copy pairing text" behind a small link. Do not duplicate #1199: this is the design direction for it. | `macos/app/App/PairingSheet.swift:273-292, 336-352` |
| 4 | After pairing, the Mac says "Check that the phone finishes setup", and the phone shows "Disconnected". Neither side confirms that approvals work. | The last pairing step waits for the phone's first real connection and then says `Pixel 7 Pro is paired and connected.` The phone connects by itself after pairing (section 12, issue 4). | `macos/app/App/PairingSheet.swift:388-389` |
| 5 | Phones are shown as "Phone" plus an ID. | Show the phone's device name. If the pairing data has no name, add one [unverified whether the phone sends a name today]. | `macos/app/App/PairingSheet.swift:357-359, 513` |
| 6 | Settings has seven sections, with text fields for command caller values. Uninstall is last and needs scrolling. | Keep three items: menu bar, start at login, uninstall (#1184). No scrolling. | `macos/app/App/RemozioApp.swift:26-41, 73-126` |
| 7 | The setup sheet starts with a field for target user IDs and the hint "0 is root". | Set up for the current user without a field (#1184). #1180 covers progress and choices. | `macos/app/App/RemozioApp.swift:491-494` |
| 8 | The app has no identity: a generic `hand.raised` menu bar symbol, system defaults, a title and tagline inside the window. The menu shows "Automatic / Present / Away" without explanation. | Apply the brand decisions of the Studio session by hand, following the macOS Human Interface Guidelines: accent colour, app icon, a menu bar icon with states (idle, waiting for approval, problem). While a command waits, the menu bar shows `Waiting for approval on Pixel 7 Pro`. | `macos/app/App/RemozioApp.swift:21, 210-212, 305-322` |

The Studio tool is for Android. For the Mac, reuse its colour and icon decisions and follow the HIG for layout and controls.

---

## 12. Proposed GitHub issues

Thirteen issues, filed on 2026-12-13 as #1202 to #1214: ten for Android and the time limit, three for the Mac. Each one is a complete behaviour. Existing issues are referenced and not repeated: #1184 (plan), #1198 (biometric check at pairing), #1199 (Pair sheet scroll), #1180 (Mac setup sheet), #1182 (uninstall), #1062 (device checks).


### Issue 1 (#1202): Android: show each approval request as a notification with the command and the Mac

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement
- **Depends on:** none
- **Relates to:** #1184 (Android approve target)

The request notification says only "Requests may be waiting". The user cannot see which Mac asks or what it wants to run. Replace it with one notification per request that shows the target user, the Mac, the command, the folder, and a system countdown. Use a new high-importance channel and a private lock-screen visibility with a generic public version. Build the text only from the signed, fetched request. Keep the generic text until the fetch succeeds. A tap opens the request.

- [ ] A fetched request shows `Run as {user} on {Mac}?`, the command, the folder, and a countdown chronometer.
- [ ] A command over 120 characters, or with escaped characters, shows the executable and `and {N} arguments`.
- [ ] On a locked phone the notification shows `Approval request` / `Unlock to see the request.` and no command.
- [ ] The same request never alerts twice, and its countdown never restarts.
- [ ] Two or more pending requests are grouped under a summary.
- [ ] The wake placeholder is silent, and it becomes the generic alert when the fetch takes more than 5 seconds.
- [ ] The old channel `pending_requests_v1` is removed.
- [ ] No request ID, hash, or delay text appears in any notification.
- [ ] Unit tests cover the text rules. A device check is added to #1062.

### Issue 2 (#1203): Android: replace the request inspector with a one-screen approval sheet

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement, accessibility
- **Depends on:** none
- **Relates to:** #1184 (decision 2: summary first, detail behind "Details")

The inspector shows timing text and more than ten sections before the Approve button. Replace it with the sheet of section 6: Mac, question with the target user, command block, folder, time left, collapsed Details, and the Deny and Approve buttons. Host it in a not exported, translucent activity so the user returns to the previous app. Implement every state and its copy from section 6.8, including the biometric error states at approval time. Keep all invariants of section 4.

- [ ] The summary fits on a Pixel 7 Pro without scrolling for a short command.
- [ ] The command block follows section 6.3. A long command requires `Review full command` before Approve.
- [ ] Details is collapsed by default and holds all former inspector content. IDs and hex appear only under "Technical details".
- [ ] Back, swipe down, and outside tap close the sheet without a decision, except while a decision is being sent.
- [ ] The delay warning follows the table in section 6.5.
- [ ] Each state of section 6.8 shows its exact copy. Each biometric error has its own sentence.
- [ ] After Approved or Denied the sheet closes by itself and the previous app is in front.
- [ ] The window blocks screenshots and overlays in every state that shows a command.
- [ ] TalkBack order, announcements, and 200 % font scale follow section 9.
- [ ] The old inspector composables and their strings are removed.

### Issue 3 (#1204): Android: Approve and Deny actions on the approval notification

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement
- **Depends on:** issue 1, issue 2

The owner wants one tap to approve (plus biometrics) and one tap to deny. Add two actions to the request notification. Approve opens the sheet and starts the biometric prompt. Deny opens the sheet, sends the decline, shows the result, and closes. An approval never completes without the biometric prompt in the app. Both actions require an unlocked phone. The action intents target the not exported approval activity.

- [ ] A short command shows `Deny` and `Approve`. A long or unusual command shows `Deny` and `Review`.
- [ ] Approve from the shade leads to the biometric prompt with no extra tap. Cancelling the prompt leaves the sheet in Ready state.
- [ ] Deny from the shade needs no further tap and no biometrics.
- [ ] On a locked phone both actions ask for the device unlock first.
- [ ] Another app cannot trigger either action (test with an explicit intent from a test app).
- [ ] The notification disappears as soon as the request is decided.

### Issue 4 (#1205): Android: connect to the Mac automatically after pairing and when the app opens

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** bug
- **Depends on:** none
- **Relates to:** #1184 rule 9

In the 2026-12-13 run the phone showed the new Mac as "Disconnected" until the user tapped Reconnect. The app must connect by itself after pairing, when it comes to the front, and after a lost connection, with a short backoff. A manual button appears only after repeated failure. Find the cause of the state after pairing first: it is not confirmed in source.

- [ ] Right after pairing completes, the Mac shows as connected without a tap.
- [ ] After a network change, the app reconnects by itself while it is open.
- [ ] `Try again` appears only after automatic attempts failed for 5 seconds or more.
- [ ] No screen shows "Current host presence is unknown."
- [ ] A decision is never resent by a reconnect.

### Issue 5 (#1206): Android: check notification permission after pairing and warn while notifications are off

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement
- **Depends on:** none
- **Relates to:** #1184 rule 7, #1198 (the same "check first" idea for biometrics)

Without the notification permission the user never sees a request. The last pairing screen asks for the permission in context. While notifications are off for the app or the channel, the Requests screen shows one warning row with one button that opens the permission dialog or the right system page.

- [ ] The "done" pairing screen asks for the notification permission when it is not granted.
- [ ] The warning row appears when the permission is denied, when app notifications are off, and when the channel is blocked.
- [ ] The button opens the runtime dialog, or the system settings when the dialog cannot be shown.
- [ ] The row disappears without a restart when the user turns notifications on.

### Issue 6 (#1207): Decide the approval time limit and apply it on the Mac and the phone

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement, accessibility
- **Depends on:** the owner's answer to Q1

The Mac gives the user about 60 seconds, and the time runs while the user reads. #1184 rule 2 forbids a deadline on a user decision, and the product specification names five minutes. Decide the rule (Q1), then change the constant on the Mac, the fallback on the phone, and the CLI message that tells the user the Mac is waiting. No setting is added.

- [ ] The chosen limit is one constant in code. Tests inject their own value.
- [ ] The phone fallback of 60 000 ms in `CommandRequestNotifications.kt` matches the new rule.
- [ ] The CLI tells the user on the Mac that it waits for the phone, and for how long.
- [ ] A request that was opened on the phone does not expire while the biometric prompt is open, if the chosen rule says so.
- [ ] The decision is recorded in `docs/design-decisions.md`.

### Issue 7 (#1208): Android: keep a "Missed request" notification when a request expires unseen

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement
- **Depends on:** issue 1

Today an expired request disappears with its notification, so the user learns nothing. When a request expires and the user never opened it, replace the pending notification with a silent "Missed request from {Mac}" notification that stays until the user dismisses it. Do not post it when the user decided, or when the request was cancelled on the Mac.

- [ ] An unseen, expired request leaves `Missed request from {Mac}` / `The request expired. The command did not run.` in the silent channel.
- [ ] The notification shows no command.
- [ ] It is posted even when the app process was stopped before the deadline.
- [ ] It is not posted for approved, denied, or cancelled requests.
- [ ] A stale "pending" notification never remains after the deadline.

### Issue 8 (#1209): Android: turn the Requests screen into a waiting queue with recent history

- **Milestone:** 4. Updates and retained setup
- **Labels:** enhancement
- **Depends on:** issue 2, issue 4

The Requests screen mixes request cards, filter chips, and a list of connections with Reconnect buttons. Change it to the layout of section 8: warning rows, "Waiting for you", "Earlier", and a designed empty state. Move connection state to the Macs screen. Use `NavigationSuiteScaffold` and a top app bar.

- [ ] A pending row shows the command, the Mac, and the time left, and the whole row opens the sheet.
- [ ] "Earlier" lists past requests with their result and no command text.
- [ ] The connections list, the presence sentence, and the account filter chips are gone from this screen.
- [ ] The empty state has one sentence and, when no Mac is paired, one `Pair a Mac` button.
- [ ] Navigation uses `NavigationSuiteScaffold`. No in-content "Back" text button remains.

### Issue 9 (#1210): Visual identity for the Android and Mac apps (UX Studio session with the owner)

- **Milestone:** Later
- **Labels:** enhancement
- **Depends on:** issue 2 (the sheet is the main preview scene)

Both apps use platform defaults and look unfinished. Run a UX Studio session with the owner for colour, type, shape, motion scheme, and icon, in the slices of section 10. Write `PRODUCT.md` and `DESIGN.md`. Apply the theme to the Android app. Apply the colour and icon decisions to the Mac app by hand, following the macOS Human Interface Guidelines.

- [ ] The owner confirmed `PRODUCT.md` (section 2 of this spec is the draft).
- [ ] `DESIGN.md` records colour roles, type scale, shapes, and the motion scheme.
- [ ] The Android theme no longer relies on defaults for type and shape.
- [ ] Approve, Deny, warning, and expired states have defined colours with 4.5:1 contrast in light and dark.
- [ ] The notification icon, launcher icon, and Mac menu bar icon are designed.
- [ ] `MOTION.md` records that the approval sheet is used many times a day.

### Issue 10 (#1211): Android: request Live Update promotion for a pending approval

- **Milestone:** Later
- **Labels:** enhancement
- **Depends on:** issue 1, issue 3

The owner asked for a live activity. On Android this is a promoted ongoing notification with a status bar chip. Add the manifest permission and the promotion request to the pending-request notification, with the chip text `Approve?`. The ordinary notification stays the base when promotion is off. First check on the Pixel whether this use is accepted and how it behaves (the open points of section 5.5).

- [ ] The manifest declares `POST_PROMOTED_NOTIFICATIONS`.
- [ ] The pending notification is ongoing, requests promotion, and meets the documented requirements.
- [ ] With promotion off, the user still gets the heads-up notification with the countdown and both actions.
- [ ] A swipe on the notification never denies the request.
- [ ] The device findings are recorded in #1062: chip content, heads-up behaviour, lock-screen behaviour.

### Issue 11 (#1212): Mac: main window with one status line and one main action

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement
- **Depends on:** none
- **Relates to:** #1184 (Part 1 step 1, Mac main window target, and the comment from the uninstall test), #1180

The main window is a scroll view with up to eight buttons of equal weight and internal wording such as "This Mac's authority is connected". #1184 sets the target: one status line and one main action, the other actions in a menu. Make the window a small utility window that fits its content, does not scroll, and cannot go full screen. Use the plain status texts of section 11 row 2.

- [ ] The window shows one status sentence and one prominent action for the current state (Set up, Pair a phone, or none when ready).
- [ ] Other actions are in a menu or the app menu, not in the window body.
- [ ] The window does not scroll at its default size and has no full-screen mode.
- [ ] No status text uses internal terms ("authority", "admission", hex IDs).

### Issue 12 (#1213): Mac: pairing ends with a confirmed connection and shows the phone by name

- **Milestone:** 1. First complete Mac–Pixel approval flow
- **Labels:** enhancement
- **Depends on:** issue 4
- **Relates to:** #1199 (sheet layout), #1184 (Mac pairing target)

Today the last pairing step says "Check that the phone finishes setup before using approvals", and phones appear as "Pair phone {suffix}". Neither side confirms that approvals will work. The last step must wait for the phone's first real connection and then say, for example, `Pixel 7 Pro is paired and connected.` Phones are listed by a readable name everywhere on the Mac. Whether the phone sends a device name today is not confirmed; add one to the pairing data if it is missing.

- [ ] The pairing sheet's last step shows success only after the phone connected to this Mac.
- [ ] If the phone does not connect within a short time, the sheet says so in one sentence with one action.
- [ ] Phones are shown by device name, not by an ID suffix, in the pairing sheet and the main window.
- [ ] The sheet layout follows #1199 (no needless scrolling).

### Issue 13 (#1214): Mac: Settings with only real preferences and no scrolling

- **Milestone:** 4. Updates and retained setup (#1184 places non-path flows there)
- **Labels:** enhancement
- **Depends on:** none
- **Relates to:** #1184 (Mac Settings target and decision 4), #1194

Settings has seven sections, text fields for command caller values, and Uninstall at the bottom behind a scroll. #1184 says Settings keeps the menu bar entry, Start at login, and Uninstall, and removes all timing fields. Make Settings fit without scrolling.

- [ ] Settings shows only: menu bar entry, Start at login, Uninstall (and push only if #1185 still needs it).
- [ ] No timing, retry, or caller fields remain; their values are constants in code.
- [ ] Uninstall is visible without scrolling at the default window size.

---

## 13. Open questions for the owner

Only decisions that change what is built.

| # | Question | Recommendation |
|---|---|---|
| Q1 | **The time limit.** #1184 rule 2 says no deadline on a user decision. Today the Mac waits about 60 seconds, and the time runs while the user reads. Choose: (a) five minutes, as the product specification says; (b) a short time to reach the phone, and then a longer time that starts when the phone opens the request; (c) keep 60 seconds. | (a) now, because it is one constant. (b) is the closest match to rule 2, but it needs a protocol change, so plan it later. Also decide whether a biometric prompt that started in time may finish after the deadline. |
| Q2 | **The "old request" threshold.** The summary warns when a request was 20 seconds old or more when the phone first showed it. | 20 seconds. If Q1 becomes five minutes, keep 20 seconds: the question is "did I just run this?", not "how much time is left?". |
| Q3 | **Approve in the notification.** The product specification says "No generic notification Approve action that bypasses request inspection". This spec offers Approve only when the notification showed the whole command, and it still opens the sheet and needs biometrics. Is that acceptable? | Yes. If not, the action is always `Review`, and approval takes two taps plus biometrics. |
| Q4 | **Lock-screen text.** May the locked notification show the Mac name (`Approval request from Studio`)? The command stays hidden in both cases. | No Mac name by default. It adds little, and the specification says to hide request content. |
| Q5 | **Deny without opening the app.** A true background Deny needs a new background path for decisions, and the decline key works on a locked phone today (`setUnlockedDeviceRequired(false)`). Do you want (a) the milestone 1 behaviour, where Deny opens the app for a moment, to stay; or (b) a background Deny later, with a security review? Also: should the decline key require an unlocked device, as the specification's review asked? | (a) for now. Set `setUnlockedDeviceRequired(true)` on the decline key in any case: nobody is paired yet, so there is no migration. |
| Q6 | **Who asked.** The capture has the requester's user ID and program, but this spec found no user name for the requester [unverified]. The summary shows the Mac and the target user. Should the Mac user's name be added to the request so the phone can show it when several accounts are paired? | Add it later. For one account per Mac, the Mac name is enough. |
| Q7 | **Command text in notifications.** Arguments can contain secrets (for example a password typed as an argument). The notification is visible in the shade of the unlocked phone and is not protected from screenshots like the sheet is. Show the full short command, or only the executable name? | Show the full short command. The phone is unlocked and in the owner's hand, and the benefit is large. |
| Q8 | **Live Update.** The documentation reserves promoted notifications for ongoing, user-initiated, time-sensitive activities. An approval started on the Mac may or may not qualify. Do you want it anyway (issue 10)? | Try it on the Pixel first. Keep it only if it adds something over the heads-up notification. |
