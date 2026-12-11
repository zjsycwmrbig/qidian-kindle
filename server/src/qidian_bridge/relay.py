"""Multi-tab userscript relay + Mac-side persistent batch cache engine.

Each open Qidian browser tab registers a `worker_id` and long-polls `/agent/job`.
- Foreground Kindle requests (shelf/toc/chapter/comments) always take priority.
- Background batch tasks run locally on the Mac bridge and dispatch chapters across
  multiple open browser tabs in parallel, saving chapters + filtered comments (hot /
  min_count) directly to Mac disk cache. Kindle then pulls finished chapters & comments
  in bulk via `POST /batch/pull` with minimal radio wakeups.
- If any tab reports a captcha, dispatching pauses globally until the human solves it.
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import json
import logging
import random
import re
import secrets
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable
from urllib.parse import parse_qsl, quote, urlparse

from . import decoder as glyph_decoder
from . import fonts as font_compositor
from . import parsers
from .config import Settings, VALID_DECODE_MODES, normalize_decode_mode
from .errors import AgentOffline, BadRequest, Conflict, Forbidden, Locked, NotFound, NotLoggedIn, Upstream

log = logging.getLogger("qidian.relay")

Step = dict[str, Any]
NextStep = Callable[[list[dict[str, Any]]], "Step | None"]


@dataclass
class Job:
    kind: str
    first: Step
    next_step: NextStep
    id: str = field(default_factory=lambda: uuid.uuid4().hex[:12])
    worker_id: str | None = None
    last_worker_activity: float = 0.0
    results: list[dict[str, Any]] = field(default_factory=list)
    current: Step | None = None
    state: str = "queued"  # queued|running|captcha
    deadline: float = 0.0
    future: asyncio.Future = field(default_factory=lambda: asyncio.get_event_loop().create_future())
    captcha_extended: bool = False
    allow_failover: bool = True


class Relay:
    def __init__(self, settings: Settings):
        self.s = settings
        self._lock = asyncio.Lock()
        self.job: Job | None = None
        self.last_seen = 0.0
        self._workers: dict[str, float] = {}          # worker_id -> last_seen_ts
        self._polling = 0
        self._job_event = asyncio.Event()
        self._next_nav_at = 0.0
        self._cache: dict[tuple, tuple[float, Any]] = {}
        # Mac-side batch state
        self._batch_paused = False
        self._batch_captcha = False
        self._batch_tasks: list[dict[str, Any]] = []
        self._leases: dict[str, dict[str, Any]] = {}  # job_id -> {worker_id, task_id, ch_item, step, started}
        self._reading_target: dict[str, str] | None = None  # {book_id, chapter_id, url}
        self._prefetch_claims: dict[tuple[str, str, int], tuple[str, float]] = {}  # (bid,cid,seg)->(wid,exp)
        self._cached_cm_keys: set[tuple[str, str, int]] = set()
        self._scanned_cm_chapters: set[tuple[str, str]] = set()
        self._cached_rp_keys: set[tuple[str, str, str]] = set()
        self._scanned_rp_chapters: set[tuple[str, str]] = set()
        self._cover_urls: dict[str, str] = {}
        self._replay_leader: tuple[str, float] | None = None  # (worker_id, expire_ts)
        self.decode_mode: str = normalize_decode_mode(settings.decode_mode, "auto")
        self.glyph_store = glyph_decoder.GlyphStore(settings.cache_dir)
        self._subscribe_quotes: dict[str, dict[str, Any]] = {}
        self._subscribe_ledger: list[dict[str, Any]] = []
        self._load_runtime_settings()
        self._load_batch_state()
        self._load_subscribe_ledger()

    # ------------------------------------------------------------ status
    @property
    def workers_online(self) -> int:
        now = time.time()
        return sum(1 for ts in self._workers.values() if now - ts < self.s.agent_online_window)

    @property
    def agent_online(self) -> bool:
        return self._polling > 0 or self.workers_online > 0 or (time.time() - self.last_seen < self.s.agent_online_window)

    def _touch_worker(self, worker_id: str | None) -> str:
        wid = (worker_id or "default").strip() or "default"
        now = time.time()
        self.last_seen = now
        self._workers[wid] = now
        # Prune very stale workers (> 10 min)
        for k in [k for k, ts in self._workers.items() if now - ts > 600]:
            self._workers.pop(k, None)
        return wid

    # ------------------------------------------------------------ cache (mem + disk)
    def _cache_path(self, key: tuple) -> Path | None:
        if not self.s.cache_dir:
            return None
        name = "_".join(re.sub(r"[^a-zA-Z0-9_-]", "", str(k)) for k in key) + ".json"
        return self.s.cache_dir / name

    def _cached(self, key: tuple, ttl: float, refresh: bool = False):
        if refresh:
            return None
        hit = self._cache.get(key)
        if hit and time.time() - hit[0] < ttl:
            return hit[1]
        p = self._cache_path(key)
        if p and p.is_file():
            try:
                rec = json.loads(p.read_text(encoding="utf-8"))
                if time.time() - float(rec.get("ts", 0)) < ttl:
                    val = rec["val"]
                    self._cache[key] = (float(rec["ts"]), val)
                    return val
            except Exception:  # noqa: BLE001
                pass
        return None

    def _runtime_settings_file(self) -> Path | None:
        return (self.s.cache_dir / "runtime_settings.json") if self.s.cache_dir else None

    def _load_runtime_settings(self) -> None:
        p = self._runtime_settings_file()
        if not p or not p.is_file():
            return
        try:
            rec = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(rec, dict) and rec.get("decode_mode") in VALID_DECODE_MODES:
                self.decode_mode = str(rec["decode_mode"])
        except Exception:  # noqa: BLE001
            pass

    def _save_runtime_settings(self) -> None:
        p = self._runtime_settings_file()
        if not p:
            return
        try:
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(json.dumps({"decode_mode": self.decode_mode}, ensure_ascii=False), encoding="utf-8")
        except Exception:  # noqa: BLE001
            pass

    def get_settings(self) -> dict[str, Any]:
        backend = glyph_decoder.available_ocr_backend(self.s.ocr_backend)
        return {
            "decode_mode": self.decode_mode,
            "valid_decode_modes": list(VALID_DECODE_MODES),
            "ocr_available": backend is not None,
            "ocr_backend": backend,
            "glyph_cache_size": self.glyph_store.size(),
            "ocr_min_confidence": self.s.ocr_min_confidence,
            "ocr_max_low_conf_ratio": self.s.ocr_max_low_conf_ratio,
            "subscribe": self.subscribe_status(),
        }

    def set_decode_mode(self, mode: str) -> dict[str, Any]:
        norm = str(mode or "").strip().lower()
        if norm not in VALID_DECODE_MODES:
            raise BadRequest(f"decode_mode must be one of: {', '.join(VALID_DECODE_MODES)}")
        self.decode_mode = norm
        self._save_runtime_settings()
        log.info("decode_mode_updated mode=%s", self.decode_mode)
        return self.get_settings()

    @staticmethod
    def _chapter_cache_valid(chapter: dict[str, Any], desired_mode: str | None = None) -> bool:
        was_encrypted = bool(chapter.get("encrypted")) or bool(chapter.get("decoded_from_encrypted"))
        if not was_encrypted:
            return True
        fmode = str(chapter.get("font_mode") or "")
        mode = normalize_decode_mode(desired_mode, "auto") if desired_mode else None
        if mode == "ocr":
            return fmode == "ocr-v1"
        if mode == "composite":
            if fmode == "legacy-range":
                return True
            return fmode == "composite-v4" and any(
                isinstance(font, dict) and font.get("composite") is True
                for font in chapter.get("fonts") or []
            )
        # Default / auto mode: accept OCR v1, composite-v4, or legacy-range; invalidate older composite-v3/legacy unversioned
        if fmode in ("ocr-v1", "legacy-range"):
            return True
        if fmode in ("composite-v4", "composite-v3") and desired_mode is None:
            return any(
                isinstance(font, dict) and font.get("composite") is True
                for font in chapter.get("fonts") or []
            )
        if fmode == "composite-v4":
            return any(
                isinstance(font, dict) and font.get("composite") is True
                for font in chapter.get("fonts") or []
            )
        return False

    def _store(self, key: tuple, value: Any):
        ts = time.time()
        self._cache[key] = (ts, value)
        p = self._cache_path(key)
        if p:
            try:
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(json.dumps({"ts": ts, "val": value}, ensure_ascii=False), encoding="utf-8")
            except Exception:  # noqa: BLE001
                pass
        return value

    def _invalidate_cache(self, key: tuple) -> None:
        self._cache.pop(key, None)
        p = self._cache_path(key)
        if p and p.is_file():
            try:
                p.unlink()
            except Exception:  # noqa: BLE001
                pass

    # ------------------------------------------------------------ batch persistence
    def _batch_file(self) -> Path | None:
        return (self.s.cache_dir / "batch_tasks.json") if self.s.cache_dir else None

    def _save_batch_state(self) -> None:
        p = self._batch_file()
        if not p:
            return
        try:
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(json.dumps({"paused": self._batch_paused, "tasks": self._batch_tasks}, ensure_ascii=False), encoding="utf-8")
        except Exception:  # noqa: BLE001
            pass

    def _load_batch_state(self) -> None:
        p = self._batch_file()
        if not p or not p.is_file():
            return
        try:
            rec = json.loads(p.read_text(encoding="utf-8"))
            self._batch_paused = bool(rec.get("paused"))
            self._batch_tasks = rec.get("tasks") or []
            for t in self._batch_tasks:
                for ch in t.get("chapters") or []:
                    if ch.get("state") == "running":
                        ch["state"] = "pending"
                if t.get("state") == "running":
                    t["state"] = "paused" if self._batch_paused else "queued"
                self._recompute_task(t)
        except Exception:  # noqa: BLE001
            self._batch_tasks = []

    @staticmethod
    def _recompute_task(t: dict[str, Any]) -> None:
        chs = t.get("chapters") or []
        done = sum(1 for c in chs if c.get("state") == "done")
        failed = sum(1 for c in chs if c.get("state") == "failed")
        running = [c.get("title") for c in chs if c.get("state") == "running"]
        pending = sum(1 for c in chs if c.get("state") == "pending")
        t["ch_done"] = done
        t["ch_failed"] = failed
        t["ch_total"] = len(chs)
        t["cmt_done"] = sum(int(c.get("cmt_done") or 0) for c in chs)
        t["cmt_total"] = sum(int(c.get("cmt_total") or 0) for c in chs)
        t["active_chapters"] = running
        t["updated_at"] = int(time.time())
        if pending == 0 and not running:
            if failed > 0 and done == 0:
                t["state"] = "failed"
            elif failed > 0:
                t["state"] = "partial"
            else:
                t["state"] = "done"

    def _expire_stale_leases(self) -> None:
        now = time.time()
        for jid, lease in list(self._leases.items()):
            last_hb = lease.get("last_hb", lease["started"])
            # Reclaim if worker went silent > 90s (or total > 300s) and not waiting on captcha
            if not self._batch_captcha and (now - last_hb > 90 or now - lease["started"] > 300):
                log.warning("reclaim stale batch lease jid=%s wid=%s ch=%s", jid, lease["worker_id"], lease["ch_item"].get("title"))
                lease["ch_item"]["state"] = "pending"
                self._leases.pop(jid, None)
                self._recompute_task(lease["task"])

    def _lease_batch_step(self, worker_id: str) -> dict[str, Any] | None:
        """Assign an existing or new batch chapter lease to `worker_id`."""
        self._expire_stale_leases()
        # Return existing active lease for this worker (survives page navigation!)
        for jid, lease in self._leases.items():
            if lease["worker_id"] == worker_id:
                return {"idle": False, "job_id": jid, "step": lease["step"], "state": "captcha" if self._batch_captcha else "running"}
        if self._batch_paused or self._batch_captcha:
            return None
        for t in self._batch_tasks:
            if t.get("state") not in ("queued", "running"):
                continue
            for ch in t.get("chapters") or []:
                if ch.get("state") != "pending":
                    continue
                # Fast-path: if chapter AND comments aren't needed (already cached on Mac disk)
                cid = str(ch["id"])
                bid = str(t["book_id"])
                mode = t.get("comment_mode", "hot_or_count")
                min_cnt = int(t.get("comment_min_count", 10))
                cached_ch = self._cached(("ch", bid, cid), 86400 * 7)
                if cached_ch and mode == "none":
                    ch["state"] = "done"
                    ch["cmt_done"] = 0
                    ch["cmt_total"] = 0
                    self._recompute_task(t)
                    self._save_batch_state()
                    continue
                # Lease this chapter + its filtered comments as one tab-local step!
                ch["state"] = "running"
                t["state"] = "running"
                jid = "b_" + uuid.uuid4().hex[:10]
                step = {
                    "kind": "chapter",
                    "url": f"https://www.qidian.com/chapter/{bid}/{cid}/",
                    "comment_filter": {"mode": mode, "min_count": min_cnt},
                }
                self._leases[jid] = {
                    "worker_id": worker_id,
                    "task": t,
                    "ch_item": ch,
                    "step": step,
                    "started": time.time(),
                    "last_hb": time.time(),
                }
                log.info("batch lease start jid=%s wid=%s ch=%s (%s)", jid, worker_id, cid, ch.get("title"))
                self._recompute_task(t)
                self._save_batch_state()
                return {"idle": False, "job_id": jid, "step": step, "state": "running"}
        return None

    @staticmethod
    def _norm_url(u: str | None) -> str:
        if not u:
            return ""
        u = re.sub(r"^https?://", "", u.strip())
        u = u.split("?", 1)[0].split("#", 1)[0].rstrip("/")
        return u

    @classmethod
    def _url_matches(cls, cur_url: str | None, target_url: str | None) -> bool:
        if cls._norm_url(cur_url) != cls._norm_url(target_url):
            return False
        t_q = dict(parse_qsl(urlparse(target_url or "").query, keep_blank_values=True))
        if not t_q:
            return True
        c_q = dict(parse_qsl(urlparse(cur_url or "").query, keep_blank_values=True))
        return all(c_q.get(k) == v for k, v in t_q.items())

    def _try_reserve_nav(self) -> tuple[bool, float]:
        now = time.time()
        if now < self._next_nav_at:
            return False, round(self._next_nav_at - now, 2)
        self._next_nav_at = now + self.s.min_nav_interval + random.uniform(0, 1.5)
        return True, 0.0

    # ------------------------------------------------------------ reading sync & idle prefetch
    def set_reading_target(self, book_id: str, chapter_id: str) -> dict[str, Any]:
        self._check_id(book_id, chapter_id)
        url = f"https://www.qidian.com/chapter/{book_id}/{chapter_id}/"
        changed = (not self._reading_target) or (self._reading_target.get("url") != url)
        self._reading_target = {"book_id": str(book_id), "chapter_id": str(chapter_id), "url": url}
        if changed:
            log.info("reading sync target=%s/%s", book_id, chapter_id)
            self._job_event.set()
        return {"ok": True, "url": url}

    def _scan_cached_cm_chapter(self, bid: str, cid: str) -> None:
        ch_key = (bid, cid)
        if ch_key in self._scanned_cm_chapters:
            return
        self._scanned_cm_chapters.add(ch_key)
        # Seed from RAM cache
        for k in list(self._cache.keys()):
            if len(k) >= 5 and k[0] == "cm" and str(k[1]) == bid and str(k[2]) == cid and int(k[4]) == 1:
                self._cached_cm_keys.add((bid, cid, int(k[3])))
        # Seed from disk cache once per chapter (single directory glob instead of 160 stat/read calls per claim)
        if self.s.cache_dir and self.s.cache_dir.is_dir():
            pat = f"cm_{bid}_{cid}_*_1.json"
            prefix = f"cm_{bid}_{cid}_"
            suffix = "_1.json"
            for p in self.s.cache_dir.glob(pat):
                name = p.name
                if name.startswith(prefix) and name.endswith(suffix):
                    mid = name[len(prefix):-len(suffix)]
                    if mid.lstrip("-").isdigit():
                        self._cached_cm_keys.add((bid, cid, int(mid)))

    def _scan_cached_rp_chapter(self, bid: str, cid: str) -> None:
        ch_key = (bid, cid)
        if ch_key in self._scanned_rp_chapters:
            return
        self._scanned_rp_chapters.add(ch_key)
        for k in list(self._cache.keys()):
            if len(k) >= 5 and k[0] == "rp" and str(k[1]) == bid and str(k[2]) == cid and int(k[4]) == 1:
                self._cached_rp_keys.add((bid, cid, str(k[3])))
        if self.s.cache_dir and self.s.cache_dir.is_dir():
            pat = f"rp_{bid}_{cid}_*_1.json"
            prefix = f"rp_{bid}_{cid}_"
            suffix = "_1.json"
            for p in self.s.cache_dir.glob(pat):
                name = p.name
                if name.startswith(prefix) and name.endswith(suffix):
                    mid = name[len(prefix):-len(suffix)]
                    if mid:
                        self._cached_rp_keys.add((bid, cid, mid))

    def chapter_cache_state(
        self, worker_id: str | None, book_id: str, chapter_id: str, mode: str = "replay"
    ) -> dict[str, Any]:
        self._check_id(book_id, chapter_id)
        wid = self._touch_worker(worker_id)
        if mode == "replay":
            is_leader, leader_wid = self._check_replay_leader(wid)
            if not is_leader:
                return {"standby": True, "leader": leader_wid, "cached_segments": [], "cached_replies": []}
        bid, cid = str(book_id), str(chapter_id)
        self._scan_cached_cm_chapter(bid, cid)
        self._scan_cached_rp_chapter(bid, cid)
        segs = sorted(seg for (b, c, seg) in self._cached_cm_keys if b == bid and c == cid)
        rids = sorted(rid for (b, c, rid) in self._cached_rp_keys if b == bid and c == cid)
        return {"standby": False, "cached_segments": segs, "cached_replies": rids}

    def store_prefetched_batch(
        self,
        book_id: str,
        chapter_id: str,
        comments: list[dict[str, Any]],
        replies: list[dict[str, Any]],
    ) -> dict[str, int]:
        self._check_id(book_id, chapter_id)
        c_saved = 0
        r_saved = 0
        for item in comments:
            try:
                seg = int(item["segment"])
                payload = item["payload"]
                if self.store_prefetched_comment(book_id, chapter_id, seg, payload):
                    c_saved += 1
            except Exception:  # noqa: BLE001
                continue
        for item in replies:
            try:
                rid = str(item["root_id"])
                payload = item["payload"]
                if self.store_prefetched_reply(book_id, chapter_id, rid, payload):
                    r_saved += 1
            except Exception:  # noqa: BLE001
                continue
        return {"comments_saved": c_saved, "replies_saved": r_saved}

    def _check_replay_leader(self, wid: str) -> tuple[bool, str]:
        """Enforce single-tab exclusivity in replay mode with automatic 6s failover."""
        now = time.time()
        if self._replay_leader is None or now >= self._replay_leader[1] or self._replay_leader[0] == wid:
            self._replay_leader = (wid, now + 6.0)
            return True, wid
        return False, self._replay_leader[0]

    def release_replay_leader(self, worker_id: str | None) -> bool:
        wid = (worker_id or "default").strip() or "default"
        if self._replay_leader and self._replay_leader[0] == wid:
            self._replay_leader = None
            return True
        return False

    def claim_prefetch_segment(
        self, worker_id: str | None, book_id: str, chapter_id: str, candidates: list[int], mode: str = "simulate"
    ) -> dict[str, Any]:
        self._check_id(book_id, chapter_id)
        wid = self._touch_worker(worker_id)
        if mode == "replay":
            is_leader, leader_wid = self._check_replay_leader(wid)
            if not is_leader:
                return {
                    "segment": None,
                    "cached_count": 0,
                    "total": len(candidates),
                    "all_cached": False,
                    "standby": True,
                    "leader": leader_wid,
                }
        bid, cid = str(book_id), str(chapter_id)
        now = time.time()
        # Prune expired claims
        for k in [k for k, (_w, exp) in self._prefetch_claims.items() if now >= exp]:
            self._prefetch_claims.pop(k, None)

        self._scan_cached_cm_chapter(bid, cid)

        seen: set[int] = set()
        ordered: list[int] = []
        for s in candidates:
            si = int(s)
            if si not in seen:
                seen.add(si)
                ordered.append(si)

        cached_count = 0
        chosen: int | None = None
        for seg in ordered:
            if (bid, cid, seg) in self._cached_cm_keys:
                cached_count += 1
                self._prefetch_claims.pop((bid, cid, seg), None)
                continue
            if chosen is None:
                claim = self._prefetch_claims.get((bid, cid, seg))
                if claim is None:
                    chosen = seg

        if chosen is not None:
            self._prefetch_claims[(bid, cid, chosen)] = (wid, now + 20.0)

        return {
            "segment": chosen,
            "cached_count": cached_count,
            "total": len(ordered),
            "all_cached": cached_count >= len(ordered),
        }

    def store_prefetched_comment(self, book_id: str, chapter_id: str, segment: int, raw_json: dict[str, Any]) -> bool:
        self._check_id(book_id, chapter_id)
        bid, cid, seg = str(book_id), str(chapter_id), int(segment)
        self._prefetch_claims.pop((bid, cid, seg), None)
        key = ("cm", bid, cid, seg, 1)
        if self._cached(key, 86400 * 7) is not None:
            self._cached_cm_keys.add((bid, cid, seg))
            return False
        parsed = parsers.parse_review_list(raw_json, seg, 1)
        self._store(key, parsed)
        self._cached_cm_keys.add((bid, cid, seg))
        return True

    def store_prefetched_reply(self, book_id: str, chapter_id: str, root_id: str, raw_json: dict[str, Any]) -> bool:
        self._check_id(book_id, chapter_id, root_id)
        bid, cid, rid = str(book_id), str(chapter_id), str(root_id)
        key = ("rp", bid, cid, rid, 1)
        if self._cached(key, 86400 * 7) is not None:
            self._cached_rp_keys.add((bid, cid, rid))
            return False
        parsed = parsers.parse_reply_list(raw_json, rid, 1)
        self._store(key, parsed)
        self._cached_rp_keys.add((bid, cid, rid))
        return True

    def cached_reply_ids(self, book_id: str, chapter_id: str, root_ids: list[str]) -> list[str]:
        bid, cid = str(book_id), str(chapter_id)
        hits = []
        for rid in root_ids:
            rs = str(rid)
            if (bid, cid, rs) in self._cached_rp_keys or self._cached(("rp", bid, cid, rs, 1), 86400 * 7) is not None:
                self._cached_rp_keys.add((bid, cid, rs))
                hits.append(rs)
        return hits

    # ------------------------------------------------------------ agent side
    def _pick_job_for(self, worker_id: str, cur_url: str | None = None) -> dict[str, Any] | None:
        # Priority 1: foreground Kindle request
        j = self.job
        if j and j.current is not None:
            now = time.time()
            # Failover if assigned tab went silent > 25s (and not waiting on manual captcha)
            if j.allow_failover and j.worker_id and j.worker_id != worker_id and j.state != "captcha":
                if j.last_worker_activity > 0 and now - j.last_worker_activity > 25:
                    log.warning("foreground job failover jid=%s from=%s to=%s", j.id, j.worker_id, worker_id)
                    j.worker_id = None
            if j.worker_id is None or j.worker_id == worker_id:
                j.worker_id = worker_id
                j.last_worker_activity = now
                res: dict[str, Any] = {"idle": False, "job_id": j.id, "step": j.current, "state": j.state}
                if cur_url and not self._url_matches(cur_url, j.current.get("url")):
                    nav_ok, nav_wait = self._try_reserve_nav()
                    res["nav_ok"] = nav_ok
                    res["nav_wait"] = nav_wait
                    if nav_ok:
                        j.state = "running"
                return res
        # Priority 2: Mac-side batch work (parallel across multiple tabs!)
        leased = self._lease_batch_step(worker_id)
        if leased:
            if cur_url and self._norm_url(cur_url) != self._norm_url(leased["step"].get("url")):
                if self._batch_captcha:
                    leased["nav_ok"] = False
                    leased["nav_wait"] = 3
                else:
                    nav_ok, nav_wait = self._try_reserve_nav()
                    leased["nav_ok"] = nav_ok
                    leased["nav_wait"] = nav_wait
            return leased
        return None

    async def agent_job(
        self, wait_s: float = 0.0, worker_id: str | None = None, cur_url: str | None = None, mode: str = "simulate"
    ) -> dict[str, Any]:
        wid = self._touch_worker(worker_id)
        if mode == "replay":
            is_leader, leader_wid = self._check_replay_leader(wid)
            if not is_leader:
                return {"idle": True, "standby": True, "leader": leader_wid}
        elif self._replay_leader and self._replay_leader[0] == wid:
            # Worker switched away from replay mode -> release exclusive lock immediately
            self._replay_leader = None
        picked = self._pick_job_for(wid, cur_url=cur_url)
        if not picked and self._reading_target and cur_url and not self._batch_captcha:
            if self._norm_url(cur_url) != self._norm_url(self._reading_target["url"]):
                nav_ok, nav_wait = self._try_reserve_nav()
                if nav_ok:
                    return {"idle": True, "warm_url": self._reading_target["url"], "nav_ok": True}
                return {"idle": True, "warm_url": self._reading_target["url"], "nav_ok": False, "nav_wait": nav_wait}
        if not picked and wait_s > 0:
            self._polling += 1
            try:
                self._job_event.clear()
                picked = self._pick_job_for(wid, cur_url=cur_url)
                if not picked:
                    try:
                        await asyncio.wait_for(self._job_event.wait(), timeout=min(wait_s, 30.0))
                    except asyncio.TimeoutError:
                        pass
                    picked = self._pick_job_for(wid, cur_url=cur_url)
                    if not picked and self._reading_target and cur_url and not self._batch_captcha:
                        if self._norm_url(cur_url) != self._norm_url(self._reading_target["url"]):
                            nav_ok, nav_wait = self._try_reserve_nav()
                            return {"idle": True, "warm_url": self._reading_target["url"], "nav_ok": nav_ok, "nav_wait": nav_wait}
            finally:
                self._polling -= 1
                self._touch_worker(wid)
        return picked or {"idle": True}

    def agent_navigate(self, job_id: str, worker_id: str | None = None) -> dict[str, Any]:
        wid = self._touch_worker(worker_id)
        fg_match = bool(self.job and self.job.id == job_id)
        if fg_match and self.job and not self.job.allow_failover and self.job.worker_id and self.job.worker_id != wid:
            return {"ok": False, "wait": 2}
        valid = fg_match or (job_id in self._leases)
        if not valid:
            return {"ok": False, "wait": 2}
        if self._batch_captcha and job_id in self._leases:
            return {"ok": False, "wait": 3}
        now = time.time()
        if now < self._next_nav_at:
            return {"ok": False, "wait": round(self._next_nav_at - now, 1)}
        self._next_nav_at = now + self.s.min_nav_interval + random.uniform(0, 2)
        if self.job and self.job.id == job_id:
            self.job.state = "running"
            self.job.last_worker_activity = now
        if job_id in self._leases:
            self._leases[job_id]["last_hb"] = now
        return {"ok": True}

    def agent_status(self, job_id: str, state: str, worker_id: str | None = None, detail: str | None = None) -> None:
        wid = self._touch_worker(worker_id)
        now = time.time()
        if self.job and self.job.id == job_id:
            if not self.job.allow_failover and self.job.worker_id and self.job.worker_id != wid:
                return
            self.job.last_worker_activity = now
            if state == "captcha":
                self.job.state = "captcha"
                if not self.job.captcha_extended:
                    self.job.captcha_extended = True
                    self.job.deadline += self.s.captcha_grace
                    log.warning("foreground captcha pause jid=%s wid=%s", job_id, wid)
        if job_id in self._leases:
            self._leases[job_id]["last_hb"] = now
            if state == "captcha":
                self._batch_captcha = True
                log.warning("batch captcha pause jid=%s wid=%s", job_id, wid)
        if detail:
            log.info("agent status jid=%s wid=%s state=%s detail=%s", job_id, wid, state, detail)

    def _save_font_bytes(self, raw: bytes, fmt: str) -> str:
        ext = fmt.lower() if fmt.lower() in ("woff2", "woff", "ttf", "otf") else "woff2"
        sha = hashlib.sha256(raw).hexdigest()[:16]
        fname = f"{sha}.{ext}"
        if self.s.cache_dir:
            fdir = self.s.cache_dir / "fonts"
            fdir.mkdir(parents=True, exist_ok=True)
            fpath = fdir / fname
            if not fpath.is_file() or fpath.stat().st_size != len(raw):
                fpath.write_bytes(raw)
        return fname

    def _process_chapter_payload(
        self,
        book_id: str,
        chapter_id: str,
        p: dict[str, Any],
        decode_mode: str | None = None,
        ocr_fn: glyph_decoder.OcrCallable | None = None,
    ) -> tuple[dict[str, Any], int, int]:
        ch = parsers.parse_chapter(p["html"])
        fa = p.get("font_assets")
        fonts_meta: list[dict[str, Any]] = []
        font_sources_meta: list[dict[str, Any]] = []
        font_inputs: list[dict[str, Any]] = []
        font_page_families: list[str] = []
        used_composite_font = False
        if isinstance(fa, dict) and fa.get("fonts"):
            font_page_families = [str(x) for x in (fa.get("families") or []) if str(x)]
            for f in fa.get("fonts") or []:
                b64 = f.get("b64") or ""
                fam = str(f.get("family") or "").strip()
                fmt = str(f.get("format") or "woff2").lower()
                if not b64 or not fam or fmt not in ("woff2", "woff", "ttf", "otf"):
                    continue
                try:
                    raw = base64.b64decode(b64)
                except Exception:  # noqa: BLE001
                    continue
                if len(raw) < 256:
                    continue
                fname = self._save_font_bytes(raw, fmt)
                source_meta = {
                    "family": fam,
                    "file": fname,
                    "format": fmt,
                    "unicode_range": str(f.get("unicode_range") or ""),
                }
                font_sources_meta.append(source_meta)
                fonts_meta.append(source_meta)
                font_inputs.append({
                    "family": fam,
                    "raw": raw,
                    "format": fmt,
                    "unicode_range": source_meta["unicode_range"],
                })
            # Prefer browser-laid-out visible/ordered paragraphs (resolves CSS flex order, ::before/::after, font-size:0)
            fa_paras = fa.get("paragraphs")
            if fonts_meta and isinstance(fa_paras, list) and len(fa_paras) > 0:
                cleaned_paras: list[dict[str, Any]] = []
                for idx_i, fp in enumerate(fa_paras, start=1):
                    if not isinstance(fp, dict):
                        continue
                    txt = str(fp.get("text") or "").strip()
                    if not txt:
                        continue
                    try:
                        p_idx = int(fp.get("index")) if fp.get("index") is not None else idx_i
                    except (TypeError, ValueError):
                        p_idx = idx_i
                    try:
                        p_cnt = int(fp.get("review_count") or 0)
                    except (TypeError, ValueError):
                        p_cnt = 0
                    clean_runs: list[dict[str, Any]] = []
                    for run in fp.get("runs") or []:
                        if not isinstance(run, dict):
                            continue
                        run_text = str(run.get("text") or "")
                        if not run_text:
                            continue
                        clean_runs.append({
                            "text": run_text,
                            "families": [
                                str(x) for x in (run.get("families") or [])
                                if str(x)
                            ],
                            "flip_x": run.get("flip_x") is True,
                        })
                    cleaned_paras.append({
                        "index": p_idx,
                        "text": txt,
                        "visible_text": str(fp.get("visible_text") or "").strip(),
                        "review_count": p_cnt,
                        "runs": clean_runs,
                    })
                if cleaned_paras:
                    ch["paragraphs"] = cleaned_paras
            if fonts_meta:
                log.info("chapter_font_sources ch=%s/%s fonts=%s paras=%d",
                         book_id, chapter_id,
                         [(x["family"], x["file"], x["unicode_range"]) for x in fonts_meta],
                         len(ch["paragraphs"]))
        if ch["locked"] and len(ch["paragraphs"]) < 10:
            raise Locked("该章节未订阅")
        if not ch["paragraphs"]:
            raise Upstream("未解析到正文")
        effective_mode = normalize_decode_mode(decode_mode or self.decode_mode, "auto")
        used_ocr_decode = False
        ocr_stats: dict[str, Any] | None = None
        if font_inputs and effective_mode in ("auto", "ocr"):
            try:
                decoded = glyph_decoder.decode_chapter_ocr(
                    font_inputs,
                    ch["paragraphs"],
                    page_families=font_page_families,
                    glyph_store=self.glyph_store,
                    ocr_backend=self.s.ocr_backend,
                    min_confidence=self.s.ocr_min_confidence,
                    ocr_fn=ocr_fn,
                )
                low_ratio = float(decoded.stats.get("low_conf_ratio", 0.0))
                failed_cnt = int(decoded.stats.get("failed", 0))
                accept_ocr = (
                    effective_mode == "ocr"
                    or (failed_cnt == 0 and low_ratio <= self.s.ocr_max_low_conf_ratio)
                )
                if accept_ocr:
                    ch["paragraphs"] = decoded.paragraphs
                    fonts_meta = []
                    used_ocr_decode = True
                    ocr_stats = decoded.stats
                    log.info(
                        "chapter_ocr_decoded ch=%s/%s mode=%s stats=%s",
                        book_id,
                        chapter_id,
                        effective_mode,
                        decoded.stats,
                    )
                else:
                    log.warning(
                        "chapter_ocr_fallback_composite ch=%s/%s low_ratio=%.3f failed=%d",
                        book_id,
                        chapter_id,
                        low_ratio,
                        failed_cnt,
                    )
            except Exception as e:  # noqa: BLE001
                log.warning(
                    "chapter_ocr_failed ch=%s/%s mode=%s err=%s",
                    book_id,
                    chapter_id,
                    effective_mode,
                    e,
                )
        if font_inputs and not used_ocr_decode:
            try:
                composite = font_compositor.compose_chapter_font(
                    font_inputs,
                    ch["paragraphs"],
                    page_families=font_page_families,
                )
                composite_file = self._save_font_bytes(composite.data, "ttf")
                fonts_meta = [{
                    "family": composite.family,
                    "file": composite_file,
                    "format": "ttf",
                    "composite": True,
                }]
                ch["paragraphs"] = composite.paragraphs
                used_composite_font = True
                log.info(
                    "chapter_font_composite ch=%s/%s family=%s file=%s stats=%s",
                    book_id,
                    chapter_id,
                    composite.family,
                    composite_file,
                    composite.stats,
                )
            except Exception as e:  # noqa: BLE001
                log.warning(
                    "chapter_font_composite_failed ch=%s/%s err=%s",
                    book_id,
                    chapter_id,
                    e,
                )
        for para in ch["paragraphs"]:
            para.pop("runs", None)
            para.pop("visible_text", None)
        summary = p.get("reviewsummary")
        smap = parsers.parse_review_summary(summary) if summary else {}
        for para in ch["paragraphs"]:
            info = smap.get(para["index"])
            if info:
                para["review_count"] = info["count"]
                para["is_hot"] = info["is_hot"]
            else:
                para["is_hot"] = False
            if fonts_meta and not used_composite_font:
                para["html"] = parsers.wrap_paragraph_with_font_spans(para["text"], fonts_meta)
        chap_info = smap.get(-1, {})
        total = ((summary or {}).get("data") or {}).get("total") or sum(v["count"] for v in smap.values())
        ch_record: dict[str, Any] = {
            "book_id": book_id, "chapter_id": chapter_id, "title": ch["title"],
            "prev_chapter_id": ch["prev_chapter_id"], "next_chapter_id": ch["next_chapter_id"],
            "paragraphs": ch["paragraphs"], "total_reviews": int(total or 0),
            "chap_is_hot": bool(chap_info.get("is_hot")),
        }
        if used_ocr_decode:
            ch_record["encrypted"] = False
            ch_record["decoded_from_encrypted"] = True
            ch_record["font_mode"] = "ocr-v1"
            if ocr_stats:
                ch_record["decode_stats"] = ocr_stats
            if font_sources_meta:
                ch_record["font_sources"] = font_sources_meta
        elif fonts_meta:
            ch_record["encrypted"] = True
            ch_record["fonts"] = fonts_meta
            ch_record["font_mode"] = "composite-v4" if used_composite_font else "legacy-range"
            if used_composite_font and font_sources_meta:
                ch_record["font_sources"] = font_sources_meta
        ch_obj = self._store(("ch", book_id, chapter_id), ch_record)
        # Also store any bundled comments returned by the tab!
        raw_cmts = p.get("comments") or {}
        cmt_saved = 0
        for seg_str, lists in raw_cmts.items():
            try:
                seg = int(seg_str)
                if lists:
                    parsed = parsers.parse_review_list(lists[0], seg, 1)
                    self._store(("cm", book_id, chapter_id, seg, 1), parsed)
                    self._cached_cm_keys.add((str(book_id), str(chapter_id), seg))
                    cmt_saved += 1
            except Exception:  # noqa: BLE001
                continue
        raw_replies = p.get("replies") or {}
        for rid_str, rjson in raw_replies.items():
            try:
                if rid_str and rjson:
                    parsed_r = parsers.parse_reply_list(rjson, str(rid_str), 1)
                    self._store(("rp", book_id, chapter_id, str(rid_str), 1), parsed_r)
                    self._cached_rp_keys.add((str(book_id), str(chapter_id), str(rid_str)))
            except Exception:  # noqa: BLE001
                continue
        cmt_expected = int(p.get("comments_expected") or cmt_saved)
        return ch_obj, cmt_saved, cmt_expected

    def agent_result(self, job_id: str, ok: bool, payload: dict | None, error: str | None, worker_id: str | None = None) -> None:
        wid = self._touch_worker(worker_id)
        # 1) Check batch lease first
        if job_id in self._leases:
            lease = self._leases.pop(job_id)
            self._batch_captcha = False
            t = lease["task"]
            ch_item = lease["ch_item"]
            dur = round(time.time() - lease["started"], 2)
            if not ok:
                ch_item["state"] = "failed"
                ch_item["err"] = error or "页面抓取失败"
                t["last_error"] = f"{ch_item['title']}: {ch_item['err']}"
                log.warning("batch fail jid=%s wid=%s dur=%.2fs ch=%s err=%s", job_id, wid, dur, ch_item.get("title"), ch_item["err"])
            else:
                try:
                    _, cmt_done, cmt_total = self._process_chapter_payload(str(t["book_id"]), str(ch_item["id"]), payload or {})
                    ch_item["state"] = "done"
                    ch_item["err"] = None
                    ch_item["cmt_done"] = cmt_done
                    ch_item["cmt_total"] = cmt_total
                    log.info("batch done jid=%s wid=%s dur=%.2fs ch=%s cmt=%d/%d", job_id, wid, dur, ch_item.get("title"), cmt_done, cmt_total)
                except Exception as e:  # noqa: BLE001
                    ch_item["state"] = "failed"
                    ch_item["err"] = getattr(e, "message", str(e))
                    t["last_error"] = f"{ch_item['title']}: {ch_item['err']}"
                    log.warning("batch parse fail jid=%s wid=%s ch=%s err=%s", job_id, wid, ch_item.get("title"), ch_item["err"])
            self._recompute_task(t)
            self._save_batch_state()
            self._job_event.set()
            return

        # 2) Foreground job
        j = self.job
        if not j or j.id != job_id or j.future.done():
            return
        if not j.allow_failover and j.worker_id and j.worker_id != wid:
            log.warning("ignore foreign worker result jid=%s kind=%s owner=%s got=%s", job_id, j.kind, j.worker_id, wid)
            return
        j.last_worker_activity = time.time()
        if not ok:
            log.warning("fg fail jid=%s kind=%s wid=%s err=%s", job_id, j.kind, wid, error)
            j.future.set_exception(Upstream(error or "页面解析失败"))
            return
        j.results.append(payload or {})
        try:
            nxt = j.next_step(j.results)
        except Exception as e:  # noqa: BLE001
            j.future.set_exception(e)
            return
        if nxt is None:
            j.future.set_result(j.results)
        else:
            j.current = nxt
            j.state = "running"
            self._job_event.set()

    # ------------------------------------------------------------ batch API (Kindle -> Mac)
    def batch_list(self) -> dict[str, Any]:
        self._expire_stale_leases()
        return {
            "paused": self._batch_paused,
            "captcha": self._batch_captcha,
            "workers_online": self.workers_online,
            "tasks": [
                {k: v for k, v in t.items() if k != "chapters"}
                | {"cached_chapter_ids": [str(c["id"]) for c in t.get("chapters") or [] if c.get("state") == "done"]}
                for t in self._batch_tasks
            ],
        }

    def batch_create(self, book_id: str, book_title: str, label: str, chapters: list[dict[str, Any]],
                     comment_mode: str = "hot_or_count", comment_min_count: int = 10) -> dict[str, Any]:
        self._check_id(book_id)
        if comment_mode not in ("none", "hot", "count", "hot_or_count", "all"):
            raise BadRequest("invalid comment_mode")
        items = []
        for ch in chapters:
            cid = str(ch.get("id") or ch.get("chapter_id") or "")
            if not re.fullmatch(r"\d{1,20}", cid):
                continue
            items.append({
                "id": cid, "title": str(ch.get("title") or f"章节 {cid}"),
                "state": "pending", "cmt_done": 0, "cmt_total": 0, "err": None,
            })
        if not items:
            raise BadRequest("no valid chapters")
        task = {
            "id": "bt_" + uuid.uuid4().hex[:10],
            "book_id": str(book_id),
            "book_title": book_title or f"书号 {book_id}",
            "label": label or f"批量 {len(items)} 章",
            "comment_mode": comment_mode,
            "comment_min_count": int(comment_min_count),
            "state": "paused" if self._batch_paused else "queued",
            "chapters": items,
            "ch_done": 0, "ch_failed": 0, "ch_total": len(items),
            "cmt_done": 0, "cmt_total": 0,
            "active_chapters": [],
            "last_error": None,
            "updated_at": int(time.time()),
        }
        self._batch_tasks.insert(0, task)
        self._save_batch_state()
        self._job_event.set()
        return {k: v for k, v in task.items() if k != "chapters"}

    def _find_batch(self, task_id: str) -> tuple[dict[str, Any], int]:
        for idx, t in enumerate(self._batch_tasks):
            if t["id"] == task_id:
                return t, idx
        raise NotFound("task not found")

    def batch_pause(self, task_id: str) -> None:
        t, _ = self._find_batch(task_id)
        t["state"] = "paused"
        for jid, lease in list(self._leases.items()):
            if lease["task"] is t:
                lease["ch_item"]["state"] = "pending"
                self._leases.pop(jid, None)
        self._save_batch_state()

    def batch_resume(self, task_id: str) -> None:
        t, _ = self._find_batch(task_id)
        self._batch_paused = False
        self._batch_captcha = False
        if t["state"] == "paused":
            t["state"] = "queued"
        self._save_batch_state()
        self._job_event.set()

    def batch_retry(self, task_id: str) -> int:
        t, _ = self._find_batch(task_id)
        cnt = 0
        for ch in t.get("chapters") or []:
            if ch.get("state") == "failed":
                ch["state"] = "pending"
                ch["err"] = None
                cnt += 1
        if cnt > 0 or t["state"] in ("failed", "partial"):
            self._batch_paused = False
            self._batch_captcha = False
            t["last_error"] = None
            t["state"] = "queued"
            self._recompute_task(t)
            self._save_batch_state()
            self._job_event.set()
        return cnt

    def batch_delete(self, task_id: str) -> None:
        t, idx = self._find_batch(task_id)
        for jid, lease in list(self._leases.items()):
            if lease["task"] is t:
                self._leases.pop(jid, None)
        self._batch_tasks.pop(idx)
        self._save_batch_state()

    def batch_pause_all(self) -> None:
        self._batch_paused = True
        for lease in self._leases.values():
            lease["ch_item"]["state"] = "pending"
        self._leases.clear()
        for t in self._batch_tasks:
            if t["state"] in ("queued", "running"):
                t["state"] = "paused"
        self._save_batch_state()

    def batch_resume_all(self) -> None:
        self._batch_paused = False
        self._batch_captcha = False
        for t in self._batch_tasks:
            if t["state"] == "paused":
                t["state"] = "queued"
        self._save_batch_state()
        self._job_event.set()

    def batch_retry_all(self) -> int:
        total = 0
        for t in self._batch_tasks:
            for ch in t.get("chapters") or []:
                if ch.get("state") == "failed":
                    ch["state"] = "pending"
                    ch["err"] = None
                    total += 1
            if t["state"] in ("failed", "partial"):
                t["last_error"] = None
                t["state"] = "queued"
                self._recompute_task(t)
        if total > 0:
            self._batch_paused = False
            self._batch_captcha = False
            self._save_batch_state()
            self._job_event.set()
        return total

    def batch_clear_finished(self) -> None:
        self._batch_tasks = [t for t in self._batch_tasks if t["state"] != "done"]
        self._save_batch_state()

    def batch_pull(self, book_id: str, chapter_ids: list[str], decode_mode: str | None = None) -> dict[str, Any]:
        """Bulk-return cached chapters and all their cached comments from Mac disk in ONE response."""
        self._check_id(book_id)
        desired = normalize_decode_mode(decode_mode or self.decode_mode, "auto")
        chapters: list[dict[str, Any]] = []
        comments: dict[str, dict[str, Any]] = {}
        for cid in chapter_ids[:20]:
            cid = str(cid)
            if not re.fullmatch(r"\d{1,20}", cid):
                continue
            ch = self._cached(("ch", book_id, cid), 86400 * 30)
            if not ch or not self._chapter_cache_valid(ch, desired_mode=desired):
                continue
            chapters.append(ch)
            # Collect all cached comments for this chapter from disk/mem
            ch_cmts: dict[str, Any] = {}
            segs = [-1] + [int(p["index"]) for p in ch.get("paragraphs") or [] if int(p.get("review_count") or 0) > 0]
            for seg in segs:
                cm = self._cached(("cm", book_id, cid, seg, 1), 86400 * 30)
                if cm:
                    ch_cmts[str(seg)] = cm
            if ch_cmts:
                comments[cid] = ch_cmts
        return {"book_id": book_id, "chapters": chapters, "comments": comments}

    # ------------------------------------------------------------ foreground Kindle requests
    async def run(
        self,
        kind: str,
        first: Step,
        next_step: NextStep,
        *,
        allow_failover: bool = True,
        timeout: float | None = None,
    ) -> list[dict[str, Any]]:
        if not self.agent_online:
            raise AgentOffline("浏览器脚本未连接:请在 Mac 浏览器里打开起点网页并启用油猴脚本")
        async with self._lock:
            job = Job(kind, first, next_step, allow_failover=allow_failover)
            job.current = first
            job.deadline = time.time() + (timeout if timeout is not None else self.s.job_timeout)
            self.job = job
            self._job_event.set()
            try:
                while True:
                    remaining = job.deadline - time.time()
                    if remaining <= 0:
                        raise Upstream("等待浏览器响应超时(若出现验证码请在浏览器中手动完成)")
                    try:
                        return await asyncio.wait_for(asyncio.shield(job.future), timeout=min(remaining, 1.0))
                    except asyncio.TimeoutError:
                        continue
            finally:
                self.job = None

    async def shelf(self, refresh: bool = False) -> list[dict[str, Any]]:
        if (hit := self._cached(("shelf",), 300, refresh)) is not None:
            return hit
        res = await self.run("shelf", {"kind": "shelf", "url": "https://my.qidian.com/bookcase/"}, lambda r: None)
        p = res[0]
        books = parsers.parse_shelf(p["booklist"]) if p.get("booklist") else []
        books = books or parsers.parse_shelf_html(p.get("html") or "<html></html>")
        return self._store(("shelf",), books)

    async def toc(self, book_id: str, refresh: bool = False) -> dict[str, Any]:
        self._check_id(book_id)
        if (hit := self._cached(("toc", book_id), 1800, refresh)) is not None:
            return hit

        def nxt(results):
            if len(results) == 1:
                toc = parsers.parse_toc(results[0]["html"])
                if not toc["volumes"]:
                    raise NotFound("未解析到目录")
                if self.s.check_subscribe and any(v["is_vip"] for v in toc["volumes"]):
                    return {"kind": "subscribe", "url": f"https://book.qidian.com/subscribe/{book_id}"}
            return None

        res = await self.run("toc", {"kind": "toc", "url": f"https://www.qidian.com/book/{book_id}/"}, nxt)
        toc = parsers.parse_toc(res[0]["html"])
        if len(res) > 1:
            toc = parsers.merge_subscriptions(toc, parsers.parse_subscribed_ids(res[1]["html"]))
        elif not self.s.check_subscribe:
            for v in toc["volumes"]:
                for ch in v["chapters"]:
                    ch["subscribed"] = True
        toc["book_id"] = book_id
        return self._store(("toc", book_id), toc)

    async def chapter(
        self,
        book_id: str,
        chapter_id: str,
        refresh: bool = False,
        decode_mode: str | None = None,
    ) -> dict[str, Any]:
        self._check_id(book_id, chapter_id)
        desired = normalize_decode_mode(decode_mode or self.decode_mode, "auto")
        hit = self._cached(("ch", book_id, chapter_id), 86400 * 7, refresh)
        if hit is not None and self._chapter_cache_valid(hit, desired_mode=desired):
            return hit
        if hit is not None:
            log.info("chapter_font_cache_stale book=%s chapter=%s want_mode=%s have=%s",
                     book_id, chapter_id, desired, hit.get("font_mode"))
        step = {"kind": "chapter", "url": f"https://www.qidian.com/chapter/{book_id}/{chapter_id}/"}
        res = await self.run("chapter", step, lambda r: None)
        ch_obj, _, _ = self._process_chapter_payload(book_id, chapter_id, res[0], decode_mode=desired)
        return ch_obj

    async def comments(self, book_id: str, chapter_id: str, segment: int, page_no: int, refresh: bool = False) -> dict[str, Any]:
        self._check_id(book_id, chapter_id)
        if page_no < 1:
            raise BadRequest("page must be >= 1")
        key = ("cm", book_id, chapter_id, segment, page_no)
        if (hit := self._cached(key, 86400 * 7, refresh)) is not None:
            return hit
        step = {"kind": "comments", "url": f"https://www.qidian.com/chapter/{book_id}/{chapter_id}/",
                "segment": segment, "page": page_no}
        res = await self.run("comments", step, lambda r: None)
        raw_one = res[0].get("reviewlist")
        if raw_one is not None:
            parsed = parsers.parse_review_list(raw_one, segment, page_no)
            if page_no == 1:
                self._cached_cm_keys.add((str(book_id), str(chapter_id), int(segment)))
            return self._store(key, parsed)
        lists = res[0].get("reviewlists") or []
        if len(lists) < page_no:
            return {"segment": segment, "page": page_no, "total": 0, "has_more": False, "comments": []}
        parsed = parsers.parse_review_list(lists[page_no - 1], segment, page_no)
        if page_no == 1:
            self._cached_cm_keys.add((str(book_id), str(chapter_id), int(segment)))
        return self._store(key, parsed)

    async def replies(
        self, book_id: str, chapter_id: str, root_id: str, segment: int, page_no: int, refresh: bool = False
    ) -> dict[str, Any]:
        self._check_id(book_id, chapter_id, root_id)
        if page_no < 1:
            raise BadRequest("page must be >= 1")
        key = ("rp", book_id, chapter_id, str(root_id), page_no)
        if (hit := self._cached(key, 86400 * 7, refresh)) is not None:
            return hit
        step = {
            "kind": "replies",
            "url": f"https://www.qidian.com/chapter/{book_id}/{chapter_id}/",
            "segment": segment,
            "root_id": str(root_id),
            "page": page_no,
        }
        res = await self.run("replies", step, lambda r: None)
        raw = res[0].get("replylist")
        if not raw:
            return {"root_id": str(root_id), "page": page_no, "total": 0, "has_more": False, "comments": []}
        parsed = parsers.parse_reply_list(raw, str(root_id), page_no)
        if page_no == 1:
            self._cached_rp_keys.add((str(book_id), str(chapter_id), str(root_id)))
        return self._store(key, parsed)


    # ------------------------------------------------------------ bookstore & bookshelf add
    @staticmethod
    def store_channels() -> list[dict[str, str]]:
        return [{"id": c["id"], "label": c["label"], "title": c["title"]} for c in parsers.STORE_CHANNELS]

    def _remember_cover(self, book_id: str, cover_url: str | None) -> None:
        norm = parsers.normalize_cover_url(cover_url)
        if norm and norm != parsers.default_cover_url(book_id):
            self._cover_urls[str(book_id)] = norm
            if len(self._cover_urls) > 2000:
                self._cover_urls.pop(next(iter(self._cover_urls)), None)

    def cover_url_candidates(self, book_id: str) -> list[str]:
        bid = str(book_id)
        candidates: list[str] = []
        remembered = self._cover_urls.get(bid)
        if remembered:
            candidates.append(remembered)
        for size in ("180", "300", "150"):
            u = f"https://bookcover.yuewen.com/qdbimg/349573/{bid}/{size}"
            if u not in candidates:
                candidates.append(u)
        return candidates

    def _cached_shelf_ids(self) -> set[str]:
        shelf = self._cached(("shelf",), 86400 * 30, False)
        if not isinstance(shelf, list):
            return set()
        return {str(b["book_id"]) for b in shelf if isinstance(b, dict) and b.get("book_id")}

    def _annotate_in_shelf(self, data: dict[str, Any]) -> dict[str, Any]:
        shelf_ids = self._cached_shelf_ids()
        if not shelf_ids or not isinstance(data.get("books"), list):
            return data
        books = []
        changed = False
        for b in data["books"]:
            if isinstance(b, dict) and str(b.get("book_id")) in shelf_ids and not b.get("in_shelf"):
                books.append({**b, "in_shelf": True})
                changed = True
            else:
                books.append(b)
        return {**data, "books": books} if changed else data

    def _mark_book_in_shelf_caches(self, book_id: str) -> None:
        bid = str(book_id)
        det = self._cached(("detail", bid), 86400, False)
        if isinstance(det, dict) and not det.get("in_shelf"):
            self._store(("detail", bid), {**det, "in_shelf": True})
        for key in list(self._cache.keys()):
            if not key or key[0] not in ("store", "search"):
                continue
            ts, val = self._cache[key]
            if not isinstance(val, dict) or not isinstance(val.get("books"), list):
                continue
            changed = False
            new_books = []
            for b in val["books"]:
                if isinstance(b, dict) and str(b.get("book_id")) == bid and not b.get("in_shelf"):
                    new_books.append({**b, "in_shelf": True})
                    changed = True
                else:
                    new_books.append(b)
            if changed:
                updated = {**val, "books": new_books}
                self._cache[key] = (ts, updated)
                p = self._cache_path(key)
                if p:
                    try:
                        p.parent.mkdir(parents=True, exist_ok=True)
                        p.write_text(json.dumps({"ts": ts, "val": updated}, ensure_ascii=False), encoding="utf-8")
                    except Exception:  # noqa: BLE001
                        pass

    async def store(
        self,
        channel: str = "hotsales",
        page: int = 1,
        query: str = "",
        refresh: bool = False,
    ) -> dict[str, Any]:
        if page < 1 or page > 20:
            raise BadRequest("page must be between 1 and 20")
        kw = re.sub(r"\s+", " ", str(query or "")).strip()
        if len(kw) > 60:
            raise BadRequest("search query too long")
        if kw:
            ch_id = "search"
            ch_title = f"搜索：{kw}"
            encoded = quote(kw, safe="")
            url = f"https://www.qidian.com/so/{encoded}.html" + (f"?page={page}" if page > 1 else "")
            key_hash = hashlib.sha256(kw.lower().encode("utf-8")).hexdigest()[:16]
            cache_key: tuple = ("search", key_hash, page)
            ttl = 600.0
            is_rank = False
        else:
            ch_id = (channel or "hotsales").strip().lower()
            meta = parsers.STORE_CHANNEL_MAP.get(ch_id)
            if not meta:
                raise BadRequest(f"invalid store channel: {ch_id}")
            ch_title = meta["title"]
            base_path = meta["path"]
            if ch_id == "home":
                page = 1
                url = "https://www.qidian.com/"
            else:
                url = f"https://www.qidian.com{base_path}" + (f"page{page}/" if page > 1 else "")
            cache_key = ("store", ch_id, page)
            ttl = 1800.0
            is_rank = ch_id in ("hotsales", "yuepiao", "readindex", "recom")

        if (hit := self._cached(cache_key, ttl, refresh)) is not None:
            return self._annotate_in_shelf(hit)

        step = {"kind": "store", "url": url, "channel": ch_id, "page": page, "query": kw}
        res = await self.run("store", step, lambda r: None)
        p = res[0]
        parsed = parsers.parse_store_page(p.get("html") or "", channel=ch_id, page=page)
        dom_books = p.get("extracted") if isinstance(p.get("extracted"), list) else []
        books = parsers.merge_store_books(parsed["books"], dom_books, is_rank=is_rank, page=page, limit=60)
        for b in books:
            self._remember_cover(b["book_id"], b.get("cover_url"))
        total_pages = max(int(parsed.get("total_pages") or page), int(p.get("total_pages") or page))
        has_more = bool(parsed.get("has_more") or p.get("has_more") or total_pages > page)
        if ch_id == "home":
            total_pages, has_more = 1, False
        result = {
            "channel": ch_id,
            "title": ch_title,
            "query": kw,
            "page": page,
            "total_pages": total_pages,
            "has_more": has_more,
            "books": books,
            "updated_at": int(time.time()),
        }
        self._store(cache_key, result)
        return self._annotate_in_shelf(result)

    async def book_detail(self, book_id: str, refresh: bool = False) -> dict[str, Any]:
        self._check_id(book_id)
        bid = str(book_id)
        if (hit := self._cached(("detail", bid), 1800, refresh)) is not None:
            if bid in self._cached_shelf_ids() and not hit.get("in_shelf"):
                return {**hit, "in_shelf": True}
            return hit
        step = {"kind": "book_detail", "url": f"https://www.qidian.com/book/{bid}/", "book_id": bid}
        res = await self.run("book_detail", step, lambda r: None)
        p = res[0]
        doc_html = p.get("html") or ""
        parsed = parsers.parse_book_detail(doc_html, bid)
        detail = parsers.merge_book_detail(parsed, p.get("detail"))
        if not detail.get("title"):
            raise NotFound("未解析到书籍详情")
        if doc_html.strip():
            try:
                toc = parsers.parse_toc(doc_html)
                if toc.get("volumes"):
                    if not self.s.check_subscribe:
                        for v in toc["volumes"]:
                            for ch in v["chapters"]:
                                ch["subscribed"] = True
                    toc["book_id"] = bid
                    self._store(("toc", bid), toc)
                    detail["volume_count"] = len(toc["volumes"])
                    detail["chapter_count"] = sum(len(v["chapters"]) for v in toc["volumes"])
                    if not detail.get("first_chapter_id") and toc["volumes"][0]["chapters"]:
                        detail["first_chapter_id"] = toc["volumes"][0]["chapters"][0]["chapter_id"]
            except Exception:  # noqa: BLE001
                pass
        if bid in self._cached_shelf_ids():
            detail["in_shelf"] = True
        self._remember_cover(bid, detail.get("cover_url"))
        detail["updated_at"] = int(time.time())
        return self._store(("detail", bid), detail)

    async def add_to_shelf(self, book_id: str) -> dict[str, Any]:
        self._check_id(book_id)
        bid = str(book_id)
        step = {"kind": "add_to_shelf", "url": f"https://www.qidian.com/book/{bid}/", "book_id": bid}
        res = await self.run("add_to_shelf", step, lambda r: None)
        p = res[0]
        if p.get("not_logged_in"):
            raise NotLoggedIn("起点未登录，请在浏览器中登录后再加入书架")
        if p.get("ok") is False:
            raise Upstream(str(p.get("message") or "加入书架失败"))
        already = bool(p.get("already_in_shelf"))
        self._invalidate_cache(("shelf",))
        self._mark_book_in_shelf_caches(bid)
        return {
            "ok": True,
            "book_id": bid,
            "in_shelf": True,
            "already_in_shelf": already,
            "message": str(p.get("message") or ("本书已在书架中" if already else "已加入书架")),
        }


    # ------------------------------------------------------------ guarded VIP single-chapter subscribe
    _IDEM_RE = re.compile(r"^[A-Za-z0-9_.:-]{8,80}$")
    _UNRESOLVED_SUB_STATES = ("DISPATCHED", "UNKNOWN", "NEEDS_BROWSER_ACTION")

    def _subscribe_ledger_file(self) -> Path | None:
        return (self.s.cache_dir / "subscribe_ledger.json") if self.s.cache_dir else None

    @staticmethod
    def _today_key(ts: float | None = None) -> str:
        return time.strftime("%Y-%m-%d", time.localtime(ts if ts is not None else time.time()))

    def _load_subscribe_ledger(self) -> None:
        p = self._subscribe_ledger_file()
        if not p or not p.is_file():
            return
        try:
            raw = json.loads(p.read_text(encoding="utf-8"))
        except Exception as e:  # noqa: BLE001
            log.warning("subscribe ledger load failed: %s", e)
            return
        if not isinstance(raw, list):
            return
        dirty = False
        now = time.time()
        items: list[dict[str, Any]] = []
        for entry in raw:
            if not isinstance(entry, dict) or not entry.get("tx_id"):
                continue
            if entry.get("status") == "DISPATCHED":
                entry["status"] = "UNKNOWN"
                entry["reason"] = "bridge_restarted_while_dispatched"
                entry["message"] = "中转服务在订阅等待期间重启，无法确认扣费结果，请先核对订阅状态"
                entry["updated_at"] = now
                dirty = True
            items.append(entry)
        self._subscribe_ledger = items
        if dirty:
            self._save_subscribe_ledger()

    def _save_subscribe_ledger(self) -> None:
        # Keep unresolved entries plus most recent 200 terminal records.
        unresolved = [x for x in self._subscribe_ledger if x.get("status") in self._UNRESOLVED_SUB_STATES]
        terminal = [x for x in self._subscribe_ledger if x.get("status") not in self._UNRESOLVED_SUB_STATES][-200:]
        merged = sorted(unresolved + terminal, key=lambda x: float(x.get("created_at") or 0))
        self._subscribe_ledger = merged
        p = self._subscribe_ledger_file()
        if not p:
            return
        try:
            p.parent.mkdir(parents=True, exist_ok=True)
            tmp = p.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(merged, ensure_ascii=False, indent=2), encoding="utf-8")
            tmp.replace(p)
        except Exception as e:  # noqa: BLE001
            log.warning("subscribe ledger save failed: %s", e)

    def _prune_subscribe_quotes(self) -> None:
        now = time.time()
        expired = [k for k, v in self._subscribe_quotes.items() if float(v.get("expires_at") or 0) <= now]
        for k in expired:
            self._subscribe_quotes.pop(k, None)
        while len(self._subscribe_quotes) > 64:
            oldest = min(self._subscribe_quotes.items(), key=lambda kv: float(kv[1].get("created_at") or 0))[0]
            self._subscribe_quotes.pop(oldest, None)

    def _find_unresolved_sub_tx(self, book_id: str, chapter_id: str) -> dict[str, Any] | None:
        bid, cid = str(book_id), str(chapter_id)
        for tx in reversed(self._subscribe_ledger):
            if str(tx.get("book_id")) == bid and str(tx.get("chapter_id")) == cid:
                if tx.get("status") in self._UNRESOLVED_SUB_STATES:
                    return tx
        return None

    def _find_sub_tx_by_idem(self, key: str) -> dict[str, Any] | None:
        for tx in reversed(self._subscribe_ledger):
            if tx.get("idempotency_key") == key:
                return tx
        return None

    def _find_sub_tx_by_id(self, tx_id: str) -> dict[str, Any] | None:
        for tx in reversed(self._subscribe_ledger):
            if tx.get("tx_id") == tx_id:
                return tx
        return None

    def subscribe_status(self) -> dict[str, Any]:
        today = self._today_key()
        spent = sum(
            int(tx.get("charged_coins") or 0)
            for tx in self._subscribe_ledger
            if tx.get("day") == today and tx.get("status") == "CONFIRMED"
        )
        pending = sum(
            int(tx.get("expected_price") or 0)
            for tx in self._subscribe_ledger
            if tx.get("day") == today and tx.get("status") in self._UNRESOLVED_SUB_STATES
        )
        unresolved = sum(1 for tx in self._subscribe_ledger if tx.get("status") in self._UNRESOLVED_SUB_STATES)
        enabled = bool(self.s.enable_subscribe)
        has_token = bool(self.s.token)
        ready = enabled and has_token
        reason = None if ready else ("disabled" if not enabled else "token_required")
        return {
            "enabled": enabled,
            "token_configured": has_token,
            "ready": ready,
            "disabled_reason": reason,
            "max_coins": int(self.s.subscribe_max_coins),
            "daily_max_coins": int(self.s.subscribe_daily_max_coins),
            "daily_spent": spent,
            "daily_pending": pending,
            "daily_remaining": max(0, int(self.s.subscribe_daily_max_coins) - spent - pending),
            "quote_ttl": int(self.s.subscribe_quote_ttl),
            "unresolved_count": unresolved,
        }

    def _require_subscribe_ready(self) -> None:
        if not self.s.enable_subscribe:
            raise Forbidden(
                "VIP 订阅功能未启用：请在启动中转服务时设置 QD_ENABLE_SUBSCRIBE=1 并配置 QD_TOKEN",
                code="subscribe_disabled",
            )
        if not self.s.token:
            raise Forbidden(
                "安全限制：启用 VIP 订阅前必须配置 QD_TOKEN，防止局域网未授权扣费",
                code="subscribe_token_required",
            )

    def _mark_chapter_subscribed_in_cache(self, book_id: str, chapter_id: str) -> None:
        bid, cid = str(book_id), str(chapter_id)
        self._invalidate_cache(("ch", bid, cid))
        toc = self._cached(("toc", bid), 86400 * 30)
        if isinstance(toc, dict) and isinstance(toc.get("volumes"), list):
            changed = False
            for vol in toc["volumes"]:
                for ch in vol.get("chapters") or []:
                    if str(ch.get("chapter_id")) == cid and not ch.get("subscribed"):
                        ch["subscribed"] = True
                        changed = True
            if changed:
                self._store(("toc", bid), toc)

    def _format_tx_response(self, tx: dict[str, Any], *, replayed: bool = False) -> dict[str, Any]:
        st_upper = str(tx.get("status") or "UNKNOWN").upper()
        already = bool(tx.get("already_subscribed"))
        st_lower = "already_subscribed" if (st_upper == "CONFIRMED" and already) else st_upper.lower()
        return {
            "ok": st_upper == "CONFIRMED",
            "tx_id": tx.get("tx_id"),
            "idempotency_key": tx.get("idempotency_key"),
            "book_id": tx.get("book_id"),
            "chapter_id": tx.get("chapter_id"),
            "chapter_title": tx.get("chapter_title") or "",
            "status": st_lower,
            "subscribed": st_upper == "CONFIRMED",
            "already_subscribed": already,
            "expected_price": tx.get("expected_price"),
            "charged_coins": int(tx.get("charged_coins") or 0),
            "currency": tx.get("currency") or "起点币",
            "reason": tx.get("reason") or "",
            "message": tx.get("message") or "",
            "aborted_before_click": bool(tx.get("aborted_before_click")),
            "reconciled": bool(tx.get("reconciled")),
            "replayed": replayed,
            "subscribe": self.subscribe_status(),
        }

    async def subscribe_quote(self, book_id: str, chapter_id: str) -> dict[str, Any]:
        self._require_subscribe_ready()
        self._check_id(book_id, chapter_id)
        bid, cid = str(book_id), str(chapter_id)
        self._prune_subscribe_quotes()

        prev = self._find_unresolved_sub_tx(bid, cid)
        if prev is not None:
            raise Conflict(
                "本章存在待核对的订阅记录，请先核对订阅状态后再重新获取报价",
                code="reconcile_required",
                details={
                    "tx_id": prev.get("tx_id"),
                    "tx_status": str(prev.get("status") or "").lower(),
                    "reason": prev.get("reason") or "",
                    "book_id": bid,
                    "chapter_id": cid,
                },
            )

        step = {
            "kind": "subscribe_quote",
            "url": f"https://book.qidian.com/subscribe/{bid}",
            "book_id": bid,
            "chapter_id": cid,
        }
        res = await self.run("subscribe_quote", step, lambda r: None)
        p = res[0]
        if p.get("not_logged_in"):
            raise NotLoggedIn("起点未登录，请在 Mac 浏览器登录后再订阅")
        parsed = parsers.parse_subscribe_quote(p.get("html") or "", bid, cid)
        q = parsers.merge_subscribe_quote(parsed, p.get("quote"))
        if q.get("login_required") and not q.get("found"):
            raise NotLoggedIn("起点未登录，请在 Mac 浏览器登录后再订阅")
        if not q.get("found"):
            raise NotFound("订阅页未找到该章节（可能为免费章节或页面结构已变更）")
        if q.get("already_subscribed"):
            self._mark_chapter_subscribed_in_cache(bid, cid)
            return {
                "status": "already_subscribed",
                "subscribed": True,
                "can_confirm": False,
                "book_id": bid,
                "chapter_id": cid,
                "chapter_title": q.get("chapter_title") or "",
                "quote_token": None,
                "expires_in": 0,
                "message": "该章节已订阅，可直接阅读",
            }

        sub_st = self.subscribe_status()
        price = q.get("price")
        balance = q.get("balance")
        currency = q.get("currency") or "起点币"
        block_code: str | None = None
        block_reason: str | None = None
        if q.get("price_conflict"):
            block_code = "price_conflict"
            block_reason = "页面与 DOM 读取到的章节价格不一致，已拒绝自动报价，请在浏览器确认"
        elif price is None or price <= 0:
            block_code = "price_unreadable"
            block_reason = "未能可靠读取本章价格，请在 Mac 浏览器手动订阅"
        elif price > sub_st["max_coins"]:
            block_code = "exceeds_max_coins"
            block_reason = f"本章价格 {price} {currency} 超过单章上限 {sub_st['max_coins']} {currency}"
        elif price > sub_st["daily_remaining"]:
            block_code = "exceeds_daily_cap"
            block_reason = (
                f"本章价格 {price} {currency} 超过今日剩余额度 {sub_st['daily_remaining']} {currency}"
                f"（日限 {sub_st['daily_max_coins']} {currency}）"
            )
        elif balance is not None and balance < price:
            block_code = "insufficient_balance"
            block_reason = f"账户余额不足（当前 {balance} {currency}，需 {price} {currency}），请先在起点充值"

        can_confirm = block_code is None
        quote_token: str | None = None
        expires_in = 0
        if can_confirm:
            now = time.time()
            ttl = float(self.s.subscribe_quote_ttl)
            quote_token = secrets.token_urlsafe(24)
            self._subscribe_quotes[quote_token] = {
                "book_id": bid,
                "chapter_id": cid,
                "chapter_title": q.get("chapter_title") or "",
                "price": int(price),
                "currency": currency,
                "balance": balance,
                "auto_subscribe_checked": q.get("auto_subscribe_checked"),
                "created_at": now,
                "expires_at": now + ttl,
            }
            expires_in = int(ttl)

        return {
            "status": "quoted" if can_confirm else "blocked",
            "subscribed": False,
            "can_confirm": can_confirm,
            "block_code": block_code,
            "block_reason": block_reason,
            "book_id": bid,
            "chapter_id": cid,
            "chapter_title": q.get("chapter_title") or "",
            "price": price,
            "original_price": q.get("original_price"),
            "currency": currency,
            "balance": balance,
            "gift_balance": q.get("gift_balance"),
            "auto_subscribe_checked": q.get("auto_subscribe_checked"),
            "quote_token": quote_token,
            "expires_in": expires_in,
            "max_coins": sub_st["max_coins"],
            "daily_max_coins": sub_st["daily_max_coins"],
            "daily_spent": sub_st["daily_spent"],
            "daily_pending": sub_st["daily_pending"],
            "daily_remaining": sub_st["daily_remaining"],
        }

    async def subscribe_confirm(
        self,
        book_id: str,
        chapter_id: str,
        quote_token: str,
        idempotency_key: str,
    ) -> dict[str, Any]:
        self._require_subscribe_ready()
        self._check_id(book_id, chapter_id)
        bid, cid = str(book_id), str(chapter_id)
        idem = str(idempotency_key or "").strip()
        if not self._IDEM_RE.fullmatch(idem):
            raise BadRequest("非法 idempotency_key（需 8–80 位字母/数字/_.:-）")

        existing = self._find_sub_tx_by_idem(idem)
        if existing is not None:
            if str(existing.get("book_id")) != bid or str(existing.get("chapter_id")) != cid:
                raise Conflict("idempotency_key 已被其他章节占用", code="idempotency_conflict")
            return self._format_tx_response(existing, replayed=True)

        prev = self._find_unresolved_sub_tx(bid, cid)
        if prev is not None:
            raise Conflict(
                "本章存在待核对的订阅记录，请先核对订阅状态，切勿重复扣费",
                code="reconcile_required",
                details={
                    "tx_id": prev.get("tx_id"),
                    "tx_status": str(prev.get("status") or "").lower(),
                    "reason": prev.get("reason") or "",
                    "book_id": bid,
                    "chapter_id": cid,
                },
            )

        if not self.agent_online:
            raise AgentOffline("浏览器脚本未连接:请在 Mac 浏览器里打开起点网页并启用油猴脚本")

        self._prune_subscribe_quotes()
        tok = str(quote_token or "").strip()
        q = self._subscribe_quotes.pop(tok, None)
        if (
            q is None
            or q.get("book_id") != bid
            or q.get("chapter_id") != cid
            or time.time() > float(q.get("expires_at") or 0)
        ):
            raise Conflict("报价已失效、不匹配或已使用，请重新获取报价", code="quote_expired")

        price = int(q["price"])
        currency = str(q.get("currency") or "起点币")
        sub_st = self.subscribe_status()
        if price > sub_st["max_coins"]:
            raise Conflict(
                f"本章价格 {price} {currency} 超过单章上限 {sub_st['max_coins']} {currency}",
                code="cap_exceeded",
            )
        if price > sub_st["daily_remaining"]:
            raise Conflict(
                f"本章价格 {price} {currency} 超过今日剩余额度 {sub_st['daily_remaining']} {currency}",
                code="cap_exceeded",
            )

        now = time.time()
        tx_id = f"sub_{uuid.uuid4().hex[:12]}"
        tx: dict[str, Any] = {
            "tx_id": tx_id,
            "idempotency_key": idem,
            "book_id": bid,
            "chapter_id": cid,
            "chapter_title": q.get("chapter_title") or "",
            "expected_price": price,
            "charged_coins": 0,
            "currency": currency,
            "status": "DISPATCHED",
            "reason": "",
            "message": "",
            "already_subscribed": False,
            "reconciled": False,
            "aborted_before_click": False,
            "auto_subscribe_checked": q.get("auto_subscribe_checked"),
            "created_at": now,
            "updated_at": now,
            "day": self._today_key(now),
        }
        # Persist DISPATCHED synchronously before dispatching to the browser (zero double-charge window).
        self._subscribe_ledger.append(tx)
        self._save_subscribe_ledger()
        log.info("subscribe_dispatched tx=%s book=%s ch=%s price=%d", tx_id, bid, cid, price)

        step = {
            "kind": "subscribe_confirm",
            "url": f"https://book.qidian.com/subscribe/{bid}",
            "book_id": bid,
            "chapter_id": cid,
            "expected_price": price,
            "tx_id": tx_id,
        }
        try:
            res = await self.run(
                "subscribe_confirm",
                step,
                lambda r: None,
                allow_failover=False,
                timeout=min(float(self.s.job_timeout), 60.0),
            )
        except AgentOffline:
            tx["status"] = "FAILED"
            tx["reason"] = "agent_offline"
            tx["aborted_before_click"] = True
            tx["message"] = "浏览器脚本离线，订阅指令未发出"
            tx["updated_at"] = time.time()
            self._save_subscribe_ledger()
            raise
        except Exception as e:  # noqa: BLE001
            tx["status"] = "UNKNOWN"
            tx["reason"] = "timeout_or_dispatch_error"
            tx["aborted_before_click"] = False
            tx["message"] = f"等待浏览器响应异常（{getattr(e, 'message', str(e))}），无法确认是否已扣费，请先核对订阅状态"
            tx["updated_at"] = time.time()
            self._save_subscribe_ledger()
            log.warning("subscribe_unknown tx=%s book=%s ch=%s err=%s", tx_id, bid, cid, e)
            return self._format_tx_response(tx)

        p = res[0] if res else {}
        outcome = str(p.get("status") or "unknown").strip().lower()
        already = bool(p.get("already_subscribed")) or outcome == "already_subscribed"
        aborted = bool(p.get("aborted_before_click"))
        reason = str(p.get("reason") or outcome)
        msg = str(p.get("message") or "")
        if isinstance(p.get("auto_subscribe_checked"), bool):
            tx["auto_subscribe_checked"] = p["auto_subscribe_checked"]
        tx["updated_at"] = time.time()

        if outcome in ("confirmed", "already_subscribed"):
            tx["status"] = "CONFIRMED"
            tx["already_subscribed"] = already
            tx["charged_coins"] = 0 if already else price
            tx["reason"] = "already_subscribed" if already else "confirmed"
            tx["message"] = msg or ("该章节已订阅，未重复扣费" if already else f"订阅成功（{price} {currency}）")
            self._mark_chapter_subscribed_in_cache(bid, cid)
        elif outcome == "needs_browser_action":
            tx["status"] = "NEEDS_BROWSER_ACTION"
            tx["aborted_before_click"] = aborted
            tx["reason"] = reason
            tx["message"] = msg or "请在 Mac 浏览器中完成安全验证或支付确认，然后核对订阅状态"
        elif outcome in ("price_changed", "auto_sub_guard", "checkbox_mismatch", "insufficient_balance", "not_logged_in", "not_found") and (aborted or p.get("definitive_failure") is True):
            tx["status"] = "FAILED"
            tx["aborted_before_click"] = aborted
            tx["reason"] = reason
            tx["message"] = msg or f"已中止订阅（{reason}），未发生扣费"
        elif outcome == "failed" and (aborted or p.get("definitive_failure") is True):
            tx["status"] = "FAILED"
            tx["aborted_before_click"] = aborted
            tx["reason"] = reason
            tx["message"] = msg or "订阅未成功，未发生扣费"
        else:
            tx["status"] = "UNKNOWN"
            tx["aborted_before_click"] = False
            tx["reason"] = reason or "ambiguous_result"
            tx["message"] = msg or "已触发订阅提交，但未能确认扣费结果，请先核对订阅状态"

        self._save_subscribe_ledger()
        log.info(
            "subscribe_finished tx=%s book=%s ch=%s status=%s reason=%s charged=%d",
            tx_id, bid, cid, tx["status"], tx["reason"], tx["charged_coins"],
        )
        return self._format_tx_response(tx)

    async def subscribe_reconcile(self, book_id: str, chapter_id: str, tx_id: str | None = None) -> dict[str, Any]:
        self._require_subscribe_ready()
        self._check_id(book_id, chapter_id)
        bid, cid = str(book_id), str(chapter_id)

        step = {
            "kind": "subscribe_quote",
            "url": f"https://book.qidian.com/subscribe/{bid}",
            "book_id": bid,
            "chapter_id": cid,
        }
        res = await self.run("subscribe_reconcile", step, lambda r: None)
        p = res[0]
        if p.get("not_logged_in"):
            raise NotLoggedIn("起点未登录，请在 Mac 浏览器登录后再核对")
        parsed = parsers.parse_subscribe_quote(p.get("html") or "", bid, cid)
        q = parsers.merge_subscribe_quote(parsed, p.get("quote"))
        if q.get("login_required") and not q.get("found"):
            raise NotLoggedIn("起点未登录，请在 Mac 浏览器登录后再核对")
        if not q.get("found"):
            raise NotFound("订阅页未找到该章节，无法完成核对")

        target_tx: dict[str, Any] | None = None
        if tx_id:
            cand = self._find_sub_tx_by_id(str(tx_id).strip())
            if cand and str(cand.get("book_id")) == bid and str(cand.get("chapter_id")) == cid:
                target_tx = cand
        if target_tx is None:
            target_tx = self._find_unresolved_sub_tx(bid, cid)

        now = time.time()
        if q.get("already_subscribed"):
            if target_tx and target_tx.get("status") in self._UNRESOLVED_SUB_STATES:
                target_tx["status"] = "CONFIRMED"
                target_tx["reconciled"] = True
                target_tx["charged_coins"] = int(target_tx.get("expected_price") or 0)
                target_tx["reason"] = "reconciled_subscribed"
                target_tx["message"] = "核对完成：该章节已订阅"
                target_tx["updated_at"] = now
                self._save_subscribe_ledger()
            self._mark_chapter_subscribed_in_cache(bid, cid)
            return {
                "ok": True,
                "status": "confirmed",
                "subscribed": True,
                "book_id": bid,
                "chapter_id": cid,
                "chapter_title": q.get("chapter_title") or "",
                "tx_id": target_tx.get("tx_id") if target_tx else None,
                "message": "核对完成：该章节已订阅，可直接阅读",
                "subscribe": self.subscribe_status(),
            }

        if target_tx and target_tx.get("status") in self._UNRESOLVED_SUB_STATES:
            target_tx["status"] = "FAILED"
            target_tx["reconciled"] = True
            target_tx["reason"] = "reconciled_unsubscribed"
            target_tx["message"] = "核对完成：该章节仍未订阅，可重新获取报价"
            target_tx["updated_at"] = now
            self._save_subscribe_ledger()
        return {
            "ok": True,
            "status": "unsubscribed",
            "subscribed": False,
            "book_id": bid,
            "chapter_id": cid,
            "chapter_title": q.get("chapter_title") or "",
            "price": q.get("price"),
            "currency": q.get("currency") or "起点币",
            "tx_id": target_tx.get("tx_id") if target_tx else None,
            "message": "核对完成：该章节仍未订阅，未检测到已购记录，可重新获取报价",
            "subscribe": self.subscribe_status(),
        }

    def subscribe_history(self, limit: int = 20) -> dict[str, Any]:
        n = max(1, min(200, int(limit or 20)))
        return {
            "subscribe": self.subscribe_status(),
            "items": list(reversed(self._subscribe_ledger[-n:])),
        }

    @staticmethod
    def _check_id(*ids: str) -> None:
        for i in ids:
            if not re.fullmatch(r"\d{1,20}", i or ""):
                raise BadRequest(f"非法 id: {i!r}")
