# Floating Brain UI audit

Use the widget as the starting point. Opening Floating Brain should expand the same daily selection in the same order, with the same checkmarks. Keep the three places stable until tomorrow. A finished task stays crossed out. When all are done, show “Done for today” and leave All Tasks available by choice. Never fill a finished place with a new agent suggestion.

## What the simulator showed

A fresh iPhone 17 simulator build at default Large and Accessibility Extra Large opened signed out with Reminders permission undecided. No signed-in data, real device, VoiceOver session or production account was used. The remaining findings come from tracing the code.

- At Large, the first viewport contains a promotional panel about the apartment dashboard, a diagnostics button, zero counts, an Offline badge, and two list links. Neither account connection nor granting access is visible. “Not synced yet” appears above “Your private cloud copy stays up to date.”
- At Accessibility Extra Large, “Offline” breaks into “Off-” and “line”. The promotional panel alone takes roughly half the viewport. The first screen ends partway through the counts. The daily list and setup actions are entirely below it.
- Replace that first screen with “Connect to see today’s tasks” and a visible Sign In button. Explain Reminders access only when importing Apple tasks. Leave cloud-only tasks usable without permission. Distinguish unknown, empty, stale, signed out and failed refresh. Only show a count after a successful read.

## Changes to the proposed backlog, in order

1. **Add a prerequisite to #17 and #19.** Route completion by task origin on every surface. DashboardViewModel.swift sends Today to EventKit and All Tasks to the API. The backend rejects Apple completion with 409. Active and daily responses omit origin. Preserve source and stable identity in both responses. Keep daily membership fixed and overlay live completion state on those IDs. Reconcile Apple changes after sync. Verify one Apple and one cloud task from both screens, then reload, check the widget and query the dashboard. Completed rows must stay checked even when they leave the active feed.
2. **Expand #16.** Keep the last successful, account-scoped selection through temporary failures. The model clears both app and widget before fetching, and gates the daily fetch on a successful Apple list read. Fetch cloud data independently. Show the snapshot date when yesterday’s data is still visible. Clear private data on sign-out or account change and ignore late responses. Test locked launch, denied permission, expired session and airplane mode separately.
3. **Narrow #17.** Make Today the home screen. Remove the duplicate “See all” route to the same three tasks. Keep All Tasks and Add directly reachable. Move diagnostics and sync controls to Settings. Preserve consent copy when enabling sync. Give each completion button a generous hit area and a spoken label including the task title. Show failures beside the affected row. Verify first action visibility at both tested sizes.
4. **Fix capture before adding more writers.** Add currently saves to the cloud then reloads the list. A failed reload makes a successful save look unsuccessful. Keep a stable ID for retries and separate “Saved” from “Couldn’t refresh the list.” Label the destination. Test a failed list read after a successful write and confirm one record.
5. **Keep #18–19 read-first.** Return the same selection date, ordered IDs, origins and current completion state to the dashboard. A read should never generate a selection. The existing daily handler calls ensure_daily_selection, so the agent needs an explicitly read-only path. Show the last successful update.
6. **Change #20–21 to a review queue on demand.** Only show “Review 2 suggestions” below the daily list when pending items exist. Open a sheet with agent name, rationale, edit, accept and dismiss. Accept into All Tasks without altering today’s selection. Skip a permanent Inbox tab until review volume warrants it.

The first release succeeds when someone can open the widget, finish one task, reopen the app offline and recognize exactly what they finished. The dashboard should agree after the next successful sync.
