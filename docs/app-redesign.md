# Floating Brain redesign decision

Keep one AWS backend. Open the app to today's tasks, let a dashboard read them independently, and give generated suggestions a separate inbox. Ship session recovery first. This is a proposed design, with no deployment changes.

## A typical day

1. **Today** shows the three selected tasks, completion controls, Add and All Tasks. Show the last successful update and a small stale indicator when offline. Keep account, integrations, permissions, manual sync and diagnostics under Settings. First use offers Connect. A returning user can read their own cached list during temporary failures. Never display another account's cache.
2. **Inbox** shows a count of pending suggestions. Each card shows the proposed title, agent name and optional short rationale. Accept, edit then accept, or dismiss. Only accepted items enter All Tasks and become eligible for the next daily selection. Keep the current day's choices stable. Start with cloud tasks, without silently writing to Apple Reminders.
3. **Settings → Integrations** lists each connection's permissions, expiry and last use. A dashboard can keep working while the phone is offline. Disconnecting an agent leaves the phone signed in. Signing out clears local account data including widget snapshots.

## Session design

The development client has a 30-day refresh lifetime. The app already saves refresh tokens in Keychain and refreshes on 401. Startup in FloatingBrainApp.swift collapses a thrown restore error into signed out. CognitoTokenClient.swift discards OAuth error details and ReminderSyncAPIClient.swift repeats refresh logic. These are investigation targets. The cause of frequent prompts is unconfirmed.

Separate restoring, connected, temporarily unavailable and reconnect required. Retry after first unlock or network recovery. Share one in-flight refresh across concurrent calls, retry each request once with its original body and prevent late refreshes from undoing sign-out. Distinguish a rejected refresh grant from transport, Keychain and service errors. A second API 401 should surface a configuration or access error without a login loop. Record reason codes and counts only.

After testing, propose an explicit 180-day refresh lifetime for newly issued sessions, with short access tokens and refresh revocation on sign-out. Longer lifetime increases exposure if a device is compromised. Verify the change on a test client before rollout and keep a rollback to 30 days. Reauthentication remains possible after expiry or revocation. [Cognito refresh behavior](https://docs.aws.amazon.com/cognito/latest/developerguide/amazon-cognito-user-pools-using-the-refresh-token.html)

## API boundary

The existing v1 HTTP API already fronts Lambda and DynamoDB. Keep Cognito JWTs on phone routes. Preserve per-user partitions, Apple sync reconciliation and completion rules. Avoid direct database writes and shared keys in the app. [API Gateway guidance](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-api-usage-plans.html)

- A signed-in owner creates a named, expiring, revocable integration credential. Show the random secret once, store only a digest and metadata, and keep it on the dashboard server. A browser-only dashboard needs a server proxy or user sign-in. Never put credentials in a model prompt.
- Use an [HTTP API Lambda authorizer](https://docs.aws.amazon.com/apigateway/latest/developerguide/http-api-lambda-authorizer.html) on explicit agent routes with caching off initially. Derive owner and permissions from the credential. Reject missing, expired or revoked credentials with 401 and insufficient scope with 403. Rate-limit requests and redact tokens and task content from logs.
- With tasks:read, GET /v1/agent/tasks?view=active&limit=25&cursor=… returns items and nextCursor. Support view=daily for the existing selection. Reuse the current readers, bind cursors to owner and view, and return stable ID, title, status, source, due date and update time where available. No raw database keys. A read must not trigger selection changes.
- With suggestions:write, POST /v1/agent/suggestions accepts a title, optional rationale and Idempotency-Key. Return 201 and the pending ID, replay the same result on retry and reject changed content under that key with 409. No read permission implied. Treat generated content as inert text. Start with the existing agent as generator. No model service in the app.
- Store pending items separately from REMINDER# records. Only an owner JWT can list and resolve them. Atomically transition pending to accepted and insert one stable AI-sourced task, or mark dismissed. Replays cannot resurrect dismissed or completed tasks. Keep accepted tasks until explicit completion or removal. The current share capture handler overwrites by ID, assigns SHARE_EXTENSION and sets a 30-day TTL, so it is unsuitable unchanged. Test that Apple sync omissions leave these records alone.

## Five-user monthly estimate

US East (N. Virginia), 30 days, USD. Five users each make 30 app calls, 96 dashboard reads (every 15 minutes) and two suggestion writes per day. That is 19,200 small HTTP calls. With one extra authorization invocation per agent request and 30 scheduled runs, 33,930 Lambda invocations at an assumed 256 MB and 200 ms average use about 1,697 GB-seconds. Assume light bursts, under 100 MB stored, under 1 GB outbound and available standard allowances. No promotional credits assumed.

| Deployment | Monthly estimate | Decision |
| --- | ---: | --- |
| Current AWS stack | $0.02 | Reuse the existing routes, data and clients. |
| Supabase Free | $0 | Fits modeled usage. Requires porting identity, permissions, sync, scheduler and clients. Free projects can pause after a week of inactivity. |
| Supabase Pro | $25 starting price | No demonstrated need for paid capacity. |
| AWS plus Supabase Free | $0.02 before extra traffic | Mirroring duplicates private data and adds recovery and consistency work. |
| AWS plus Supabase Pro | $25.02 starting estimate | Same integration work plus the subscription. |

[HTTP API](https://aws.amazon.com/api-gateway/pricing/) at $1 per million costs $0.0192. [Lambda](https://aws.amazon.com/lambda/pricing/) fits 1M requests and 400,000 GB-seconds. [Cognito](https://aws.amazon.com/cognito/pricing/) assumes eligible direct sign-ins. [DynamoDB Standard](https://aws.amazon.com/dynamodb/pricing/provisioned/) at the deployed 5 read and 5 write units fits the 25/25 allowance. If consumed elsewhere, 720 × 5 × ($0.00013 + $0.00065) adds $2.81 per month. Test burst throttling separately, especially full sync. [Supabase pricing](https://supabase.com/pricing) includes 500 MB database and 5 GB egress on Free. [Supabase sessions](https://supabase.com/docs/guides/auth/sessions) can last indefinitely by default but still require working client refresh.

These are marginal service estimates, not a bill. Excludes model inference, messaging, backups, monitoring, data transfer overages, migration labor and taxes. Revisit Postgres if cross-task reporting or relational queries become a primary need. Measure real refresh failures, dashboard pagination and throttling before expanding.
