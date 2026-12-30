# Floating Brain AWS backend

This is a development stack defined with AWS SAM. It provisions a Cognito user pool and public OAuth client, an HTTP API, Python 3.12 Lambda functions, DynamoDB, an EventBridge daily scheduler, and a private versioned S3 archive bucket. You deploy and operate it in your own AWS account.

## Local checks

Run from the repository root:

```bash
python3 -m unittest discover -s sam/tests -v
sam validate --lint --template-file sam/template.yaml
sam build --template-file sam/template.yaml
```

The unit tests use local fixtures and need no AWS credentials. The other commands require the AWS SAM CLI; building also needs a suitable Python runtime or SAM's container build option. Validation/building does not deploy the stack.

## Deploy your own development stack

Configure an authenticated AWS CLI profile and choose a region, stack name, and globally unique Cognito hosted UI domain prefix. Use the guided deployment prompts to review changes and IAM permissions:

```bash
sam deploy --guided
```

Run this from the repository root after `sam build`. Set `CognitoDomainPrefix` in the prompts and choose `SelectionTimeZone` for your daily boundary. The default timezone is `America/Los_Angeles`; change it if that is not your intended timezone. Keep generated `samconfig.toml` deployment settings local.

Self-sign-up is disabled. Create a development user in your own Cognito user pool through the AWS console or your account's administrative process, then complete its initial password setup. Do not put account passwords or AWS keys in this repository.

Map the stack outputs into `Config/Local.xcconfig` for iOS, or the local environment for the messaging companion:

| Stack output | Client setting |
| --- | --- |
| `SyncApiBaseURL` | `FLOATING_BRAIN_API_URL` — origin only, without `/v1` |
| `CognitoAuthorizationEndpoint` | `COGNITO_AUTHORIZATION_ENDPOINT` |
| `CognitoTokenEndpoint` | `COGNITO_TOKEN_ENDPOINT` |
| `UserPoolClientId` | `COGNITO_CLIENT_ID` |

The configured callbacks are `floatingbrain://oauth/callback` for iOS and `http://127.0.0.1:8765/callback` for the companion. There is no OAuth client secret.

## API and optional integrations

Authenticated routes use the Cognito JWT subject to identify the user:

| Method and path | Purpose |
| --- | --- |
| `POST /v1/reminders/manage` | Owner-only cloud task changes. Send `externalId` and `action` (edit, archive, restore, delete, snooze, resume, undo). Snooze requires a future `snoozedUntil` ISO 8601 timestamp; undo only reopens a non-recurring completed cloud task. Apple Reminders are read-only here. Edits require `text`; deletion requires `confirm` equal to `DELETE`. |
| `POST /v1/reminders/notification` | Reserve or read the selection for the next 8 AM alert. Send the intended instant as `deliveryAt` in ISO 8601 format, within the next 26 hours. The server applies the same day boundary as Today. |
| `POST /v1/reminders/sync` | Reconcile a full Apple Reminders snapshot, including explicit completions |
| `GET /v1/reminders/active` | Read active tasks and the time of the last successful Reminders upload |
| `GET /v1/reminders/completed` | Read completed tasks with `externalId`, `text`, `source`, optional `completedAt`, `canUndo`, and `nextCursor` |
| `GET /v1/reminders/daily` | Read or materialize the day's ordered selection |
| `POST /v1/reminders/daily` | Replace today's ordered slots using the returned `date`, `previousIds` and distinct `ids` within `targetCount` (1–10, default 3). The account preference persists independently of selection expiry. On 409, reload before editing. |
| `GET /v1/reminders/archived` | Read archived reminders |
| `POST /v1/reminders/complete` | Complete a supported task |
| `POST /v1/reminders/restore` | Restore a supported archived reminder |
| `POST /v1/items/capture` | Capture text from the app |

Agent dashboard access uses separate scoped bearer tokens. Create and revoke
them from the signed-in owner routes `POST /v1/integrations` and
`POST /v1/integrations/revoke`. The create response contains the token once.
Store it only on a trusted dashboard server. Tokens are hashed in DynamoDB,
expire automatically and record `lastUsedAt`. Scopes are independent. Read and
suggestion access never imply permission to edit or complete tasks. The read-only dashboard route is
`GET /v1/agent/tasks?view=active|daily&limit=25&cursor=...`. It never creates a
daily selection. A revoked, expired or malformed token is rejected by the API
authorizer before the handler runs.

`DailySelectionUserId` is optional. Set it to your Cognito user's `sub` to materialize that user's selection on the scheduler; authenticated reads can create a missed selection on demand.

The optional `POST /v1/photon/webhook` uses webhook signature verification instead of Cognito authorization. To enable it, configure `PhotonUserId`, `PhotonAllowedSender`, and `PhotonWebhookSigningSecret`, and register the endpoint with your own Photon project. Supply the signing secret through a protected deployment process, not shell history, a committed config, or a pull request. The TypeScript companion is a separate process; starting it does not register this webhook.

## Reading current tasks

`GET /v1/reminders/active?limit=50` returns `items`, `nextCursor` and a nullable
`lastSyncAt` on each page. Older deployments omit this last field. Treat either
absence or null as unknown. It reports when the server accepted that account's
last full Apple Reminders upload. It cannot establish whether the device has
pending edits. Cloud captures, completions and reads do not advance it.
Keep the time of the API check separate.

Follow the opaque `cursor` until `nextCursor` is null. Filtering happens after
the underlying query, so even an empty page can have a successor. The page
size defaults to 25 and is limited to 50 database rows. The owner’s All Tasks
load uses `?view=allTasks&limit=500` to raise the ceiling to 500 evaluated rows.
Older servers still cap this request at 50. Large JSON responses may return
fewer items and a continuation cursor. Agent reads retain the 50-row cap. Each active page checks
the account's sync state before and after the strongly consistent query. During
an upload, after an interrupted write, or when the sync revision changes during
a page read, the API returns HTTP 503. Keep any previous data marked stale and
retry from page one. An interrupted upload needs a successful device sync to
make the active view available again. Separate pages do not form one transaction.
If the sync timestamp changes between pages, discard that pass and retry.
Use the active route for read-only displays. The daily route may create the
day's selection.

Snoozed cloud tasks remain in the active response with `snoozedUntil`, but are
excluded from Today, automatic selection, pinned slots, suggestions, dashboard
daily views, and the morning notification until that instant. `resume` removes
the snooze. These mutations use the same conditional revision guard as other
task edits and return HTTP 409 when a concurrent update won. The completed
route is paginated with the same opaque cursor format; `canUndo` is false for
Apple and recurring completions. Pass the returned `revision` unchanged with
`undo`. A stale revision returns 409 so a later completion stays intact.

## Apple reconciliation

Send the whole list in one upload, with a unique `syncId` and the original
`generatedAt` on retries. The maximum payload is 512 KiB with up to 500 active
and 500 completed entries. Never split a snapshot across uploads. The response
counts the validated input, including both groups in `received`. It is not a
count of all cloud reminders. Duplicate IDs and the reserved `capture:` namespace
are rejected before processing.

- Explicit completions in `completedItems` or the legacy mixed `items` array
  are archived before the row becomes completed. The next active query excludes
  these rows. Unchanged repeats skip the history write. Keep the existing S3
  archive configured and writable before updating the function.
- A missing active Apple row becomes eligible for soft deletion on the third
  distinct omission. The upload stages the count while preserving active status
  and lifetime. After accepting the snapshot, the server archives each such row
  before marking it deleted. An interrupted cleanup resumes on the next upload.
  Seeing an item again clears its counter, including repeated stale completions.
  Other sources and completed rows never participate in omission counting.
  A concurrent restore returns HTTP 409 if the observed row has changed.
- The server rejects older dated uploads and generation times over five minutes
  ahead. A newer edit may reopen a completion. When edit times tie, completion
  takes precedence. A late completion can be archived without overwriting a
  newer edit. The iOS client supplies a generation date and may omit an
  EventKit modification date. For an undated completion the server keeps a
  separate boundary based on the snapshot time and the previous edit. Only
  an explicitly newer modification reopens it. Once the account has submitted
  a dated upload, an undated snapshot is rejected with HTTP 409.
- Replaying the same payload under the last ID or one of the preceding eight
  accepted IDs returns an idempotent acknowledgment. Reusing a tracked ID
  with a different payload returns a conflict when a signature is available.
  iOS may generate a new UUID and date on retry. An identical list received
  during the first 24 hours of a partial upload reuses the original write time
  so the retry can skip refreshed rows. Matching content with the same generation
  time is counted once. After acceptance, a new UUID and a new generation time
  represent a new snapshot. A conditional claim expires after 20 seconds,
  longer than the current 15-second Lambda timeout. Retry a busy response after
  the lease expires. Revisit this lease if the timeout changes.

The existing table and versioned archive need no migration. Sync metadata
and reminder revisions are added on write. The active endpoint protects
readers from partial uploads. Direct table readers and the existing daily
selection may still observe individual writes before the new `lastSyncAt` is
committed. A failure between S3 and DynamoDB writes can leave another object
version. Large first uploads can exceed the Lambda
time budget or provisioned capacity. Verify timing with representative data
on a development stack before release. No change to phone scheduling is
part of this backend update.

## Retention and cleanup

Read [SECURITY.md](../SECURITY.md) before using personal data. DynamoDB TTL is asynchronous. The archive bucket has **no lifecycle expiry**, is versioned, and survives stack deletion; deleting a stack does not delete all stored task data. The template also does not configure a CloudWatch log retention period. Set retention and cleanup procedures for your deployment, and account for AWS charges.

## Connect a dashboard

From Settings → Integrations, issue a read-only token. Keep it in the dashboard server's secret store. Use a separate credential per installation so that revoking one does not affect the others. Pass the token as a Bearer credential over HTTPS. Keep it out of URLs, application logs and prompts.

```http
GET /v1/agent/tasks?view=active&limit=25 HTTP/1.1
Authorization: Bearer <server-held-token>
```

Example response with fictional data

```json
{"view":"active","items":[{"externalId":"capture:abc","text":"Collect print","source":"SHARE_EXTENSION","status":"ACTIVE","completed":false,"priority":0,"createdAt":"2026-12-24T10:00:00Z","modifiedAt":"2026-12-24T10:00:00Z","dueAt":null}],"nextCursor":null,"lastSyncAt":null}
```

Follow the active-feed cursor even on empty pages. If the server returns 503 during a sync, keep the last successful result and retry from page one. For the daily feed, use `?view=daily` without a cursor. An empty result can mean the phone or scheduler has yet to create the selection. The feed never generates one. Display the date, generation time and ordered slots, and record the dashboard's last successful read separately. The authorizer checks the owner record on every call and records last use. API Gateway can return 403 for invalid credentials as well as missing permissions.

## Submit a suggestion

Give the writer only `suggestions:write`. Generate one unique idempotency key per proposal and keep it unchanged on retries. A successful call returns HTTP 201 and the same ID on replay. A changed proposal using that key returns 409. The credential determines the agent name and owner.

```http
POST /v1/agent/suggestions HTTP/1.1
Authorization: Bearer <server-held-token>
Content-Type: application/json
Idempotency-Key: print-order-42

{"title":"Pick up the framed print","rationale":"The print shop confirmed it is ready."}
```

Titles and optional rationales are plain text, at most 500 characters each. Pending items stay out of active and daily feeds. Only an owner can decide what enters All Tasks.

Owner review uses the same Cognito access token as the iPhone task list.
`GET /v1/suggestions` returns pending proposals. Send the proposal ID with
`"action": "accept"` and an optional edited title, or `"action": "dismiss"`,
to `POST /v1/suggestions/decide`. A repeated decision returns the original
status. A competing decision returns 409. Accepted tasks enter All Tasks
and become eligible at the next selection without touching Apple Reminders.

### Propose a daily selection

An agent with **both** `tasks:read` and `suggestions:write` may propose up to the daily target of distinct existing active tasks. Include required pins. Use the date from the daily feed and a fresh `Idempotency-Key` on the existing `POST /v1/agent/suggestions` route. A read-only connection cannot propose or approve anything.

```json
{"date":"2026-12-27","picks":[{"externalId":"a","reason":"Due today"},{"externalId":"b","reason":"Ready to collect"},{"externalId":"c","reason":"High priority"}]}
```

The service looks up titles in the owner's partition. On approval, the phone submits the current ordered IDs as `previousIds`. The transaction checks the selection version, titles and active status. If another edit won the race, reload Today and dismiss or replace the stale proposal. A proposal expires from review at the next server day boundary.

## Daily pins

Use `POST /v1/reminders/manage` with the existing task ID and `{"action":"recurrence","externalId":"example","recurrence":{"frequency":"daily","interval":1,"alwaysInclude":true}}`. A daily pin consumes a slot before other candidates. Completion keeps today’s occurrence checked and links a reserved next-day slot to the next occurrence. Change the same rule to `alwaysInclude: false` to keep repeating without pinning.

## Owner data export

`GET /v1/account/export` requires the signed-in owner's Cognito access token. Integration tokens cannot use it. Follow the URL-encoded `nextCursor` as `cursor` until null, including across pages with no visible records. A cursor cannot be used for another account. Each page is read consistently, but changes during export may appear between pages.

Each request evaluates up to 500 rows. The serialized JSON body is capped at 2 MiB. If a single record cannot fit, the endpoint returns HTTP 502 with `export_item_too_large` and the export is incomplete.

The JSON contains current cloud task records, saved daily selections, suggestions and integration metadata. Credentials, sync internals, deletion markers, S3 history and unsent on-device captures are excluded. The file contains private text. Store it privately. Exporting has no effect on the account or its retention settings.

### Reviewed capture details

The owner capture endpoint accepts optional `priority` (integer 0–9), `dueAt` (ISO 8601 with offset) and `repeatFrequency` (`daily` or `weekly`) on each item. The handler validates all items before writing and stores each task with its details in one conditional write. A repeat without a date starts at capture time.

The iPhone offers an optional preview for trailing English phrases such as “Call Mom tomorrow every week high priority”. It recognizes today, tomorrow, every day, every week, high priority and low priority. The suggested time is 6 PM local and can be edited. Add without preview keeps the original text. Editing the text clears the preview. Ambiguous numeric dates stay in the title. No external model receives the draft.

### Opt-in agent changes

In Settings → Integrations, enable only the permissions needed for a new token. Existing credentials retain their scopes. `tasks:edit` and `tasks:complete` are off by default and grant direct writes without suggestion review. Add `tasks:read` separately if the agent needs to look up identifiers and revisions.

Send `POST /v1/agent/tasks` with the bearer token, JSON content type and a unique `Idempotency-Key` (1–128 printable ASCII characters excluding spaces). Use the exact `modifiedAt` returned by the task feed. Example request bodies follow.

```json
{"action":"edit","externalId":"capture:abc","modifiedAt":"2026-12-28T18:30:00Z","priority":1,"dueAt":null}
```

```json
{"action":"complete","externalId":"capture:abc","modifiedAt":"2026-12-28T18:45:00.004123Z"}
```

Edit accepts one or more of `text`, `priority` and `dueAt`. Null clears a due date. Completion accepts no edit fields. Both operations require an active non-repeating cloud task. Apple tasks, deletion, archive, snooze, recurrence and owner changes are excluded.

Success returns `ok` and the new `modifiedAt`. Retry an uncertain response with the identical body and key. A changed body using the same key, stale revision, unavailable task or rejected transaction returns 409. Refresh before considering a new change. The transaction checks the live integration, expiry and scope, and writes a redacted receipt with the task. Revocation blocks new authenticated requests. No token or task text is placed in the receipt.
