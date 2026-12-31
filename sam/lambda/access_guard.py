"""Block existing JWTs, agents and automated sources after deletion acceptance."""
import importlib
import os

import app
from account_deletion import key


def handler(event, context):
    module, name = os.environ["GUARDED_HANDLER"].split(".")
    auth = event.get("requestContext", {}).get("authorizer", {})
    owner = app.user_id_from_event(event) or auth.get("lambda", {}).get("owner")
    if event.get("source") == "aws.scheduler":
        owner = os.environ.get("DAILY_SELECTION_USER_ID")
    elif event.get("routeKey") == "POST /photon/webhook" or event.get("rawPath") == "/photon/webhook":
        owner = os.environ.get("PHOTON_USER_ID")
    if owner:
        job = app.TABLE.get_item(Key=key(owner), ConsistentRead=True).get("Item", {})
        if job.get("status") in ("QUEUED", "COMPLETE"):
            return app.response(410, {"error": "account_removed"})
    return getattr(importlib.import_module(module), name)(event, context)
