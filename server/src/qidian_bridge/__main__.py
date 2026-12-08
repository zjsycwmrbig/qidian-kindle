import copy
import logging
from logging.handlers import RotatingFileHandler

import uvicorn

from .app import create_app
from .config import Settings


class _QuietPollFilter(logging.Filter):
    """Drop repetitive 200 OK polling/log-ingest access lines so the bridge log stays readable."""

    def filter(self, record: logging.LogRecord) -> bool:
        msg = record.getMessage()
        if '" 200' in msg and ('/health?ping=1' in msg or '/agent/job?' in msg or '/agent/log' in msg or '/agent/prefetch_' in msg or '/agent/release_leader' in msg or '/agent/chapter_cache_state' in msg):
            return False
        return True


def _setup_logging(s: Settings) -> dict:
    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(name)s: %(message)s", datefmt="%Y-%m-%d %H:%M:%S")
    root = logging.getLogger()
    root.setLevel(logging.INFO)
    root.handlers.clear()

    stream_h = logging.StreamHandler()
    stream_h.setFormatter(fmt)
    root.addHandler(stream_h)

    if s.log_file and s.log_max_bytes > 0:
        s.log_file.parent.mkdir(parents=True, exist_ok=True)
        file_h = RotatingFileHandler(
            s.log_file,
            maxBytes=s.log_max_bytes,
            backupCount=max(0, s.log_backups),
            encoding="utf-8",
        )
        file_h.setFormatter(fmt)
        root.addHandler(file_h)

    access_log = logging.getLogger("uvicorn.access")
    access_log.addFilter(_QuietPollFilter())

    log_cfg = copy.deepcopy(uvicorn.config.LOGGING_CONFIG)
    log_cfg["formatters"]["access"]["fmt"] = "%(asctime)s %(client_addr)s - \"%(request_line)s\" %(status_code)s"
    log_cfg["formatters"]["access"]["datefmt"] = "%Y-%m-%d %H:%M:%S"
    # Route uvicorn logs to root handlers (so RotatingFileHandler captures HTTP lines too).
    for name in ("uvicorn", "uvicorn.error", "uvicorn.access"):
        if name in log_cfg.get("loggers", {}):
            log_cfg["loggers"][name]["handlers"] = []
            log_cfg["loggers"][name]["propagate"] = True
    return log_cfg


def main() -> None:
    s = Settings.from_env()
    log_cfg = _setup_logging(s)
    logging.getLogger("qidian.boot").info(
        "bridge starting on %s:%s | log=%s (max=%d KB, backups=%d)",
        s.host, s.port, s.log_file, s.log_max_bytes // 1024, s.log_backups,
    )
    uvicorn.run(create_app(s), host=s.host, port=s.port, log_level="info", log_config=log_cfg)


if __name__ == "__main__":
    main()
