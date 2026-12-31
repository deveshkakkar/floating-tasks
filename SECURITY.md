# Security and data handling

Floating Brain is experimental. There is no published security support policy, supported release series, or response-time commitment yet.

## Report a vulnerability

Use this repository's **Security → Report a vulnerability** option if private vulnerability reporting is enabled. If it is unavailable, contact the maintainer through an established private channel and ask for a secure reporting route. Do not put credentials, personal task text, exploit details, or private logs in a public issue. A public issue may ask the maintainer to enable private reporting without disclosing the vulnerability.

Provide the affected commit, prerequisites, impact, and a minimal reproduction with synthetic data. Test only against accounts and infrastructure you control.

## Data flow and access

When authorized, the iOS app reads reminders from the `Floating Brain` list. Sync sends active task identifiers and text, plus completion events containing completed reminder text for history, to your configured AWS API. Cognito authenticates app and companion requests; the API derives the user partition from the JWT subject. The share extension queues each link or text in a protected App Group file under the active account identifier. Brain shares import locally as private thoughts. Only explicit cloud task shares use the task upload path. Pending files remain for that account after sign-out. New Siri task requests use the same owner-bound inbox. Legacy captures without a verified account are quarantined in local App Group defaults and never uploaded automatically.

The optional Photon integration processes messages through an external messaging provider. Its webhook verifies signature freshness and an exact configured sender; it does not filter conversation type or direction. The separate companion replies only to inbound iMessage messages from its configured sender in a direct conversation, and ignores groups, SMS, RCS, and unknown service metadata. Deploying either integration expands the places where task content and phone identifiers are processed. Use accounts and conversations you control.

The Pi adapter accesses DynamoDB directly, so its runtime needs temporary AWS credentials and a policy restricted to the intended user partition. Credential provisioning is not implemented by the Pi modules.

Voice-enabled builds use TinyASR locally after the user taps Speak. The microphone stream and provisional transcript are held in memory. The app writes no audio files and sends no voice data for transcription. Only Save persists the reviewed thought. Sign-out clears the visible list while the protected account file stays on this device. Thoughts are outside the AWS account export. The separate local Brain export includes private text, connection decisions, follow-ups and pending task titles. It creates an unencrypted copy at a destination the owner chooses. The destination may sync externally. Removing the app can remove the only copy.

## Storage and retention

| Location | Data and current behavior |
| --- | --- |
| Apple Reminders | Original reminders remain under the user's control. Cloud expiration is separate from deletion in Reminders. |
| DynamoDB tasks | Apple tasks use a 30-day TTL. New direct captures, messaging tasks and accepted suggestions have no automatic expiry. Legacy captures can still expire until migrated. Deleting a cloud task replaces its current record with a content-free marker to prevent replay. Historical copies in selections, suggestion records and archives are separate. Missing Apple reminders are reconciled across syncs, archived, and marked for later expiry. TTL deletion is asynchronous and is not a deletion deadline. |
| Suggestion records | Pending and resolved proposals include agent identity, title, rationale and any decision. No automatic expiry is configured. Dismissal records the decision and keeps the proposal for retry handling. |
| Agent changes | Editing and completing non-repeating cloud tasks require separate opt-in scopes. Successful writes retain the integration ID, action, time and digests of the task ID, request and retry key in the owner partition without a TTL. Account export includes the integration ID, action and time. |
| Agent access | Integration credentials are shown once. DynamoDB stores a digest, owner lookup, scopes, timestamps and revocation state. Revocation blocks new requests independently of TTL cleanup. Signing out of the phone does not disconnect agents. |
| DynamoDB daily selections | Daily selection records have a short TTL, currently two days. The same asynchronous deletion limitation applies. |
| S3 archives | Archived data is versioned and encrypted. The template retains the bucket when the stack is deleted and defines no lifecycle expiry, so archived versions persist until the operator removes them or configures retention. |
| iOS shared storage | Pending captures and widget task text are stored in the App Group container. Widget content and scheduled notification previews may expose task text. Pending captures do not have an automatic expiry. |
| Pi SQLite cache | Daily selections and display history are stored locally without automatic expiry or application-level encryption. Protect the device and remove its cache when decommissioning it. |
| Authentication | The app stores its session in Keychain. The widget can read a separate short-lived access token through the shared App Group Keychain while unlocked. The refresh token remains app-only. Pending widget actions contain task and session identifiers, never bearer tokens. The companion keeps access tokens in memory and refresh tokens in macOS Keychain or a restricted local file on Linux. |
| Operational logs and messaging services | The template does not specify a CloudWatch log retention period. Review logs and provider retention settings for your deployment. Avoid logging task bodies, tokens, or webhook secrets. |

Settings → Export my data saves a plain JSON file that includes private task content, saved selection history, suggestions and integration metadata. The export excludes credentials, unsent drafts and historical S3 backups. A saved copy remains wherever the owner placed it. Account deletion is disabled by default. See [account removal](docs/account-deletion.md) for safeguards and remaining caveats. Signing out is not a request to delete cloud data or queued captures. Before using real personal data, decide how to delete records, archive versions, caches, and logs across all components.

Agent work requires a dedicated, single-purpose credential. Approved titles, pseudonymous source revision fingerprints, linked IDs, revisions, agent reports, evidence and timestamps remain in the account partition and cloud export. Only trust integrations you control. An agent report is an assertion from that agent. Paid execution and outreach are outside the protocol. Local research preferences and interest choices are stored in an owner-specific protected file.

## Deployment configuration

Store real credentials outside source control. The iOS client ID and endpoints are public configuration, not secrets, but Xcode settings are embedded in the app and must never contain credentials. Use HTTPS endpoints, PKCE, narrowly scoped AWS permissions, and your own signing/provisioning configuration.

Before a public release, follow [docs/public-release.md](docs/public-release.md), review dependency advisories and all publishable Git refs, and enable private vulnerability reporting. Secret scanning is a useful check, not proof that a repository contains no sensitive information.
