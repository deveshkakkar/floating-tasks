# Local checks and deployment preflight

Run the backend, Pi, script, and TypeScript checks without AWS, Cognito, or
Photon credentials (install the Node dependencies with `npm ci` in `floating/`
first):

```bash
python3 scripts/check.py
```

Use `python3 scripts/check.py --python-only` to run the Python suites and
plist/JSON validation without Node. iOS simulator tests and SAM template lint
are separate CI jobs; see [CONTRIBUTING.md](../CONTRIBUTING.md).

## Deployment preflight

Run this before any AWS deployment:

```bash
python3 scripts/deployment_preflight.py \
  --account-id YOUR_12_DIGIT_AWS_ACCOUNT_ID \
  --domain-prefix your-unique-cognito-domain
```

Replace both placeholders. Select your AWS profile using `AWS_PROFILE` before
running it. The command checks local files, AWS/SAM CLI availability, and the
active AWS account through STS. It never deploys resources.

## Retain existing cloud tasks

Deploy the backend update first. With boto3 and the intended AWS profile configured, run
`python3 scripts/retention_migration.py --table TABLE_NAME --region REGION` to count
active cloud tasks with an expiry. Check the account, table and count before adding
`--apply`. Run the dry run again to verify zero remaining. Updates are conditional
on the original source, status and expiry. If a record changed during the scan,
review a fresh dry run before retrying. No task titles are printed.

## Recover a legacy thought snapshot offline

An array-only build cannot see journal captures or follow-ups. On a Mac with
Xcode, build the exporter from the repository root and run its synthetic test.

```bash
tools_dir=$(mktemp -d)
swiftc -O FloatingBrain/SharedCapture.swift scripts/recover_thoughts.swift -o "$tools_dir/recover-thoughts"
python3 scripts/verify_thought_recovery.py "$tools_dir/recover-thoughts"
```

Stop all writers. Keep the original backup untouched. Work on an offline copy
in a private, writable parent directory. Include the entire
`thoughts-<UUID>.edits` directory and the matching `thoughts-<UUID>.json` if
it ever existed. Use the owner UUID from those filenames.

```bash
"$tools_dir/recover-thoughts" "$offline_copy" "$owner_uuid"
```

The command prints the path to a new legacy array in a private sibling
directory only after decoding it and comparing every record with the replayed
history. Each run creates a separate snapshot. Treat it as sensitive plaintext.
On failure, discard any incomplete output and check the backup. The exporter
requires a journal with page zero and nonempty history. It cannot detect every
incomplete backup, including a missing legacy file with no surviving references
or a consistent older copy. Check counts against an independent inventory.

Use the snapshot only in isolation with an array-only reader. Never put it
alongside the original journal, which would replay the same edits twice.
This tool does not install a snapshot, reconcile later edits or modify the app.
