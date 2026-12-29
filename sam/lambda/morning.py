"""Reserve the same server selection that Today will read at delivery."""
from datetime import datetime, timedelta, timezone

import app


def notification_handler(event, _context):
    owner = app.user_id_from_event(event)
    if not owner:
        return app.response(401, {"error": "unauthorized"})
    try:
        value = app.parse_json_object(event)["deliveryAt"]
        app.validate_timestamp(value, required=True)
        delivery = datetime.fromisoformat(value.replace("Z", "+00:00"))
        now = datetime.now(timezone.utc)
        if not now < delivery <= now + timedelta(hours=26):
            raise ValueError()
    except (KeyError, TypeError, ValueError):
        return app.response(400, {"error": "invalid_delivery"})

    day = app.selection_date(delivery)
    selection = app.ensure_daily_selection(owner, date_key=day, delivery=delivery)
    return app._daily_response(selection, f"USER#{owner}", delivery=delivery)
