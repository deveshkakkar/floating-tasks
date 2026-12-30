# Personal memory release guide

This guide covers the local memory and voice features in the current review branch. It supports an internal, synthetic-data pilot. It does not approve an App Store or external TestFlight release.

## Current behavior

- Brain stores original thoughts and dated follow-ups in an account-specific protected file on the phone.
- Brain search includes original wording and follow-up text.
- Connections compare local wording and show a dated passage with shared terms. Owners can link a pair, keep it separate, undo either choice, or exclude a thought from matching.
- Negation words such as `not`, `never`, `avoid`, `stop`, and `don't` suppress an automatic suggestion when only one passage contains them. An explicit owner link remains available.
- Private matching is local. Exploring a connection does not create a task, call an API, start research, or send a notification.
- Voice capture is available in builds prepared with the optional TinyASR package. The owner taps Speak, reviews the transcript, and taps Save. Audio is held in memory and is not uploaded by the transcription flow.
- Capture Thought in Shortcuts opens the editor. It does not start recording or create a task automatically.

## Physical-device test plan

Use a synthetic account and fictional notes. Record the build number, iOS version, device model, and result for each case.

### Capture and voice

1. Open Today and choose Type a thought. Save a note, then find the same wording in Brain.
2. Add a dated follow-up. Close and reopen the thought. Confirm that the original and follow-up remain separate.
3. Use Capture Thought from Shortcuts. Confirm that the editor opens without starting the microphone.
4. Tap Speak, allow microphone access, say a fictional sentence, stop, correct the transcript, and save it. Confirm that only the corrected text appears in Brain.
5. Cancel while recording. Confirm that no thought is added.
6. Deny microphone access. Confirm that typed capture remains available and no recording starts.
7. Interrupt recording with a phone call, headset removal, app backgrounding, and a second tap. Confirm that the app returns to a usable state and does not save partial audio as a thought.
8. Repeat the same phrase twice. Confirm that both captures have distinct IDs and that neither becomes a task automatically.

### Share Sheet

Open the app once with a synthetic account. Share a webpage to Brain while offline and verify it imports exactly once as a private thought after returning. Cancel another share. Choose a cloud task for a third, switch accounts before import and confirm only the original account can receive the pending item. Test a dropped response and retry.

### Split and export

1. Open a private thought containing two ideas on separate lines and a duplicate. Cancel the preview and confirm there are no new notes. Save the split once and verify two private copies plus the intact original.
2. In airplane mode export local Brain JSON. Verify the synthetic original, follow-ups, dates and copies. Cancel and repeat. A second account should never see the first account’s data. Delete synthetic test files when finished.

### Connections and privacy

1. Capture an older thought about a Raspberry Pi display and a later follow-up about an agent dashboard feed. Explore connections and confirm that the quoted passage and date identify the later evidence.
2. Capture two notes with generic shared words only. Confirm that no suggestion appears.
3. Capture `Check the dashboard feed` and `Do not check the dashboard feed`. Confirm that the pair is suppressed.
4. Link a suggested pair. Close and reopen both thoughts. Confirm that the link remains visible in both directions.
5. Keep a pair separate, reopen the source, and undo the dismissal. Confirm that the suggestion returns.
6. Exclude a thought from connections. Confirm that it remains searchable but has no suggestions or links.
7. Switch between two synthetic accounts. Confirm that neither account can see the other account's thoughts, follow-ups, privacy settings, or decisions.
8. Sign out during connection loading. Confirm that no late result appears after sign-out.

### Activity and approval

1. Save “Show Raspberry Pi display status” followed by “Raspberry Pi display status feed available”. Check the two dates and passages on Today. Verify the daily target and widget stay unchanged.
2. Switch Activity to Quiet, then Daily digest. Verify the Today prompt disappears before the selected local time. Try snooze, dismissal and a second account. Activity is in-app only. The app checks the latest eligible note after you open Brain or Activity, save, or return with history loaded. A newer note can replace the earlier suggestion.
3. On a non-private thought choose Review as a task. Change the title and cancel. Verify All Tasks is unchanged. Then approve one title and confirm it appears once in All Tasks. Confirm no follow-up text was uploaded. Retry an interrupted save and confirm one task ID. Mark the thought private and confirm the existing task is unchanged.

### Existing task safety

1. Create a thought and explore it. Confirm that Today, the widget, the agent feed, and the daily notification remain unchanged.
2. Dismiss a connection. Confirm that no task, research job, delegation, or external request is created.
3. Confirm that Apple Reminders and cloud tasks still behave as they did before the memory build.

## Privacy and release review

- [ ] Confirm the app requests microphone access only after the owner taps Speak.
- [ ] Confirm the signed app contains the microphone usage description.
- [ ] Confirm raw audio is not written to a file, logged, uploaded, or placed in the widget App Group.
- [ ] Confirm the optional TinyASR model and VAD files are present only in the main app target. The share extension and widget must not contain them.
- [ ] Confirm private thoughts, excluded thoughts, and local connection decisions are absent from network requests and task exports.
- [ ] Confirm the owner understands that local thoughts are not included in the existing AWS export and may be lost when the app is removed.
- [ ] Confirm a build without generated TinyASR artifacts still builds and provides typed capture.
- [ ] Confirm the physical-device checks above with VoiceOver and larger text.
- [ ] Record the tested commit, archive path, build number, Xcode version, iOS version, device model, and known gaps.
- [ ] Keep external research, autonomous delegation, spending, and automatic task creation disabled until their separate approval work is reviewed.

## Known gaps

- The current matching is local word overlap. It cannot establish intent for every pair of thoughts.
- Voice accuracy, energy use, and latency on natural speech, background noise, and older devices remain unverified.
- Action Button and Lock Screen behavior depends on the owner's Shortcut configuration and still needs physical-device confirmation.
- The existing task export does not include local thoughts or connection decisions.
- Permanent account deletion remains open under issue #39.

## Internal beta notes

Floating Brain is an experimental personal memory and task app. This pilot focuses on capturing thoughts, reviewing offline English voice transcripts, and exploring local connections. Use fictional task text and synthetic accounts. Do not use sensitive voice recordings or personal commitments during this test.

The main questions for this pilot are whether capture feels fast enough, whether the transcript is easy to correct, whether a resurfaced connection is useful, and whether privacy controls are understandable. Report the exact flow, device state, and observed result. Include a screenshot only after removing personal text.

## Draft listing copy

### Short description

Capture a thought, keep it private, and find useful connections later.

### Description

Floating Brain gives unfinished thoughts a place to stay. Type a note or, in a voice-enabled build, speak on your phone and review the words before saving. Add follow-ups without turning an idea into a task.

Brain can show a possible connection between two local thoughts with the original passage and date. You decide whether to link them, keep them separate, or exclude a thought from matching. Exploring a connection does not create a task or send your thought to a research service.

Task planning remains available when you choose it. Capture and memory stay separate from Today until you decide to act.

### TestFlight notes

This build includes local thought capture, Brain search, dated follow-ups, local connection review, and optional offline English voice capture. Voice capture requires the separately prepared TinyASR package. The pilot does not include autonomous research, delegation, or automatic task creation from thoughts.
