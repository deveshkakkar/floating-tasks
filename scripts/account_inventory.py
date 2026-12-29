"""Count an owner's cloud records before deletion work. Read-only, no task content."""
import argparse
import json
from uuid import UUID


def inventory(db, s3, table, bucket, subject):
    if str(UUID(subject)) != subject:
        raise ValueError("Expected a canonical Cognito subject")
    partition = "USER#" + subject
    counts = dict(ownerRows=0, integrationIndexes=0, archiveVersions=0, deleteMarkers=0)
    pages = db.get_paginator("query").paginate(
        TableName=table, KeyConditionExpression="PK = :pk", ConsistentRead=True,
        ExpressionAttributeValues={":pk": {"S": partition}}, ProjectionExpression="PK, SK")
    for page in pages:
        for item in page["Items"]:
            if item["PK"]["S"] != partition:
                raise ValueError("Unexpected owner partition")
            counts["ownerRows"] += 1
            key = item["SK"]["S"]
            if not key.startswith("INTEGRATION#"):
                continue
            index = db.get_item(TableName=table, Key={"PK": {"S": key}, "SK": {"S": "META"}},
                                ConsistentRead=True, ProjectionExpression="#owner",
                                ExpressionAttributeNames={"#owner": "owner"}).get("Item")
            if index is not None:
                if index.get("owner") != {"S": subject}:
                    raise ValueError("Integration index owner mismatch")
                counts["integrationIndexes"] += 1

    prefix = f"users/{subject}/events/"
    for page in s3.get_paginator("list_object_versions").paginate(Bucket=bucket, Prefix=prefix):
        for collection, field in (("Versions", "archiveVersions"), ("DeleteMarkers", "deleteMarkers")):
            for entry in page.get(collection, []):
                if not entry["Key"].startswith(prefix):
                    raise ValueError("Unexpected archive prefix")
                counts[field] += 1
    return counts


if __name__ == "__main__":
    import boto3

    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("table", "bucket", "subject", "region"):
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args()
    session = boto3.Session(region_name=args.region)
    print(json.dumps(inventory(session.client("dynamodb"), session.client("s3"),
                               args.table, args.bucket, args.subject)))
