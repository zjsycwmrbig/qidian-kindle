"""Runtime configuration, read from environment variables."""
from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

VALID_DECODE_MODES = ("auto", "ocr", "composite")
VALID_OCR_BACKENDS = ("auto", "rapidocr", "vision", "none")


def normalize_decode_mode(value: str | None, default: str = "auto") -> str:
    mode = str(value or "").strip().lower()
    return mode if mode in VALID_DECODE_MODES else default


def normalize_ocr_backend(value: str | None, default: str = "auto") -> str:
    backend = str(value or "").strip().lower()
    return backend if backend in VALID_OCR_BACKENDS else default


def _env_int(name: str, default: int, lo: int, hi: int) -> int:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        val = int(raw.strip())
    except ValueError:
        return default
    return max(lo, min(hi, val))


def _env_float(name: str, default: float, lo: float, hi: float) -> float:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        val = float(raw.strip())
    except ValueError:
        return default
    return max(lo, min(hi, val))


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
    decode_mode: str = "auto"              # auto | ocr | composite
    ocr_backend: str = "auto"              # auto | rapidocr | vision | none
    ocr_min_confidence: float = 0.80       # minimum per-glyph OCR confidence
    ocr_max_low_conf_ratio: float = 0.05   # auto-mode fallback threshold to composite font
    # Guarded single-chapter VIP subscription (env-only; cannot be widened remotely from Kindle)
    enable_subscribe: bool = False         # QD_ENABLE_SUBSCRIBE=1 (also requires QD_TOKEN to be set)
    subscribe_max_coins: int = 50          # QD_SUBSCRIBE_MAX_COINS (per single chapter cap)
    subscribe_daily_max_coins: int = 300   # QD_SUBSCRIBE_DAILY_MAX_COINS (daily cumulative cap)
    subscribe_quote_ttl: float = 90.0      # QD_SUBSCRIBE_QUOTE_TTL (seconds before quote expires)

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
            decode_mode=normalize_decode_mode(os.getenv("QD_DECODE_MODE", "auto")),
            ocr_backend=normalize_ocr_backend(os.getenv("QD_OCR_BACKEND", "auto")),
            ocr_min_confidence=float(os.getenv("QD_OCR_MIN_CONFIDENCE", "0.80")),
            ocr_max_low_conf_ratio=float(os.getenv("QD_OCR_MAX_LOW_CONF_RATIO", "0.05")),
            enable_subscribe=os.getenv("QD_ENABLE_SUBSCRIBE", "0").strip() == "1",
            subscribe_max_coins=_env_int("QD_SUBSCRIBE_MAX_COINS", 50, 1, 10000),
            subscribe_daily_max_coins=_env_int("QD_SUBSCRIBE_DAILY_MAX_COINS", 300, 1, 100000),
            subscribe_quote_ttl=_env_float("QD_SUBSCRIBE_QUOTE_TTL", 90.0, 15.0, 600.0),
        )
