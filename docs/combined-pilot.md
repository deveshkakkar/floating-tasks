# Combined personal-memory pilot

Use this script for one owner-run test session after the release checklist is complete. Use two synthetic accounts, fictional task text, and a disposable device. No external tester invitations, paid research, destructive deletion, or live personal data are part of this pilot.

## Test setup

- Record the commit, build number, iOS version, device model, timezone, and whether the optional TinyASR package is embedded.
- Prepare Account A and Account B with separate synthetic tasks. Give one agent token only `tasks:read` and a second token only the approved write scope used by the existing agent tests.
- Keep a copy of the pre-test local files and pending Share Sheet directory. Do not use a production account.

## Test sequence

1. With an established session, go offline. Save a typed thought and a multiline thought. Review a split, cancel and retry. Export local Brain JSON to a trusted folder. Reconnect and add a cloud task. Confirm only the task enters All Tasks.
2. Share a URL as private Brain and plain text as a cloud task. Return online and import. Confirm one local thought and one cloud task with no duplicate retries.
3. Speak a fictional note, correct the transcript, save it, and inspect Brain. Cancel a second recording and deny microphone access in a fresh simulator run.
4. Create two related notes. Explore their dated connection, link them, dismiss another pair, undo the dismissal, and exclude one thought. Search original and follow-up wording.
5. Review one thought as a task. Cancel, edit the title, approve, simulate an uncertain response, and retry the same title. Confirm one task appears and Today remains unchanged.
6. Switch to Quiet, Live and Daily digest modes. Test local-time boundaries, pause, snooze, dismissal and a new capture that replaces an older candidate.
7. Complete a widget task online and offline. Reconnect, sign out, sign in as Account B, and confirm no Account A task, thought or queued action appears.
8. Exercise existing All Tasks, history, repeat, agent-feed, Apple Reminders and daily-notification paths. Record any regression separately from the memory pilot.
9. Run the read-only inventory for a synthetic account. Inspect a local export and the owner cloud export. Confirm credentials and tokens are absent.

## Exit record

Record each case as pass, fail, blocked, or not applicable with a short observation. A pass requires the expected result on the device. A blocked case needs the exact missing capability. Keep screenshots synthetic and remove exported files after review.

## Additional checks in the same session

- In Activity, enable local insights, set a limit of one and repeat the same request. Verify that a duplicate consumes no extra slot, then pause. Check that private thoughts never appear. Track and dismiss a theme supported by two dated public notes. Other accounts should have separate settings.
- Seed two dedicated integrations on the isolated stack, one per work scope. Approve a fictional research question, verify the exact content, post a sourced answer and replay it. Repeat with cancellation and revocation. The ordinary read token must not see work orders.
- Approve an outcome on a synthetic cloud task with auto-completion off. Verify the report leaves the task active. Test a partial report, stale revision and a new explicit full-evidence approval with completion enabled. Undo from Activity. Verify Today and the widget after refresh.
- The normal pilot must keep account removal disabled. In a separate disposable beta stack only, rehearse cancellation before confirming. Run the account removal acceptance checks only after operator approval, with the second synthetic account as an isolation control. Never use the personal account for this step.

## Stop conditions

Stop the pilot if accounts cross, private text leaves the device unexpectedly, an unapproved task or agent action is created, a retry duplicates work, a recording starts without a tap, or an older build damages local memory. Preserve the synthetic files and report the smallest reproduction.
