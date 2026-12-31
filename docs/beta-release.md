# Personal-memory beta release checklist

This checklist prepares an internal, synthetic-data pilot. It does not approve an App Store submission, external TestFlight invitations, a production deployment, or use of real personal data.

## Before distribution

- [ ] Freeze the exact commit and build number. Record the Xcode version, iOS SDK, signing team, bundle identifiers, App Group, and extension versions.
- [ ] Run `python3 scripts/beta_preflight.py` from a clean checkout. Run the project checks and iOS simulator tests separately. Record the actual results and unresolved failures.
- [ ] Build the app, widget, and Share Extension with the local signing configuration. Inspect entitlements, privacy manifests, microphone usage text, and embedded resource lists.
- [ ] Use the internal beta stack and two synthetic accounts. Confirm callbacks, test users, storage, agent credentials, and deletion procedures are isolated from the development account.
- [ ] Keep TinyASR model preparation outside source control. Confirm the model and VAD licenses are bundled when voice is enabled, and confirm typed capture works when they are absent.
- [ ] Review the privacy policy URL, support URL, export-compliance answers, age rating and feedback contact. Do not invent missing answers.

## Physical-device acceptance

Run on the connected iPhone with fictional content and record the build number for each result.

1. Install over the previous build. Sign in, deny Reminders, capture a task and a thought, then relaunch offline.
2. Use Brain search, add a follow-up, split a multiline thought, and export local Brain JSON. Confirm the original and account boundaries remain intact.
3. Explore a local connection, link it, dismiss another, undo the dismissal, exclude a private thought, and check that Today, the widget and the agent feed do not change.
4. Review a thought as a task. Cancel once, approve once, retry an uncertain response, and confirm one stable task ID.
5. Use the Share Sheet with a URL and text. Select private Brain for one and cloud task for another. Switch accounts before import and retry an offline upload.
6. Use Speak when the packaged model is present. Test permission denial, cancel, a phone interruption, headset removal, backgrounding, a second recording, transcript correction, VoiceOver and large text.
7. Test Live, Daily digest and Quiet Activity modes, including pause, snooze, dismissal and local-time boundaries.
8. Test widget completion online, offline, after sign-out, and after account switching. Verify no duplicate completion or stale account data.
9. Exercise the existing All Tasks, history, snooze, repeat, agent token and Apple Reminders flows that the release touches.

## Release stop conditions

Stop distribution when account data crosses owners, a private thought leaves the device unexpectedly, a canceled review creates a task, a retry duplicates a task, voice resumes without a tap, a notification exposes private text, or a sign-out leaves an authenticated action active. Record the device state and preserve synthetic logs for diagnosis.

## Rollback

Preserve local thought files and pending Share Sheet files before installing an older writer. The local memory format can gain optional metadata. Verify the old build does not overwrite newer files before using it. Keep the AWS stack unchanged until the beta acceptance run is complete.
