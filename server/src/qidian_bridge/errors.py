class BridgeError(Exception):
    status = 500
    code = "internal"

    def __init__(self, message: str = ""):
        super().__init__(message)
        self.message = message or self.code


class NotLoggedIn(BridgeError):
    status, code = 401, "not_logged_in"


class NotFound(BridgeError):
    status, code = 404, "not_found"


class Locked(BridgeError):
    status, code = 402, "locked"


class Upstream(BridgeError):
    status, code = 502, "upstream"


class Busy(BridgeError):
    status, code = 503, "busy"


class BadRequest(BridgeError):
    status, code = 400, "bad_request"


class AgentOffline(BridgeError):
    status, code = 503, "agent_offline"
