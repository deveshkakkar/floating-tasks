# Account removal

The deletion endpoint is disabled by default. **Do not enable on a personal stack.** First verify two disposable users on an isolated beta stack. The current development deployment does not have this worker.

## Request and recovery

When enabled, Settings requires typing DELETE, confirming, then a fresh ephemeral login for the same Cognito subject. The first POST to `/v1/account/delete` with action `prepare` stores only a short-lived challenge digest. Cancellation leaves no queued deletion. The confirming POST requires action `confirm`, the challenge, confirmation string DELETE and an access token authenticated after preparation and within five minutes. A queued request cannot be cancelled.

The owner-specific marker in the ACCOUNT_REMOVAL partition fences API requests, agent work, scheduled picks and Photon writes. After two minutes the scheduled worker disables the identity, conditionally deletes linked integration indexes, removes owner rows, then clears every version and delete marker under the exact owner prefix. It deletes the Cognito identity last. Each retry starts at the first remaining page. A completed marker remains to prevent stale sessions and static integrations recreating data. Investigate worker invocation errors and preserve the marker until cleanup has been independently verified. Do not disable the worker with unfinished jobs.

The device clears its current owner data on acknowledged acceptance. Recheck after lost responses. Other offline devices, legacy unowned queues, exports, provider records and operational logs may require separate cleanup. Apple Reminders originals are preserved. Test actual IAM, in-flight writers, deletion of the identity by subject, orphaned index handling and interruption before enabling for real users.

## Inventory for a synthetic account

Use an isolated test stack with a known Cognito subject. Use credentials scoped to the test table and bucket with DynamoDB Query and GetItem and S3 ListBucketVersions. Run from a Python environment with boto3.

```sh
python3 scripts/account_inventory.py --region "$REGION" --table "$TABLE" --bucket "$BUCKET" --subject "$TEST_SUB"
```

The output counts owner rows, linked integration indexes, event versions and delete markers. It excludes task bodies, tokens and identifiers. The script follows all pages and fails on an unexpected owner or prefix. It cannot detect an orphaned integration index after its owner row disappears. Preserve the index references until removal has been verified. Counts can change during active writes.

## Release checks

Use two synthetic accounts. Cancel after reauthentication, replay a confirmed request, simulate a stale token and interrupt each stage before and after its write. Test an orphaned lookup, partial batch failure, multiple object versions, an offline phone and a late webhook. Confirm that the second account is unchanged and that no task content or credentials reach logs. Establish retention for receipts, operational logs and messaging-provider records before promising an erasure deadline.
