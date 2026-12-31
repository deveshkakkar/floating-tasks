# Privacy and data-handling review

This is an internal review aid. It does not replace the App Store privacy questionnaire, a privacy policy, legal advice, or owner approval.

## Data map

| Data | Default location | Leaves the device? | Owner action |
| --- | --- | --- | --- |
| Typed thought, follow-up, connection decision | Protected account-scoped local file | No | Save locally, exclude from matching, or export a local JSON copy |
| Voice samples and provisional transcript | Memory during a user-started recording | No transcription upload | Review and save the final text, or cancel |
| Cloud task selected by the owner | AWS API and DynamoDB | Yes, after explicit task capture or review | Confirm title and destination |
| Share Sheet private thought | Protected App Group queue, then local Brain | No | Choose private Brain |
| Share Sheet cloud task | Protected App Group queue, then AWS API | Yes, after explicit choice | Choose cloud task |
| Apple Reminders | EventKit and the configured sync API | Depends on the existing sync setting | Grant or deny Reminders access |
| Agent credentials and task data | Cognito, DynamoDB and integration metadata | Yes, for authorized routes | Create, scope, expire or revoke |

## Required checks

- [ ] Private thoughts, connection decisions and local exports are absent from network request bodies unless the owner explicitly copies a thought into a task.
- [ ] Voice-enabled builds contain the microphone purpose string. Audio is not written by the TinyASR capture path, and typed fallback works without model assets.
- [ ] Every cloud request derives ownership from the authenticated session or scoped integration. Client-selected owner IDs are ignored.
- [ ] Local files, App Group queues and widgets are account-scoped. Sign-out and account switching invalidate pending actions.
- [ ] Lock-screen and notification previews do not expose private thoughts or unreviewed research.
- [ ] Local Brain exports are labeled as unencrypted copies that can be synced by the selected destination.
- [ ] Export, deletion, backup, CloudWatch retention, S3 version retention and EventKit-original behavior are documented before promising erasure.
- [ ] TinyASR, Silero VAD and training-data notices are bundled and reviewed for the voice build.

## Current limitations

Account deletion requires a separately enabled stack, a fresh matching login and explicit confirmation. See [cleanup and retention](account-deletion.md). Local insight generation is opt-in. Only explicit approval sends reviewed content to an agent. Work records and returned evidence are included in cloud export. No autonomous spending or task creation is enabled. Physical-device evidence remains required for microphone routes, VoiceOver, Shortcuts, notification previews and older devices.
