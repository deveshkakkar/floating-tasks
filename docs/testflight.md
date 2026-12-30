# Floating Brain TestFlight pilot

[Beta backlog](https://github.com/deveshkakkar/floating-tasks/milestone/2) · [Apple TestFlight guide](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/)

## Before inviting anyone

1. Confirm the Apple Developer team owns the app ID and both extension IDs. Verify the shared App Group and signing profiles for all three. Confirm the App Store Connect app record and agreements.
2. Select an isolated beta stack with synthetic accounts, separate storage and callback configuration. Verify changes to the live development deployment are not needed. Review the sign-up policy, reviewer access and account removal before distributing.
3. Review account data, task text, optional Reminders uploads, agent access and archive retention against [SECURITY.md](../SECURITY.md). The bundled manifests cover defaults access. They do not complete the App Store privacy questionnaire. Confirm the policy and support URLs, export compliance answers, and any required documentation with the owner.
4. Choose a unique build number. Archive Release using the correct team and distribution signing, overriding CURRENT_PROJECT_VERSION for the build. Run `python3 scripts/check_beta_archive.py /path/to/FloatingBrain.xcarchive`. Verify the embedded provisioning profiles, icons and entitlements in Organizer. Validate with Apple before uploading.
5. Only after authorization, upload, resolve processing warnings and add an internal group. For external testing, provide review contact details and a working demo login through App Store Connect. Never put credentials in this repository.

## Beta description

Floating Brain puts up to three tasks on your iPhone and Home Screen each day. Pick your own tasks, set a repeat schedule, or review a proposed list from a connected agent. Apple Reminders is optional.

The current personal-memory pilot also includes Brain, local thought connections, dated follow-ups, and optional offline English voice capture. These features are local review flows and remain separate from task creation.

## What to Test

Use made-up tasks. Include the build number, iOS version and approximate time in feedback. Redact personal details from screenshots.

- **Start offline.** Install over the previous build. Sign in, deny Reminders access, add four tasks and select three. Check their order in the widget. Relaunch in airplane mode. Sign out and confirm a second account cannot see the first account’s tasks or queued actions.
- **Check the morning alert.** Enable the reminder, change the three before 8 AM and compare the notification, Today and widget at delivery. Record the phone timezone. Confirm there is no second alert.
- **Complete from the widget.** Tap once online, then try offline. A clock marks pending work. Reconnect and reopen the app. Check that the dashboard and widget agree and no duplicate task appears.
- **Repeat and stop.** Choose a custom interval. Complete once, retry after losing connectivity, and verify a single new occurrence. Stop the series and verify the last task stays completed.
- **Review suggestions.** Use a test integration. Dismiss one suggestion, accept an edited task, then approve a three-task proposal. Confirm Today changes only on approval. Revoke access and check that the phone stays signed in.
- **Accessibility.** Repeat the primary flows with VoiceOver and Accessibility Extra Large. Check labels, focus order, truncation and destructive confirmations.
- **Capture a thought.** Use Type a thought on Today, save it, reopen it in Brain, and add a dated follow-up. Search for both the original and follow-up. Confirm the thought does not appear in Today, the widget, the agent feed, or the daily alert.
- **Review a local connection.** Use two fictional notes with a shared project term and a dated follow-up. Open Explore connections, inspect the quoted passage and date, link the pair, keep another pair separate, undo the dismissal, and exclude one thought. Confirm all decisions survive relaunch and stay within the account.
- **Check intent safety.** Use a positive note and a note beginning with “Do not”. Confirm the pair is not suggested automatically. Link it explicitly and confirm the owner decision is respected.
- **Test voice only when packaged.** Tap Speak, allow access, speak a fictional note, stop, correct the transcript, and save. Test cancel, denied permission, a phone call, headset removal, backgrounding, and a second recording. Confirm no audio file remains and that typed capture works when the model is unavailable.

## Release evidence

Track the commit, build number, SDK, test results, archive check, configuration environment and unresolved issues. Record the approved feedback email and review contact privately. The owner decides whether to invite external testers.

The memory and voice flows still require physical-device evidence for microphone, VoiceOver, Action Button or Lock Screen Shortcut behavior, energy use, natural speech accuracy, and older-device performance. Do not describe those behaviors as verified in release notes until the evidence is recorded.
