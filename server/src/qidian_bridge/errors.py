from __future__ import annotations

from typing import Any


class BridgeError(Exception):
    status = 500
    code = "internal"

    def __init__(
        self,
        message: str = "",
        *,
        code: str | None = None,
        details: dict[str, Any] | None = None,
    ):
        super().__init__(message)
        if code:
            self.code = code
        self.message = message or self.code
        self.details = dict(details) if details else None


class NotLoggedIn(BridgeError):
    status, code = 401, "not_logged_in"


class Forbidden(BridgeError):
    status, code = 403, "forbidden"


class NotFound(BridgeError):
    status, code = 404, "not_found"


class Locked(BridgeError):
    status, code = 402, "locked"


class Conflict(BridgeError):
    status, code = 409, "conflict"


class Upstream(BridgeError):
    status, code = 502, "upstream"


class Busy(BridgeError):
    status, code = 503, "busy"


class BadRequest(BridgeError):
    status, code = 400, "bad_request"


class AgentOffline(BridgeError):
    status, code = 503, "agent_offline"
