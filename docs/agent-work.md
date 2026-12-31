# Owner-approved agent work

The SAM template defines the routes. They are available only after deployment. It creates bounded records only. It never starts a paid service, sends a message, delegates to another agent, or spends money.

## Owner routes

`GET /v1/work` returns a page of work records for the Cognito owner. The owner partition is derived from the JWT.

`POST /v1/work` accepts one of these bodies.

```json
{"action":"approve","id":"UUID","kind":"research","integrationId":"INTEGRATION_ID","title":"Investigate local options"}
```

```json
{"action":"approve","id":"UUID","kind":"outcome","integrationId":"INTEGRATION_ID","title":"Verify the result","externalId":"capture:abc","modifiedAt":"2026-12-30T12:00:00Z","autoComplete":false}
```

```json
{"action":"cancel","id":"UUID"}
```

Approval requires an active owner integration whose scopes are exactly `work:research` or `work:outcome`. Outcome approvals also require a current active, managed, non-repeating cloud task revision. A cancelled work record cannot be approved again. Approval is idempotent only when the reviewed fields are unchanged.

## Agent routes

The dedicated bearer token must carry exactly the matching work scope. Existing task scopes do not grant work access.

`GET /v1/agent/work` returns only approved, unexpired records for the authenticated integration. `POST /v1/agent/work` reports one result.

```json
{"action":"report","id":"UUID","source":"offline-run","result":"Evidence text","full":true}
```

Research reports become `REPORTED`. They never create tasks. Outcome reports are checked against the approved task revision. Apple Reminders, recurring tasks, stale revisions and cross-owner IDs return a conflict. An outcome with `autoComplete` requires `full:true` before it can become `COMPLETED`. Partial evidence remains reviewable and does not complete the task. Replaying the same report is safe. A changed report is rejected.

Approvals and reports transactionally verify the integration, expiry and dedicated scope. Revocation after authorization is handled by the transaction. Approvals expire after 24 hours. Evidence history stays available until account deletion. `result` and `source` are length-limited and returned as owner-controlled text.

## Operating limits

Both lists return up to 25 records. Continue using `nextCursor` as the `cursor` parameter, including after an empty page. Research approvals may include `dailyLimit` from 1 to 10. The signed-in owner chooses the cap for that approval. A transactional counter prevents simultaneous approvals from crossing it in the same UTC day. The app starts with sharing off. Requests containing obvious credential assignments, bearer tokens and sensitive URLs are rejected. This filter cannot identify arbitrary private information. Review every title.

Agent reports are assertions from the selected integration. There is no independent verification of its external systems. Grant auto-completion only to trusted evidence sources. Completion can be undone from the evidence screen while the same completion revision is current. Never run a research worker with access to another credential, messaging or payment tools. Revocation blocks future access but cannot retract work a third party has already read.
