import asyncio

from fastapi.testclient import TestClient

from qidian_bridge import parsers
from qidian_bridge.app import create_app
from qidian_bridge.config import Settings
from qidian_bridge.errors import BadRequest, NotLoggedIn
from qidian_bridge.relay import Relay


def make(**kw):
    s = Settings(token="t", min_nav_interval=0, job_timeout=5, **kw)
    return s, Relay(s)


def test_normalize_cover_url_allowlist():
    default_url = parsers.default_cover_url("123456")
    assert parsers.normalize_cover_url(default_url.removeprefix("https:")) == default_url
    assert parsers.normalize_cover_url("https://img.qpic.cn/a/b.jpg") == "https://img.qpic.cn/a/b.jpg"
    assert parsers.normalize_cover_url("https://other-host.invalid/x.jpg") is None
    assert parsers.normalize_cover_url("data:image/png;base64,AAAA") is None
    assert parsers.normalize_cover_url("javascript:void(0)") is None
    assert parsers.normalize_cover_url("https://bookcover.yuewen.com/blank.gif") is None


def test_parse_store_page_rank_and_pagination():
    cov = "//bookcover.yuewen.com/qdbimg/349573/1036370336/180"
    html = f"""
    <html><body>
      <div class="rank-view-list">
        <div class="book-img-text"><ul>
          <li data-rid="1">
            <div class="book-img-box"><a href="/book/1036370336/">
              <img data-original="{cov}" />
            </a></div>
            <div class="book-mid-info">
              <h2><a href="/book/1036370336/">宿命之环</a></h2>
              <p class="author">
                <a class="name" href="/author/1/">爱潜水的乌贼</a>
                <em>|</em><a href="/all/chanId21/">玄幻</a>
                <em>|</em><span>完本</span>
              </p>
              <p class="intro">诡秘第二部。\ue123\ue456</p>
              <p class="update"><a href="/chapter/1036370336/998877/">最新更新 终章</a><em>2025-01-11</em></p>
            </div>
            <div class="book-right-info"><p class="total"><span>450.2万字</span></p><span>VIP</span></div>
          </li>
          <li data-rid="2">
            <div class="book-mid-info">
              <h2><a href="/book/1010868264/">诡秘之主</a></h2>
              <p class="author"><a class="name">爱潜水的乌贼</a><span>连载中</span></p>
              <p class="intro">蒸汽与机械的浪潮中。</p>
            </div>
          </li>
          <li data-rid="3">
            <div class="book-mid-info">
              <h2><a href="/book/1021617576/">夜的命名术</a></h2>
              <p class="author"><a class="name">会说话的肘子</a><span>完结</span></p>
            </div>
          </li>
        </ul></div>
      </div>
      <div id="page-container" data-pagemax="5">
        <a class="lbf-pagination-next" href="/rank/hotsales/page2/">下一页</a>
      </div>
    </body></html>
    """
    res = parsers.parse_store_page(html, channel="hotsales", page=1)
    assert res["page"] == 1
    assert res["total_pages"] == 5
    assert res["has_more"] is True
    assert len(res["books"]) == 3
    first = res["books"][0]
    assert first["book_id"] == "1036370336"
    assert first["title"] == "宿命之环"
    assert first["author"] == "爱潜水的乌贼"
    assert first["category"] == "玄幻"
    assert first["status"] == "完本"
    assert first["words"] == "450.2万字"
    assert "\ue123" not in first["intro"]
    assert first["rank"] == 1
    assert first["cover_url"] == "https://bookcover.yuewen.com/qdbimg/349573/1036370336/180"
    assert first["latest_chapter"] == "终章"
    assert first["latest_chapter_id"] == "998877"
    assert first["is_vip"] is True


def test_parse_store_page_anchor_fallback():
    html = """
    <html><body>
      <div><a href="/book/10001001/"><img src="//bookcover.yuewen.com/qdbimg/349573/10001001/150">第一本书</a></div>
      <div><a href="/book/10001002/">第二本书</a></div>
      <div><a href="/book/10001003/">第三本书</a></div>
      <div><a href="/book/10001003/">立即阅读</a></div>
    </body></html>
    """
    res = parsers.parse_store_page(html, channel="home", page=2)
    assert [b["book_id"] for b in res["books"]] == ["10001001", "10001002", "10001003"]
    assert res["books"][0]["cover_url"] == "https://bookcover.yuewen.com/qdbimg/349573/10001001/150"
    assert res["total_pages"] == 1 and res["has_more"] is False


def test_parse_and_merge_book_detail():
    html = """
    <html><body>
      <div class="book-information">
        <div id="bookImg"><img src="//bookcover.yuewen.com/qdbimg/349573/20001234/180" /></div>
        <div class="book-info">
          <h1 id="bookName"><em>深空彼岸</em><span><a class="writer">辰东</a></span></h1>
          <p class="tag">
            <span>完本</span><span>VIP</span>
            <a href="/all/chanId4/">都市</a><a href="/all/chanId12/">异术超能</a>
          </p>
          <p><em>388.5</em><cite>万字</cite></p>
          <p><a id="readBtn" href="/chapter/20001234/556677/">立即阅读</a>
             <a id="addBookBtn" class="add-book in-shelf">已在书架</a></p>
        </div>
      </div>
      <div class="book-intro"><p>第一段简介。</p><p>第二段简介。</p></div>
    </body></html>
    """
    detail = parsers.parse_book_detail(html, "20001234")
    assert detail["book_id"] == "20001234"
    assert detail["title"] == "深空彼岸"
    assert detail["author"] == "辰东"
    assert detail["category"] == "都市"
    assert detail["sub_category"] == "异术超能"
    assert detail["status"] == "完本"
    assert detail["words"] == "388.5万字"
    assert detail["is_vip"] is True
    assert detail["in_shelf"] is True
    assert detail["first_chapter_id"] == "556677"
    assert "第一段简介" in detail["intro"] and "第二段简介" in detail["intro"]

    merged = parsers.merge_book_detail(
        {**detail, "in_shelf": False, "latest_chapter": "", "tags": []},
        {
            "in_shelf": True,
            "latest_chapter": "大结局",
            "tags": ["热血", "科幻"],
            "cover_url": "https://other-host.invalid/a.jpg",
        },
    )
    assert merged["in_shelf"] is True
    assert merged["latest_chapter"] == "大结局"
    assert merged["tags"] == ["热血", "科幻"]
    assert merged["cover_url"] == parsers.default_cover_url("20001234")


def test_store_channels_and_url_matches_query():
    s, rl = make()
    c = TestClient(create_app(s, rl))
    assert c.get("/store/channels").status_code == 401
    r = c.get("/store/channels", headers={"X-Token": "t"})
    assert r.status_code == 200
    ids = [ch["id"] for ch in r.json()["channels"]]
    assert {"hotsales", "yuepiao", "readindex", "recom", "finish", "home"} == set(ids)
    assert Relay._url_matches("https://www.qidian.com/so/abc.html?page=2", "https://www.qidian.com/so/abc.html?page=2")
    assert not Relay._url_matches("https://www.qidian.com/so/abc.html?page=1", "https://www.qidian.com/so/abc.html?page=2")
    assert not Relay._url_matches("https://www.qidian.com/so/abc.html", "https://www.qidian.com/so/abc.html?page=2")


def test_store_validation(tmp_path):
    s = Settings(token="t", cache_dir=tmp_path, min_nav_interval=0, job_timeout=5)
    rl = Relay(s)
    for coro in (
        rl.store(page=0),
        rl.store(page=21),
        rl.store(query="x" * 61),
        rl.store(channel="nonexistent"),
    ):
        try:
            asyncio.run(coro)
            raise AssertionError("expected BadRequest")
        except BadRequest:
            pass


def test_store_detail_and_add_to_shelf_flow(tmp_path):
    async def scenario():
        s = Settings(token="t", cache_dir=tmp_path, min_nav_interval=0, job_timeout=5)
        rl = Relay(s)
        rl._store(("shelf",), [{"book_id": "1001", "title": "已在架上"}])
        await rl.agent_job()

        async def drive_agent(expected_kind, payload_fn):
            for _ in range(80):
                await asyncio.sleep(0.01)
                j = await rl.agent_job()
                if not j["idle"]:
                    assert j["step"]["kind"] == expected_kind
                    rl._next_nav_at = 0
                    assert rl.agent_navigate(j["job_id"])["ok"]
                    rl.agent_result(j["job_id"], True, payload_fn(j["step"]), None)
                    return
            raise AssertionError(f"timed out waiting for job {expected_kind}")

        hi_cover = "https://bookcover.yuewen.com/qdbimg/349573/2002/300"
        t = asyncio.create_task(drive_agent("store", lambda step: {
            "html": "",
            "extracted": [
                {"book_id": "1001", "title": "已在架上", "author": "甲"},
                {"book_id": "2002", "title": "新发现的书", "author": "乙", "cover_url": hi_cover},
            ],
            "total_pages": 3,
            "has_more": True,
        }))
        data = await rl.store(channel="hotsales", page=2, query="诡秘")
        await t
        assert data["channel"] == "search" and data["page"] == 2 and data["total_pages"] == 3
        by_id = {b["book_id"]: b for b in data["books"]}
        assert by_id["1001"]["in_shelf"] is True
        assert by_id["2002"]["in_shelf"] is False
        assert rl.cover_url_candidates("2002")[0] == hi_cover

        detail_html = """
        <html><body>
          <div class="book-info"><h1 id="bookName">新发现的书</h1><a id="addBookBtn">加入书架</a></div>
          <div class="catalog-volume"><h3 class="volume-name">第一卷</h3><ul>
            <li class="chapter-item"><a class="chapter-name" data-cid="9001" href="/chapter/2002/9001/">第一章 启程</a></li>
          </ul></div>
        </body></html>
        """
        t = asyncio.create_task(drive_agent("book_detail", lambda _s: {"html": detail_html, "detail": {"author": "乙"}}))
        det = await rl.book_detail("2002")
        await t
        assert det["title"] == "新发现的书" and det["author"] == "乙" and det["in_shelf"] is False
        assert det["volume_count"] == 1 and det["chapter_count"] == 1 and det["first_chapter_id"] == "9001"
        assert rl._cached(("toc", "2002"), 3600, False) is not None

        t = asyncio.create_task(drive_agent("add_to_shelf", lambda _s: {"ok": False, "not_logged_in": True}))
        try:
            await rl.add_to_shelf("2002")
            raise AssertionError("expected NotLoggedIn")
        except NotLoggedIn:
            pass
        await t

        t = asyncio.create_task(drive_agent("add_to_shelf", lambda _s: {"ok": True, "in_shelf": True, "already_in_shelf": False}))
        res = await rl.add_to_shelf("2002")
        await t
        assert res["ok"] is True and res["in_shelf"] is True and res["already_in_shelf"] is False
        assert rl._cached(("shelf",), 3600, False) is None
        assert Relay(s)._cached(("shelf",), 3600, False) is None
        assert (await rl.book_detail("2002"))["in_shelf"] is True
        cached_store = await rl.store(channel="hotsales", page=2, query="诡秘")
        assert {b["book_id"]: b for b in cached_store["books"]}["2002"]["in_shelf"] is True

        t = asyncio.create_task(drive_agent("add_to_shelf", lambda _s: {"ok": True, "in_shelf": True, "already_in_shelf": True}))
        res2 = await rl.add_to_shelf("2002")
        await t
        assert res2["ok"] is True and res2["already_in_shelf"] is True

    asyncio.run(scenario())
