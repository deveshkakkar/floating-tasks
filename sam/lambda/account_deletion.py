"""Owner-initiated, fail-closed erasure. The scheduled worker has no HTTP route."""
import hashlib
import hmac
import os
import secrets
import time
import uuid

import app

TABLE = app.TABLE
ENABLED = os.environ.get("ACCOUNT_DELETION_ENABLED") == "true"
QUEUE = "ACCOUNT_REMOVAL"
GRACE = 120  # drain API invocations before touching user records


def key(owner):
    return {"PK": QUEUE, "SK": owner}


def reply(status, **body):
    result = app.response(status, body)
    result["headers"]["cache-control"] = "private, no-store"
    return result


def handler(event, context):
    if not ENABLED:
        return reply(503, error="disabled")
    claims = event.get("requestContext", {}).get("authorizer", {}).get("jwt", {}).get("claims", {})
    owner = claims.get("sub")
    if not isinstance(owner, str) or claims.get("token_use") != "access":
        return reply(401, error="unauthorized")
    try:
        if str(uuid.UUID(owner)) != owner:
            raise ValueError()
        body = app.parse_json_object(event)
        now = int(time.time())
        job = TABLE.get_item(Key=key(owner), ConsistentRead=True).get("Item", {})
        if job.get("status") in ("QUEUED", "COMPLETE"):
            return reply(200, accepted=True)
        if body == {"action": "prepare"}:
            nonce = secrets.token_urlsafe(32)
            TABLE.put_item(Item={**key(owner), "status": "PREPARED", "created": now,
                                 "digest": hashlib.sha256(nonce.encode()).hexdigest(), "expiresAt": now + 900},
                           ConditionExpression="attribute_not_exists(PK) OR #s = :prepared",
                           ExpressionAttributeNames={"#s": "status"},
                           ExpressionAttributeValues={":prepared": "PREPARED"})
            return reply(200, challenge=nonce, accepted=False)
        if (set(body) != {"action", "challenge", "confirm"} or body["action"] != "confirm"
                or body["confirm"] != "DELETE" or not isinstance(body["challenge"], str)):
            raise ValueError()
        auth_time = int(claims.get("auth_time", 0))
        if (job.get("status") != "PREPARED" or job["expiresAt"] <= now
                or not job["created"] < auth_time <= now or now - auth_time > 300
                or not hmac.compare_digest(job["digest"], hashlib.sha256(body["challenge"].encode()).hexdigest())):
            return reply(403, error="fresh_approval_required")
        TABLE.put_item(Item={**key(owner), "status": "QUEUED", "after": now + GRACE},
                       ConditionExpression="#s = :prepared AND digest = :digest AND expiresAt > :now",
                       ExpressionAttributeNames={"#s": "status"},
                       ExpressionAttributeValues={":prepared": "PREPARED", ":digest": job["digest"], ":now": now})
        return reply(202, accepted=True)
    except (ValueError, TypeError, KeyError):
        return reply(400, error="invalid_request")
    except Exception as error:
        if app._is_conditional_write_conflict(error):
            return reply(409, error="request_changed")
        raise


def _require_fence(owner):
    marker = TABLE.get_item(Key=key(owner), ConsistentRead=True).get("Item", {})
    if marker.get("status") != "QUEUED" or marker.get("after", float("inf")) > time.time():
        raise RuntimeError("inactive removal request")


def _erase_page(owner, s3, cognito, bucket, pool):
    _require_fence(owner)
    # Always restart from the first remaining page. Never advance past a partial failure.
    pk = "USER#" + owner
    rows = TABLE.query(KeyConditionExpression="PK = :pk", ExpressionAttributeValues={":pk": pk},
                       ProjectionExpression="PK, SK", ConsistentRead=True, Limit=50)["Items"]
    if rows:
        for row in rows:
            if row["PK"] != pk:
                raise ValueError("wrong partition")
            if row["SK"].startswith("INTEGRATION#"):
                TABLE.delete_item(Key={"PK": row["SK"], "SK": "META"},
                                  ConditionExpression="attribute_not_exists(PK) OR #owner = :owner",
                                  ExpressionAttributeNames={"#owner": "owner"},
                                  ExpressionAttributeValues={":owner": owner})
            TABLE.delete_item(Key={"PK": pk, "SK": row["SK"]})
        return False
    prefix = f"users/{owner}/events/"
    page = s3.list_object_versions(Bucket=bucket, Prefix=prefix, MaxKeys=500)
    objects = [{"Key": obj["Key"], "VersionId": obj["VersionId"]}
               for group in ("Versions", "DeleteMarkers") for obj in page.get(group, [])]
    if objects:
        if any(not obj["Key"].startswith(prefix) for obj in objects):
            raise ValueError("wrong prefix")
        if s3.delete_objects(Bucket=bucket, Delete={"Objects": objects}).get("Errors"):
            raise RuntimeError("archive cleanup incomplete")
        return False
    if page.get("IsTruncated"):
        raise RuntimeError("incomplete listing")
    _require_fence(owner)
    try:
        cognito.admin_delete_user(UserPoolId=pool, Username=owner)
    except cognito.exceptions.UserNotFoundException:
        pass
    TABLE.put_item(Item={**key(owner), "status": "COMPLETE"}, ConditionExpression="#s = :queued",
                   ExpressionAttributeNames={"#s": "status"}, ExpressionAttributeValues={":queued": "QUEUED"})
    return True


def worker(event, context):
    if not ENABLED:
        return
    s3 = app.boto3.client("s3")
    cognito = app.boto3.client("cognito-idp")
    pool = os.environ["DELETION_POOL"]
    cursor = {}
    failed = 0
    while True:
        page = TABLE.query(KeyConditionExpression="PK = :q", ExpressionAttributeValues={":q": QUEUE},
                           ConsistentRead=True, **cursor)
        for job in page["Items"]:
            if job.get("status") != "QUEUED" or job["after"] > time.time():
                continue
            owner = job["SK"]
            try:
                if str(uuid.UUID(owner)) != owner:
                    raise ValueError("invalid account")
                _require_fence(owner)
                try:
                    cognito.admin_disable_user(UserPoolId=pool, Username=owner)
                except cognito.exceptions.UserNotFoundException:
                    pass
                while context.get_remaining_time_in_millis() > 10000:
                    if _erase_page(owner, s3, cognito, os.environ["HISTORY_BUCKET_NAME"], pool):
                        break
                if context.get_remaining_time_in_millis() <= 10000:
                    return
            except Exception:
                failed += 1
        if not page.get("LastEvaluatedKey"):
            break
        cursor = {"ExclusiveStartKey": page["LastEvaluatedKey"]}
    if failed:
        raise RuntimeError("account cleanup requires retry")
