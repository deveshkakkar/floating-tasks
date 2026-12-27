#!/usr/bin/env python3
"""Review or migrate cloud-task TTLs. Dry-run is the default.

This deliberately excludes Apple Reminders. Use --apply only after reviewing
the printed count and the selected table/region.
"""
import argparse
import boto3
from boto3.dynamodb.conditions import Attr

MANAGED_SOURCES = ["SHARE_EXTENSION", "PHOTON", "AI"]


def scan(table):
    items = []
    query = {
        "FilterExpression": Attr("PK").begins_with("USER#") & Attr("SK").begins_with("REMINDER#")
        & Attr("status").eq("ACTIVE") & Attr("source").is_in(MANAGED_SOURCES),
        "ProjectionExpression": "PK, SK, #source, #status, expiresAt",
        "ExpressionAttributeNames": {"#source": "source", "#status": "status"},
    }
    while True:
        page = table.scan(**query)
        items.extend(page.get("Items", []))
        if not page.get("LastEvaluatedKey"):
            return items
        query["ExclusiveStartKey"] = page["LastEvaluatedKey"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--table", required=True)
    parser.add_argument("--region", default=None)
    parser.add_argument("--apply", action="store_true", help="remove TTL only from managed cloud tasks")
    args = parser.parse_args()
    table = boto3.resource("dynamodb", region_name=args.region).Table(args.table)
    candidates = [row for row in scan(table) if "expiresAt" in row]
    print(f"managed cloud records with TTL: {len(candidates)}")
    print(f"mode: {'apply' if args.apply else 'dry-run'}")
    if not args.apply:
        return 0
    for row in candidates:
        table.update_item(
            Key={"PK": row["PK"], "SK": row["SK"]},
            UpdateExpression="REMOVE expiresAt",
            ConditionExpression=Attr("status").eq("ACTIVE") & Attr("source").eq(row["source"])
            & Attr("expiresAt").eq(row["expiresAt"]),
        )
    print(f"updated: {len(candidates)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
