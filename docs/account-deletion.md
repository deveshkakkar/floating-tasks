# Account deletion readiness

The deployed app supports export and sign-out. Neither deletes the account. The inventory below is read-only. There is no deletion endpoint or automated cleanup job yet.

## Inventory for a synthetic account

Use an isolated test stack with a known Cognito subject. Use credentials scoped to the test table and bucket with DynamoDB Query and GetItem and S3 ListBucketVersions. Run from a Python environment with boto3.

```sh
python3 scripts/account_inventory.py --region "$REGION" --table "$TABLE" --bucket "$BUCKET" --subject "$TEST_SUB"
```

The output counts owner rows, linked integration indexes, event versions and delete markers. It excludes task bodies, tokens and identifiers. The script follows all pages and fails on an unexpected owner or prefix. It cannot detect an orphaned integration index after its owner row disappears. Preserve the index references until removal has been verified. Counts can change during active writes.

## Proposed deletion sequence

1. Offer export in Settings. Explain what will remain, including original Apple reminders and user-saved exports. Require a fresh interactive Cognito sign-in for the same subject and a separate destructive confirmation. A silent token refresh must not count as reauthentication. Cancellation before confirmation leaves the account untouched.
2. Derive the subject exclusively from the verified identity. Persist one durable job per subject outside the data being removed. Reject owner writes, agent requests, scheduled selections, Apple sync and Photon deliveries for that subject. Account for in-flight writes and existing JWTs. Disable access and invalidate refresh sessions.
3. Revoke integrations. Remove each lookup index conditionally on its owner before deleting its owner row. Process the owner partition in pages and retry unprocessed writes. Enumerate every version and delete marker under the exact owner event prefix. Check individual failures even when the batch succeeds.
4. Verify empty storage after writers have stopped. Delete the Cognito identity last. A missing identity on retry is safe only when the job has already verified the data cleanup. Keep the minimum receipt needed for retry and prevent outstanding tokens or static scheduler configuration from recreating data.
5. On confirmed acceptance, clear the local session, shared widget snapshot and queue, pending notifications and account-owned drafts. Coordinate offline devices at their next authenticated contact. Never delete EventKit originals. Unattributed shared drafts need an ownership policy before automatic removal.

## Release checks

Use two synthetic accounts. Cancel after reauthentication, replay a confirmed request, simulate a stale token and interrupt each stage before and after its write. Test an orphaned lookup, partial batch failure, multiple object versions, an offline phone and a late webhook. Confirm that the second account is unchanged and that no task content or credentials reach logs. Establish retention for receipts, operational logs and messaging-provider records before promising an erasure deadline.
