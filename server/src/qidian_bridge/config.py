"""Runtime configuration, read from environment variables."""
from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Settings:
    host: str = "0.0.0.0"
    port: int = 8765
    token: str | None = None          # protects Kindle-facing endpoints (X-Token)
    agent_token: str | None = None    # protects /agent/* (userscript); defaults to token
    cache_dir: Path | None = None     # optional disk cache dir (persists across restarts)
    check_subscribe: bool = False     # if True, TOC also visits /subscribe/<id> (slower, more captcha risk)
    min_nav_interval: float = 2.0     # seconds between page navigations in the user's browser
    job_timeout: float = 120.0
    captcha_grace: float = 240.0      # extra time when the user has to solve a captcha by hand
    agent_online_window: float = 90.0
    log_file: Path | None = Path("logs/bridge.log")
    log_max_bytes: int = 512 * 1024        # 512 KB x 2 files (active + 1 backup) <= 1 MB total
    log_backups: int = 1                   # keep bridge.log + bridge.log.1 (QD_LOG_BACKUPS)

    @staticmethod
    def from_env() -> "Settings":
        token = os.getenv("QD_TOKEN") or None
        cdir = os.getenv("QD_CACHE_DIR", ".cache")
        lfile = os.getenv("QD_LOG_FILE", "logs/bridge.log")
        return Settings(
            host=os.getenv("QD_HOST", "0.0.0.0"),
            port=int(os.getenv("QD_PORT", "8765")),
            token=token,
            agent_token=os.getenv("QD_AGENT_TOKEN") or token,
            cache_dir=Path(cdir).resolve() if cdir else None,
            check_subscribe=os.getenv("QD_CHECK_SUBSCRIBE", "0") == "1",
            min_nav_interval=float(os.getenv("QD_MIN_NAV_INTERVAL", "2")),
            job_timeout=float(os.getenv("QD_JOB_TIMEOUT", "120")),
            log_file=Path(lfile).resolve() if lfile else None,
            log_max_bytes=int(os.getenv("QD_LOG_MAX_BYTES", str(512 * 1024))),
            log_backups=int(os.getenv("QD_LOG_BACKUPS", "1")),
        )
