# Floating Brain

Floating Brain is an experimental personal task dashboard. Use the iOS app to capture tasks in your AWS account and see the same daily selection in Today and the widget. Importing an Apple Reminders list is optional.

The repository is named `floating-tasks`. It contains working app and backend code alongside prototypes and design specifications. It is not a hosted service, and a fresh checkout has no configured cloud deployment.

## What is implemented

- An iOS 17+ SwiftUI app with Apple Reminders access, Cognito sign-in using PKCE, manual and optional foreground sync, Shortcuts integration, and opportunistic background refresh.
- A share extension that queues captured text and a widget that displays cached daily tasks.
- An AWS SAM backend with per-user task storage, daily selections, capture, completion, archive/restore endpoints, and an optional Photon webhook.
- An optional TypeScript messaging companion and Python modules for a Raspberry Pi reader/cache.

The Pi modules are not a finished display application. Analytics, hardware provisioning, and other ideas in [project_spec.md](project_spec.md), [DISPLAY_SPEC.md](DISPLAY_SPEC.md), [ANALYTICS_SPEC.md](ANALYTICS_SPEC.md), and [DESIGN.md](DESIGN.md) are specifications; they are not promises that every described feature exists.

## Start with local checks

The cross-platform checks need Python 3.12+ and Node.js 22.13+ with npm. They use fixtures and do not require AWS, Apple, or Photon credentials.

```bash
git clone https://github.com/deveshkakkar/floating-tasks.git
cd floating-tasks
npm ci --prefix floating
python3 scripts/check.py
```

For Python and configuration checks only, use `python3 scripts/check.py --python-only`. See [scripts/README.md](scripts/README.md) for the individual checks. GitHub Actions additionally validates the SAM template, scans for secrets, audits npm dependencies, and runs iOS tests on macOS.

## Explore related thoughts

In Brain, open a thought and choose **Explore connections**. The app compares original wording and dated follow-ups on this device. It shows up to five suggestions with at least two shared terms after skipping short words and common English words. Check the quoted passage and open its source before linking. The matcher skips common English negations when only one passage has them. It can still miss differences in intent.

**Link thoughts** keeps both originals. **Keep separate** hides the suggestion in both directions. Unlink a saved connection or open **Kept separate** to undo a dismissal. **Keep private** hides a thought from matching and hides its existing links while enabled. The thought stays searchable in Brain. These decisions are stored locally. Older builds may discard them when rewriting the local file. Exploring creates no cloud tasks, research requests or notifications.

For a multi-line thought, open **Review individual lines** to preview one thought per distinct nonempty line. Saving keeps the original. Copies inherit the original date and privacy setting. Later changes to a copy are independent.

**Settings → Export my data → Save local Brain JSON** works offline and includes private thoughts. Save it to a trusted destination. Cloud JSON remains a separate file.

## Save from the Share Sheet

Open the signed-in app once after updating. Share a webpage or text to Floating Brain Capture and choose a private local thought or an explicit cloud task. Reopen the app to import. The task option is available for text up to 500 Unicode scalars. A private share stays excluded from matching until you change it in Brain.

## Review an idea before acting

Choose **Review as a task** on a non-private thought. Edit the title and check where it will go before choosing **Create in All Tasks**. Cancel sends nothing. Each thought supports one task copy. A failed response leaves the approved title available for retry with the same ID. Changing privacy later does not remove an existing cloud copy.

Open **Activity** from Today for pending saves, local connections and task receipts. Live shows at most one connection below the plan after saving or browsing thoughts. Daily digest uses the latest eligible note at the chosen local cutoff. Quiet hides the Today prompt. Pause disables automatic matching. These are in-app controls and do not schedule notifications. See the [release guide](docs/personal-memory.md).

## Personal workflows

Activity → Local insights and interests offers opt-in, on-device prompts and themes. Set a daily limit or pause analysis. Tracking an interest is optional. The feature does not measure hours spent or use a paid provider.

[Reviewed agent work](docs/agent-work.md) uses separate credentials created in Settings → Integrations. Each approved request goes to one connection. A trusted outcome report can complete a specifically linked non-repeating cloud task only with the owner's explicit opt-in. The report remains in Activity after undo.

Use the [combined pilot](docs/combined-pilot.md) for verification. [Account removal](docs/account-deletion.md) remains disabled by default.

## Run the iOS app

Use Xcode on macOS with an iOS 17 or newer SDK. Open `FloatingBrain.xcodeproj` and select the **FloatingBrain** scheme. The app can build without cloud configuration; sign-in and sync become available after you configure your own backend.

1. Follow [sam/README.md](sam/README.md) to deploy a development stack.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`, which is ignored by Git.
3. Set the API origin, Cognito authorization/token endpoints, and public app client ID from your stack outputs. Preserve the example's `https:/$()/` syntax: Xcode otherwise treats `//` as a comment. Do not append `/v1` to the API origin.
4. For a device build, set your own `DEVELOPMENT_TEAM` and provision the app and both extensions. If changing identifiers, update the app, share extension, and widget bundle IDs; all three entitlements; and the App Group identifiers in `SharedCapture` and `SharedWidgetData` consistently.
5. Sign in and use **Add task** to save a fictional task. Check **All tasks** for the result. Use **Edit Today** to set a daily target from 1 to 10 (default 3). **Pick N for me** previews a random set of available tasks. Tap it again to reshuffle. Save updates Today, the widget and the dashboard. Cancel keeps your previous choices.
6. To import Apple tasks, create a Reminders list named **Floating Brain**, add some sample tasks, and connect it in Settings. Review the sync behavior below before uploading.

### Capture an idea

Tap **Type a thought** on Today, then **Save**. Open **Brain** to search the original wording and add dated follow-ups. These notes stay local to the account on this device. They do not enter the task list, agent feed or cloud export.

For offline English dictation, [prepare the TinyASR package](scripts/tinyasr/README.md#build-voice-support-in-floating-brain) before building. Tap **Speak**, allow microphone access, and tap **Stop recording** when finished. Review or correct the transcript before saving. Each recording lasts up to 45 seconds. Cancel discards the draft. Typed capture is available if microphone permission is denied or the optional model is absent.

Choose **Capture Thought** in Shortcuts for an Action Button or Lock Screen shortcut, or say “Capture a thought in Floating Brain” to Siri. It opens the editor in the foreground. Recording requires tapping **Speak**. This shortcut never creates a task and discards stale or signed-out requests.

### Managing tasks and morning reminders

In **All tasks**, use the menu beside a cloud task to edit its title, archive it or confirm deletion. Restore archived tasks from the archive button. Apple tasks stay under Apple Reminders control. New cloud captures no longer expire automatically. Older deployments need the [retention migration](scripts/README.md#retain-existing-cloud-tasks).

Use **Settings → 8 AM reminder** to turn alerts on or off independently of Apple Reminders access. Turning it off cancels pending alerts on that phone and stays off across refreshes and launches. The app asks the server for the selection that will be visible at the next 8 AM on the phone. This can reserve tomorrow’s list before midnight. Edit Today can still change it once the day starts.

The phone schedules one dated alert with the selected titles and six more mornings of generic reminders. Opening the app or a successful background refresh renews the schedule. If the next selection is unavailable, the notification invites you to open Today. Changes made elsewhere after the last refresh cannot update an offline phone.

### Find and export tasks

In **All Tasks**, search by title or use **Filter and sort** to combine source, deadline and high priority. Sort by title, priority or deadline. **Reset** clears the search and filters. The app loads all active pages before showing results and retains the last complete list if a refresh fails.

Choose **Settings → Export my data** and save the JSON file to a private location. This includes cloud tasks, stored selections, suggestions and integration details. See [export coverage](sam/README.md#owner-data-export) for exclusions.

### Daily rotation and repeating tasks

Choose **All tasks → … → Edit** to set a deadline and priority for a cloud task. Automatic selections favor overdue, due-today, high-priority and recently deferred tasks. A deferral means removing a task in Edit Today. The picker counts it once per available selection day and normally avoids repeating the last two days. Deadlines can override that cooldown. Manual selections stay in place.

Use **All Tasks → … → Repeat… → Daily → Always include in Today** to pin a daily task. Pins count toward the target, stay checked for the rest of the day after completion and survive reshuffling. Lowering the target preserves pins and trims the last unpinned choices first. The widget previews up to three tasks and shows how many more are in Today. Completing an occurrence leaves it checked and creates the next one with a different ID. The server uses its configured selection timezone and skips missed intervals. Choose **Never** on the new occurrence to stop repeating.

Tap a widget row to complete a cloud task. A clock means the update is pending. Tap again to retry or open the app to sync. Apple reminders require the app to process the action.

### Dashboard and agent access

Open **Settings → Integrations** to create a named, expiring connection. Choose **Read tasks** for a dashboard or **Submit suggestions** for an agent. Save the token when it appears. You can revoke an individual connection without signing out. The [API guide](sam/README.md#connect-a-dashboard) covers the server-side setup.

When suggestions are waiting, select **Review suggestions** below the daily list. Edit and accept a title to add it to All Tasks, or dismiss it. A connection with both permissions can also propose an ordered set of existing tasks within the daily target with reasons. Only approving that proposal replaces Today. The app does not send task data to an AI provider on its own. Only connect services you trust.

The native OAuth callback is `floatingbrain://oauth/callback`. Build settings are embedded in the app; they must never contain passwords, client secrets, or access tokens. Background refresh is scheduled by iOS and is not a guaranteed delivery mechanism.

### Optional foreground sync

After signing in and granting Reminders access, turn on **Sync while the app is open** in Settings. It starts off, and signing out turns it off. Enabling it, returning to the foreground, or receiving an EventKit change while active schedules a read after two quiet seconds. Only the list named **Floating Brain** is read. The app skips uploads that match the last successful upload in this app session. It keeps the comparison digest in memory for up to seven days, then allows a refresh on the next trigger to renew the 30-day cloud expiry. No new timer runs while the app is closed. Retries of one upload reuse its original sync ID and body. After an unsuccessful upload, the next change or foreground entry can retry the latest list. **Sync Now**, Shortcuts, and iOS background refresh remain separate triggers.

This sends the same full snapshot as **Sync Now**, including completed reminder text. A failed fetch, duplicate list name or unreadable reminder stops the upload. A successful empty list counts as a snapshot. The backend can archive an Apple reminder after three syncs omit it. An item still active on the device can become active again in the cloud. Check the source list before enabling this setting. Leaving the foreground or turning off the setting cancels pending reads. An upload already sent may still finish.

Run `ForegroundSyncTests` in Xcode with synthetic data. For an optional device check, use a dedicated development account, edit the list several times, return to the app and verify the sync result. With sync switched off, returning should leave the last sync result unchanged. This feature adds no background entitlement or permission request.

A simulator build check is available without signing:

```bash
xcodebuild -project FloatingBrain.xcodeproj -scheme FloatingBrain \
  -configuration Debug -sdk iphonesimulator -derivedDataPath .build-sim \
  CODE_SIGNING_ALLOWED=NO build-for-testing
```

## Components

| Directory | Purpose | Setup |
| --- | --- | --- |
| `FloatingBrain/`, `ShareExtension/`, `FloatingBrainWidget/` | iOS app and extensions | Instructions above |
| `sam/` | AWS infrastructure and Python API | [Backend guide](sam/README.md) |
| `floating/` | Optional Spectrum/Photon messaging companion | [Companion guide](floating/README.md) |
| `pi/` | Read-only DynamoDB adapter and SQLite cache | [Pi guide](pi/README.md) |
| `scripts/` | Local checks and deployment preflight | [Script guide](scripts/README.md) |

## Privacy, security, and release status

Task text leaves the device when you sync or capture to the cloud. Sync also sends completion events, including completed reminder text, for history. Widgets, notification previews, local caches, and optional messaging integrations can expose that text on other surfaces. DynamoDB expiry is asynchronous, and the archive bucket is retained without an expiry policy by default. See [SECURITY.md](SECURITY.md) for data handling, retention, and private reporting guidance.

Before publishing or distributing a deployment, work through the [public release checklist](docs/public-release.md).

Development guidance is in [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Floating Brain is licensed under the [MIT License](LICENSE). Third-party material retains its own licenses and notices, as described in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

For release preparation, see the [TestFlight pilot and device checklist](docs/testflight.md).
