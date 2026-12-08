import asyncio

import pytest
from fastapi.testclient import TestClient

from qidian_bridge.app import create_app
from qidian_bridge.config import Settings
from qidian_bridge.relay import Relay

SHELF_JSON = {"data": {"listInfo": [{"bid": 1, "bName": "书", "bAuth": "作"}]}}


def make(**kw):
    s = Settings(token="t", min_nav_interval=0, job_timeout=5, **kw)
    return s, Relay(s)


def test_agent_offline_and_auth():
    s, rl = make()
    c = TestClient(create_app(s, rl))
    assert c.get("/health").status_code == 401
    h = {"X-Token": "t"}
    assert c.get("/health", headers=h).json()["agent_online"] is False
    r = c.get("/shelf", headers=h)
    assert r.status_code == 503 and r.json()["error"] == "agent_offline"


@pytest.mark.asyncio
async def test_shelf_roundtrip_and_cache():
    s, rl = make()
    await rl.agent_job()  # agent heartbeat -> online

    async def agent():
        for _ in range(50):
            await asyncio.sleep(0.05)
            j = await rl.agent_job()
            if not j["idle"]:
                assert j["step"]["kind"] == "shelf"
                assert rl.agent_navigate(j["job_id"])["ok"]
                rl.agent_result(j["job_id"], True, {"booklist": SHELF_JSON, "html": ""}, None)
                return

    t = asyncio.create_task(agent())
    books = await rl.shelf()
    await t
    assert books[0]["book_id"] == "1"
    assert await rl.shelf() == books  # served from cache, no agent needed


@pytest.mark.asyncio
async def test_disk_cache_and_force_refresh(tmp_path):
    s = Settings(cache_dir=tmp_path, min_nav_interval=0, job_timeout=5)
    rl1 = Relay(s)
    rl1._store(("shelf",), [{"book_id": "99", "title": "disk"}])
    # New Relay instance reads from disk cache even when agent is offline
    rl2 = Relay(s)
    assert (await rl2.shelf())[0]["book_id"] == "99"
    # refresh=True bypasses disk cache and fails with AgentOffline when agent is offline
    with pytest.raises(Exception) as exc:
        await rl2.shelf(refresh=True)
    assert "agent_offline" in str(getattr(exc.value, "code", ""))


@pytest.mark.asyncio
async def test_multi_tab_batch_and_pull(tmp_path):
    s = Settings(token="t", cache_dir=tmp_path, min_nav_interval=0, job_timeout=5)
    rl = Relay(s)
    c = TestClient(create_app(s, rl))
    h = {"X-Token": "t"}
    r = c.post("/batch/tasks", headers=h, json={
        "book_id": "101", "book_title": "测试书", "label": "2章",
        "chapters": [{"id": "1001", "title": "c1"}, {"id": "1002", "title": "c2"}],
        "comment_mode": "hot_or_count", "comment_min_count": 10,
    })
    assert r.status_code == 200
    # Two browser tabs pull DIFFERENT chapters concurrently!
    j1 = await rl.agent_job(0, worker_id="tab1")
    j2 = await rl.agent_job(0, worker_id="tab2")
    assert not j1["idle"] and not j2["idle"]
    assert j1["step"]["url"] != j2["step"]["url"]
    assert j1["step"]["comment_filter"] == {"mode": "hot_or_count", "min_count": 10}
    ch_html = "<html><body><main><h1>c1</h1><p><span class='content-text' data-index='1'>正文</span></p></main></body></html>"
    cmt_json = {"data": {"total": 1, "list": [{"reviewId": 9, "nickName": "u", "content": "赞", "likeCount": 5}]}}
    rl.agent_result(j1["job_id"], True, {
        "html": ch_html,
        "reviewsummary": {"data": {"total": 12, "list": [{"segmentId": 1, "reviewNum": 12, "isHotSegment": 1}]}},
        "comments": {"1": [cmt_json]}, "comments_expected": 1,
    }, None, worker_id="tab1")
    # Pull returns chapter + bundled comment in ONE request
    pulled = c.post("/batch/pull", headers=h, json={"book_id": "101", "chapter_ids": ["1001", "1002"]}).json()
    assert len(pulled["chapters"]) == 1 and pulled["chapters"][0]["paragraphs"][0]["is_hot"] is True
    assert pulled["comments"]["1001"]["1"]["comments"][0]["user"] == "u"


@pytest.mark.asyncio
async def test_navigate_throttle():
    s = Settings(min_nav_interval=30, job_timeout=5)
    rl = Relay(s)
    await rl.agent_job()
    task = asyncio.create_task(rl.toc("123"))
    await asyncio.sleep(0.1)
    j = await rl.agent_job()
    assert rl.agent_navigate(j["job_id"])["ok"]
    assert rl.agent_navigate(j["job_id"])["ok"] is False  # second navigation must wait
    task.cancel()


@pytest.mark.asyncio
async def test_agent_log_and_failover(tmp_path):
    s = Settings(token="t", cache_dir=tmp_path, min_nav_interval=0, job_timeout=5)
    rl = Relay(s)
    c = TestClient(create_app(s, rl))
    r = c.post("/agent/log", headers={"X-Token": "t"}, json={
        "worker_id": "w1", "level": "warn", "event": "bubble_miss", "msg": "seg=103", "url": "https://www.qidian.com/x",
    })
    assert r.status_code == 200 and r.json()["ok"]
    rb = c.post("/agent/logs", headers={"X-Token": "t"}, json={
        "worker_id": "w1",
        "items": [
            {"level": "info", "event": "boot", "msg": "v0.3.6", "ts": "18:22:00.001"},
            {"level": "warn", "event": "cmt_retry", "msg": "seg=34", "ts": "18:22:01.200"},
        ],
    })
    assert rb.status_code == 200 and rb.json()["count"] == 2
    task = asyncio.create_task(rl.shelf(refresh=True))
    await asyncio.sleep(0.05)
    j1 = await rl.agent_job(0, worker_id="tab_dead")
    assert not j1["idle"]
    # While tab_dead is fresh, tab_live shouldn't steal the job
    assert (await rl.agent_job(0, worker_id="tab_live"))["idle"]
    # Simulate tab_dead silent > 25s -> tab_live takes over
    rl.job.last_worker_activity -= 30
    j2 = await rl.agent_job(0, worker_id="tab_live")
    assert not j2["idle"] and j2["job_id"] == j1["job_id"]
    rl.agent_result(j2["job_id"], True, {"booklist": SHELF_JSON, "html": ""}, None, worker_id="tab_live")
    assert (await task)[0]["book_id"] == "1"


@pytest.mark.asyncio
async def test_reading_sync_inline_nav_and_prefetch_comment(tmp_path):
    s = Settings(token="t", cache_dir=tmp_path, min_nav_interval=0, job_timeout=5)
    rl = Relay(s)
    c = TestClient(create_app(s, rl))
    h = {"X-Token": "t"}

    # Sync reading chapter -> idle worker on another page gets warm_url + nav_ok
    r = c.post("/reading/sync", headers=h, json={"book_id": "101", "chapter_id": "202"})
    assert r.status_code == 200 and r.json()["ok"]
    j = await rl.agent_job(0, worker_id="w1", cur_url="https://www.qidian.com/")
    assert j["idle"] is True and j["warm_url"] == "https://www.qidian.com/chapter/101/202/" and j["nav_ok"] is True

    # Worker already on that chapter gets pure idle (no warm_url)
    j_same = await rl.agent_job(0, worker_id="w1", cur_url="https://www.qidian.com/chapter/101/202/")
    assert j_same == {"idle": True}

    # Worker pushes idle-prefetched comment -> served directly from cache without browser roundtrip
    cmt_json = {"code": 0, "data": {"total": 5, "list": [{"reviewId": 1, "nickName": "u", "content": "预抓成功", "likeCount": 9}]}}
    rp = c.post("/agent/prefetch_comment", headers=h, json={
        "worker_id": "w1", "book_id": "101", "chapter_id": "202", "segment": 12, "payload": cmt_json,
    })
    assert rp.status_code == 200 and rp.json()["saved"] is True
    got = c.get("/books/101/chapters/202/comments?segment=12&page=1", headers=h)
    assert got.status_code == 200 and got.json()["comments"][0]["content"] == "预抓成功"


def test_shared_multi_tab_prefetch_claim(tmp_path):
    app = create_app(Settings(token="t", cache_dir=tmp_path, min_nav_interval=0))
    c = TestClient(app)
    hdr = {"X-Token": "t"}

    # Two tabs claim from the same candidate list -> get distinct segments (no duplicate work)
    r1 = c.post("/agent/prefetch_claim", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "candidates": [10, 20, 30]
    }).json()
    r2 = c.post("/agent/prefetch_claim", headers=hdr, json={
        "worker_id": "w2", "book_id": "100", "chapter_id": "200", "candidates": [10, 20, 30]
    }).json()
    assert r1["segment"] == 10 and r1["cached_count"] == 0
    assert r2["segment"] == 20 and r2["cached_count"] == 0

    # w1 stores segment 10 -> next claim skips 10 (cached) and 20 (claimed by w2), gets 30
    c.post("/agent/prefetch_comment", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "segment": 10,
        "payload": {"code": 0, "data": {"total": 1, "list": [{"reviewId": 1, "content": "a"}]}},
    })
    r3 = c.post("/agent/prefetch_claim", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "candidates": [10, 20, 30]
    }).json()
    assert r3["segment"] == 30 and r3["cached_count"] == 1 and r3["all_cached"] is False

    # Store remaining 20 and 30 -> all_cached becomes True
    for seg in (20, 30):
        c.post("/agent/prefetch_comment", headers=hdr, json={
            "worker_id": "w2", "book_id": "100", "chapter_id": "200", "segment": seg,
            "payload": {"code": 0, "data": {"total": 1, "list": [{"reviewId": seg, "content": "ok"}]}},
        })
    r4 = c.post("/agent/prefetch_claim", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "candidates": [10, 20, 30]
    }).json()
    assert r4["segment"] is None and r4["cached_count"] == 3 and r4["all_cached"] is True


def test_replay_mode_single_tab_leader(tmp_path):
    app = create_app(Settings(token="t", cache_dir=tmp_path, min_nav_interval=0))
    c = TestClient(app)
    hdr = {"X-Token": "t"}

    # w1 polls in replay mode -> becomes single-tab leader
    j1 = c.get("/agent/job?wait=0&worker_id=w1&mode=replay", headers=hdr).json()
    assert j1["idle"] is True and not j1.get("standby")

    # w2 polls in replay mode -> forced into standby pointing to w1
    j2 = c.get("/agent/job?wait=0&worker_id=w2&mode=replay", headers=hdr).json()
    assert j2["idle"] is True and j2["standby"] is True and j2["leader"] == "w1"

    # w2 prefetch_claim in replay mode -> blocked as standby; w1 succeeds
    p2 = c.post("/agent/prefetch_claim", headers=hdr, json={
        "worker_id": "w2", "book_id": "100", "chapter_id": "200", "candidates": [1, 2], "mode": "replay"
    }).json()
    assert p2["segment"] is None and p2["standby"] is True and p2["leader"] == "w1"

    p1 = c.post("/agent/prefetch_claim", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "candidates": [1, 2], "mode": "replay"
    }).json()
    assert p1["segment"] == 1 and not p1.get("standby")

    # w1 releases leader -> w2 immediately takes over
    c.post("/agent/release_leader", headers=hdr, json={"worker_id": "w1"})
    j2_after = c.get("/agent/job?wait=0&worker_id=w2&mode=replay", headers=hdr).json()
    assert j2_after["idle"] is True and not j2_after.get("standby")


def test_comment_page2_and_replies_prefetch(tmp_path):
    app = create_app(Settings(token="t", cache_dir=tmp_path, min_nav_interval=0))
    c = TestClient(app)
    hdr = {"X-Token": "t"}

    # Prefetch reply page 1 -> served immediately on GET .../replies?page=1
    pr = c.post("/agent/prefetch_reply", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "root_id": "999001",
        "payload": {"code": 0, "data": {"total": 3, "isEnd": 0, "list": [
            {"reviewId": "999002", "rootReviewId": "999001", "nickName": "回帖人", "replyNickName": "楼主", "content": "子评论1", "likeCount": 5}
        ]}},
    })
    assert pr.status_code == 200 and pr.json()["saved"] is True

    r1 = c.get("/books/100/chapters/200/comments/999001/replies?segment=5&page=1", headers=hdr)
    assert r1.status_code == 200
    body = r1.json()
    assert body["root_id"] == "999001" and body["total"] == 3 and body["has_more"] is True
    assert body["comments"][0]["user"] == "回帖人" and body["comments"][0]["reply_to"] == "楼主"

    # Prefetch comment with rootReviewReplyCount>0 returns already-cached reply ids
    pc = c.post("/agent/prefetch_comment", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200", "segment": 5,
        "payload": {"code": 0, "data": {"total": 10, "isEnd": 0, "list": [
            {"reviewId": "999001", "nickName": "楼主", "content": "主评", "rootReviewReplyCount": 3}
        ]}},
    })
    assert pc.status_code == 200 and "999001" in pc.json()["cached_replies"]

    # Foreground page=2 comment via single-page `reviewlist` payload
    import threading
    def worker():
        j = c.get("/agent/job?wait=5&worker_id=w1&mode=replay", headers=hdr).json()
        assert j["step"]["kind"] == "comments" and j["step"]["page"] == 2
        c.post("/agent/result", headers=hdr, json={
            "job_id": j["job_id"], "worker_id": "w1", "ok": True,
            "payload": {"reviewlist": {"code": 0, "data": {"total": 10, "isEnd": 1, "list": [
                {"reviewId": "999010", "nickName": "二页读者", "content": "第二页评论", "likeCount": 1}
            ]}}},
        })
    t = threading.Thread(target=worker)
    t.start()
    p2 = c.get("/books/100/chapters/200/comments?segment=5&page=2", headers=hdr)
    t.join(timeout=5)
    assert p2.status_code == 200 and p2.json()["page"] == 2 and p2.json()["has_more"] is False
    assert p2.json()["comments"][0]["content"] == "第二页评论"


def test_chapter_cache_state_and_prefetch_batch(tmp_path):
    app = create_app(Settings(token="t", cache_dir=tmp_path, min_nav_interval=0))
    c = TestClient(app)
    hdr = {"X-Token": "t"}

    st0 = c.get("/agent/chapter_cache_state?book_id=100&chapter_id=200&worker_id=w1&mode=replay", headers=hdr).json()
    assert st0["standby"] is False and st0["cached_segments"] == [] and st0["cached_replies"] == []

    # Second tab in replay mode gets standby
    st_other = c.get("/agent/chapter_cache_state?book_id=100&chapter_id=200&worker_id=w2&mode=replay", headers=hdr).json()
    assert st_other["standby"] is True and st_other["leader"] == "w1"

    # Batch store 2 comments + 1 reply in one call
    b = c.post("/agent/prefetch_batch", headers=hdr, json={
        "worker_id": "w1", "book_id": "100", "chapter_id": "200",
        "comments": [
            {"segment": 1, "payload": {"code": 0, "data": {"total": 1, "isEnd": 1, "list": [{"reviewId": "11", "content": "c1"}]}}},
            {"segment": 2, "payload": {"code": 0, "data": {"total": 1, "isEnd": 1, "list": [{"reviewId": "22", "content": "c2"}]}}},
        ],
        "replies": [
            {"root_id": "11", "payload": {"code": 0, "data": {"total": 1, "isEnd": 1, "list": [{"reviewId": "111", "rootReviewId": "11", "content": "r1"}]}}},
        ],
    }).json()
    assert b["ok"] is True and b["comments_saved"] == 2 and b["replies_saved"] == 1

    st1 = c.get("/agent/chapter_cache_state?book_id=100&chapter_id=200&worker_id=w1&mode=replay", headers=hdr).json()
    assert st1["cached_segments"] == [1, 2] and st1["cached_replies"] == ["11"]
