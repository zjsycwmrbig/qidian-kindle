from __future__ import annotations

import logging
import re
import time
import urllib.request

from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel

from . import __version__
from .config import Settings
from .errors import BridgeError
from .relay import Relay

log = logging.getLogger("qidian.app")


class NavigateReq(BaseModel):
    job_id: str
    worker_id: str | None = None


class StatusReq(BaseModel):
    job_id: str
    state: str
    worker_id: str | None = None
    detail: str | None = None


class AgentLogReq(BaseModel):
    worker_id: str | None = None
    level: str = "info"
    event: str = ""
    msg: str = ""
    url: str | None = None
    ts: str | None = None


class AgentLogBatchReq(BaseModel):
    worker_id: str | None = None
    items: list[AgentLogReq]


class ResultReq(BaseModel):
    job_id: str
    ok: bool = True
    payload: dict | None = None
    error: str | None = None
    worker_id: str | None = None


class BatchCreateReq(BaseModel):
    book_id: str
    book_title: str = ""
    label: str = ""
    chapters: list[dict]
    comment_mode: str = "hot_or_count"   # none | hot | count | hot_or_count | all
    comment_min_count: int = 10


class BatchPullReq(BaseModel):
    book_id: str
    chapter_ids: list[str]
    decode_mode: str | None = None


class SettingsUpdateReq(BaseModel):
    decode_mode: str


class ReadingSyncReq(BaseModel):
    book_id: str
    chapter_id: str


class PrefetchCommentReq(BaseModel):
    worker_id: str | None = None
    book_id: str
    chapter_id: str
    segment: int
    payload: dict


class PrefetchReplyReq(BaseModel):
    worker_id: str | None = None
    book_id: str
    chapter_id: str
    root_id: str
    payload: dict


class PrefetchBatchReq(BaseModel):
    worker_id: str | None = None
    book_id: str
    chapter_id: str
    comments: list[dict] = []
    replies: list[dict] = []


class PrefetchClaimReq(BaseModel):
    worker_id: str | None = None
    book_id: str
    chapter_id: str
    candidates: list[int]
    mode: str = "simulate"


class ReleaseLeaderReq(BaseModel):
    worker_id: str | None = None


class SubscribeConfirmReq(BaseModel):
    quote_token: str
    idempotency_key: str


class SubscribeReconcileReq(BaseModel):
    tx_id: str | None = None


def create_app(settings: Settings | None = None, relay: Relay | None = None) -> FastAPI:
    settings = settings or Settings.from_env()
    rl = relay or Relay(settings)
    app = FastAPI(title="qidian-bridge", version=__version__)
    app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])

    @app.middleware("http")
    async def auth(request: Request, call_next):
        if request.method == "OPTIONS":
            return await call_next(request)
        is_agent = request.url.path.startswith("/agent/")
        want = settings.agent_token if is_agent else settings.token
        if want and request.headers.get("x-token") != want:
            return JSONResponse({"error": "unauthorized", "message": "bad token"}, status_code=401)
        return await call_next(request)

    @app.exception_handler(BridgeError)
    async def bridge_error(request: Request, exc: BridgeError):
        log.warning("bridge error %s [%s]: %s", request.url.path, exc.code, exc.message)
        body = {"error": exc.code, "message": exc.message}
        if exc.details:
            for k, v in exc.details.items():
                body.setdefault(k, v)
        return JSONResponse(body, status_code=exc.status)

    # ---- Kindle-facing
    @app.get("/health")
    async def health(ping: bool = False):
        j = rl.job
        ago = round(time.time() - rl.last_seen, 1) if rl.last_seen > 0 else None
        if ping and not j and rl._polling > 0 and (ago is None or ago > 8):
            rl._job_event.set()
        return {
            "ok": True,
            "agent_online": rl.agent_online,
            "workers_online": rl.workers_online,
            "last_seen_ago": ago,
            "busy": bool(j) or bool(rl._leases),
            "job_state": (j.state if j else ("captcha" if rl._batch_captcha else ("batch" if rl._leases else None))),
            "decode_mode": rl.decode_mode,
            "ocr_available": rl.get_settings()["ocr_available"],
            "subscribe_enabled": bool(settings.enable_subscribe),
            "subscribe_ready": bool(settings.enable_subscribe and settings.token),
            "version": __version__,
        }

    @app.get("/settings")
    async def get_settings():
        return rl.get_settings()

    @app.post("/settings")
    async def update_settings(r: SettingsUpdateReq):
        return rl.set_decode_mode(r.decode_mode)

    @app.get("/shelf")
    async def shelf(refresh: bool = False):
        return {"books": await rl.shelf(refresh=refresh)}

    @app.get("/store/channels")
    async def store_channels():
        return {"channels": rl.store_channels()}

    @app.get("/store")
    async def store(channel: str = "hotsales", page: int = 1, q: str = "", refresh: bool = False):
        return await rl.store(channel=channel, page=page, query=q, refresh=refresh)

    @app.get("/books/{book_id}/detail")
    async def book_detail(book_id: str, refresh: bool = False):
        return await rl.book_detail(book_id, refresh=refresh)

    @app.post("/books/{book_id}/shelf")
    async def add_to_shelf(book_id: str):
        return await rl.add_to_shelf(book_id)

    @app.get("/books/{book_id}/toc")
    async def toc(book_id: str, refresh: bool = False):
        return await rl.toc(book_id, refresh=refresh)

    @app.get("/books/{book_id}/chapters/{chapter_id}")
    async def chapter(book_id: str, chapter_id: str, refresh: bool = False, decode_mode: str | None = None):
        return await rl.chapter(book_id, chapter_id, refresh=refresh, decode_mode=decode_mode)

    @app.post("/books/{book_id}/chapters/{chapter_id}/subscribe/quote")
    async def subscribe_quote(book_id: str, chapter_id: str):
        return await rl.subscribe_quote(book_id, chapter_id)

    @app.post("/books/{book_id}/chapters/{chapter_id}/subscribe/confirm")
    async def subscribe_confirm(book_id: str, chapter_id: str, r: SubscribeConfirmReq):
        return await rl.subscribe_confirm(book_id, chapter_id, r.quote_token, r.idempotency_key)

    @app.post("/books/{book_id}/chapters/{chapter_id}/subscribe/reconcile")
    async def subscribe_reconcile(book_id: str, chapter_id: str, r: SubscribeReconcileReq | None = None):
        return await rl.subscribe_reconcile(book_id, chapter_id, tx_id=(r.tx_id if r else None))

    @app.get("/subscribe/ledger")
    async def subscribe_ledger(limit: int = 20):
        return rl.subscribe_history(limit=limit)

    @app.get("/books/{book_id}/chapters/{chapter_id}/comments")
    async def comments(book_id: str, chapter_id: str, segment: int = -1, page: int = 1, refresh: bool = False):
        return await rl.comments(book_id, chapter_id, segment, page, refresh=refresh)

    @app.get("/books/{book_id}/chapters/{chapter_id}/comments/{root_id}/replies")
    async def comment_replies(
        book_id: str, chapter_id: str, root_id: str, segment: int = -1, page: int = 1, refresh: bool = False
    ):
        return await rl.replies(book_id, chapter_id, root_id, segment, page, refresh=refresh)

    @app.get("/fonts/{filename}")
    async def font_file(filename: str):
        m = re.fullmatch(r"([0-9a-f]{16})\.(woff2|woff|ttf|otf)", filename)
        if not m:
            return JSONResponse({"error": "bad_request", "message": "bad font filename"}, status_code=400)
        fpath = (settings.cache_dir / "fonts" / filename) if settings.cache_dir else None
        if not fpath or not fpath.is_file():
            return JSONResponse({"error": "not_found", "message": "font not found"}, status_code=404)
        ext = m.group(2)
        mime = {
            "woff2": "font/woff2",
            "woff": "font/woff",
            "ttf": "font/ttf",
            "otf": "font/otf",
        }.get(ext, "application/octet-stream")
        return Response(content=fpath.read_bytes(), media_type=mime)

    @app.get("/books/{book_id}/cover")
    async def cover(book_id: str):
        if not re.fullmatch(r"\d{1,20}", book_id):
            return JSONResponse({"error": "bad_request", "message": "bad book_id"}, status_code=400)
        cpath = (settings.cache_dir / f"cover_{book_id}.jpg") if settings.cache_dir else None
        if cpath and cpath.is_file():
            return Response(content=cpath.read_bytes(), media_type="image/jpeg")
        data = b""
        last_err = "cover not found"
        for url in rl.cover_url_candidates(book_id):
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
                with urllib.request.urlopen(req, timeout=10) as resp:
                    chunk = resp.read()
                if chunk and len(chunk) > 200:
                    data = chunk
                    break
            except Exception as e:  # noqa: BLE001
                last_err = str(e)
        if not data:
            return JSONResponse({"error": "not_found", "message": last_err}, status_code=404)
        if cpath and data:
            try:
                cpath.parent.mkdir(parents=True, exist_ok=True)
                cpath.write_bytes(data)
            except Exception:  # noqa: BLE001
                pass
        return Response(content=data, media_type="image/jpeg")

    # ---- Mac-side Batch Cache Engine endpoints
    @app.get("/batch/tasks")
    async def batch_list():
        return rl.batch_list()

    @app.post("/batch/tasks")
    async def batch_create(r: BatchCreateReq):
        return rl.batch_create(r.book_id, r.book_title, r.label, r.chapters, r.comment_mode, r.comment_min_count)

    @app.post("/batch/tasks/{task_id}/pause")
    async def batch_pause(task_id: str):
        rl.batch_pause(task_id)
        return {"ok": True}

    @app.post("/batch/tasks/{task_id}/resume")
    async def batch_resume(task_id: str):
        rl.batch_resume(task_id)
        return {"ok": True}

    @app.post("/batch/tasks/{task_id}/retry")
    async def batch_retry(task_id: str):
        return {"ok": True, "retried": rl.batch_retry(task_id)}

    @app.delete("/batch/tasks/{task_id}")
    async def batch_delete(task_id: str):
        rl.batch_delete(task_id)
        return {"ok": True}

    @app.post("/batch/pause_all")
    async def batch_pause_all():
        rl.batch_pause_all()
        return {"ok": True}

    @app.post("/batch/resume_all")
    async def batch_resume_all():
        rl.batch_resume_all()
        return {"ok": True}

    @app.post("/batch/retry_all")
    async def batch_retry_all():
        return {"ok": True, "retried": rl.batch_retry_all()}

    @app.post("/batch/clear_finished")
    async def batch_clear_finished():
        rl.batch_clear_finished()
        return {"ok": True}

    @app.post("/batch/pull")
    async def batch_pull(r: BatchPullReq):
        return rl.batch_pull(r.book_id, r.chapter_ids, decode_mode=r.decode_mode)

    @app.post("/reading/sync")
    async def reading_sync(r: ReadingSyncReq):
        return rl.set_reading_target(r.book_id, r.chapter_id)

    # ---- userscript-facing (multi-tab worker pool)
    @app.get("/agent/job")
    async def agent_job(wait: float = 0.0, worker_id: str | None = None, url: str | None = None, mode: str = "simulate"):
        return await rl.agent_job(wait, worker_id=worker_id, cur_url=url, mode=mode)

    @app.post("/agent/release_leader")
    async def agent_release_leader(r: ReleaseLeaderReq):
        return {"ok": True, "released": rl.release_replay_leader(r.worker_id)}

    @app.post("/agent/prefetch_claim")
    async def agent_prefetch_claim(r: PrefetchClaimReq):
        return rl.claim_prefetch_segment(r.worker_id, r.book_id, r.chapter_id, r.candidates, mode=r.mode)

    @app.post("/agent/prefetch_comment")
    async def agent_prefetch_comment(r: PrefetchCommentReq):
        rl._touch_worker(r.worker_id)
        saved = rl.store_prefetched_comment(r.book_id, r.chapter_id, r.segment, r.payload)
        rows = (r.payload.get("data") or {}).get("list") or []
        rids = [str(c.get("rootReviewId") or c.get("reviewId")) for c in rows if int(c.get("rootReviewReplyCount") or 0) > 0 and (c.get("rootReviewId") or c.get("reviewId"))]
        cached_rids = rl.cached_reply_ids(r.book_id, r.chapter_id, rids) if rids else []
        return {"ok": True, "saved": saved, "cached_replies": cached_rids}

    @app.get("/agent/chapter_cache_state")
    async def agent_chapter_cache_state(
        book_id: str, chapter_id: str, worker_id: str | None = None, mode: str = "replay"
    ):
        return rl.chapter_cache_state(worker_id, book_id, chapter_id, mode=mode)

    @app.post("/agent/prefetch_batch")
    async def agent_prefetch_batch(r: PrefetchBatchReq):
        rl._touch_worker(r.worker_id)
        counts = rl.store_prefetched_batch(r.book_id, r.chapter_id, r.comments, r.replies)
        return {"ok": True, **counts}

    @app.post("/agent/prefetch_reply")
    async def agent_prefetch_reply(r: PrefetchReplyReq):
        rl._touch_worker(r.worker_id)
        saved = rl.store_prefetched_reply(r.book_id, r.chapter_id, r.root_id, r.payload)
        return {"ok": True, "saved": saved}

    @app.post("/agent/navigate")
    async def agent_navigate(r: NavigateReq):
        return rl.agent_navigate(r.job_id, worker_id=r.worker_id)

    @app.post("/agent/status")
    async def agent_status(r: StatusReq):
        rl.agent_status(r.job_id, r.state, worker_id=r.worker_id, detail=r.detail)
        return {"ok": True}

    def _emit_agent_log(r: AgentLogReq, fallback_wid: str | None = None) -> None:
        wid = r.worker_id or fallback_wid or "?"
        lvl_s = (r.level or "info").lower()
        lvl = logging.ERROR if lvl_s == "error" else (logging.WARNING if lvl_s in ("warn", "warning") else logging.INFO)
        ts_part = f"@{r.ts} " if r.ts else ""
        url_part = f" | url={r.url}" if r.url else ""
        log.log(lvl, "[agent:%s] %s%s | %s%s", wid, ts_part, r.event, r.msg, url_part)

    @app.post("/agent/log")
    async def agent_log(r: AgentLogReq):
        rl._touch_worker(r.worker_id)
        _emit_agent_log(r)
        return {"ok": True}

    @app.post("/agent/logs")
    async def agent_logs(batch: AgentLogBatchReq):
        rl._touch_worker(batch.worker_id)
        for item in batch.items[:200]:
            _emit_agent_log(item, fallback_wid=batch.worker_id)
        return {"ok": True, "count": min(len(batch.items), 200)}

    @app.post("/agent/result")
    async def agent_result(r: ResultReq):
        rl.agent_result(r.job_id, r.ok, r.payload, r.error, worker_id=r.worker_id)
        return {"ok": True}

    return app
