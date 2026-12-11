import asyncio
import json
import time

from fastapi.testclient import TestClient

from qidian_bridge import parsers
from qidian_bridge.app import create_app
from qidian_bridge.config import Settings
from qidian_bridge.errors import BadRequest, Conflict, Forbidden, NotFound, NotLoggedIn
from qidian_bridge.relay import Relay


SUB_HTML = """
<html><body>
  <div class="account-balance">余额：<em id="j-balance">120</em> 起点币（赠币：15）</div>
  <div class="volume-list">
    <ul>
      <li>
        <input type="checkbox" class="chapter-checkbox" chapter-id="1001" chapter-price="12" checked="checked" />
        <a class="chapter-name">第一章 绯红</a>
        <span class="price">12起点币</span>
      </li>
      <li>
        <input type="checkbox" class="chapter-checkbox" chapter-id="1002" chapter-price="80" />
        <a class="chapter-name">第二章 昂贵番外</a>
        <span class="price">80起点币</span>
      </li>
      <li>
        <input type="checkbox" class="chapter-checkbox" chapter-id="1003" chapter-price="10" disabled="disabled" />
        <a class="chapter-name">第三章 已买章节</a>
        <span>已订阅</span>
      </li>
    </ul>
  </div>
  <label><input type="checkbox" id="autoSub" /> 自动订阅下一章</label>
</body></html>
"""


def make_relay(tmp_path=None, **kw):
    defaults = dict(
        token="secret-tok",
        min_nav_interval=0,
        job_timeout=5,
        enable_subscribe=True,
        subscribe_max_coins=50,
        subscribe_daily_max_coins=100,
        subscribe_quote_ttl=90.0,
        cache_dir=tmp_path,
    )
    defaults.update(kw)
    s = Settings(**defaults)
    rl = Relay(s)
    rl._touch_worker("w1")
    return s, rl


async def drive_once(rl: Relay, handler, *, worker_id: str = "w1"):
    for _ in range(200):
        j = rl.job
        if j and j.current is not None:
            picked = rl._pick_job_for(worker_id, j.current.get("url"))
            if picked:
                ok, payload, err = handler(picked["step"], picked["job_id"])
                rl.agent_result(picked["job_id"], ok, payload, err, worker_id=worker_id)
                return picked
        await asyncio.sleep(0.01)
    raise AssertionError("job was never scheduled")


def test_parse_and_merge_subscribe_quote():
    q = parsers.parse_subscribe_quote(SUB_HTML, "42", "1001")
    assert q["found"] is True
    assert q["already_subscribed"] is False
    assert q["chapter_title"] == "第一章 绯红"
    assert q["price"] == 12
    assert q["currency"] == "起点币"
    assert q["balance"] == 120
    assert q["gift_balance"] == 15
    assert q["auto_subscribe_checked"] is False

    bought = parsers.parse_subscribe_quote(SUB_HTML, "42", "1003")
    assert bought["found"] is True
    assert bought["already_subscribed"] is True

    # Conflicting HTML vs DOM price must fail closed instead of silently picking one
    conflict = parsers.merge_subscribe_quote(q, {"price": 15, "balance": 120})
    assert conflict["price"] is None
    assert conflict["price_conflict"] is True

    # Decimal non-integer coin strings must not be truncated
    bad_html = '<html><body><li><input class="chapter-checkbox" chapter-id="1" chapter-price="12.5" /></li></body></html>'
    bad_q = parsers.parse_subscribe_quote(bad_html, "42", "1")
    assert bad_q["price"] is None


async def test_subscribe_disabled_and_token_required_gates(tmp_path):
    _, rl_off = make_relay(tmp_path / "off", enable_subscribe=False)
    try:
        await rl_off.subscribe_quote("42", "1001")
        raise AssertionError("expected Forbidden")
    except Forbidden as e:
        assert e.code == "subscribe_disabled"
    st_off = rl_off.get_settings()["subscribe"]
    assert st_off["ready"] is False
    assert st_off["disabled_reason"] == "disabled"

    _, rl_notok = make_relay(tmp_path / "notok", enable_subscribe=True, token=None)
    try:
        await rl_notok.subscribe_quote("42", "1001")
        raise AssertionError("expected Forbidden")
    except Forbidden as e:
        assert e.code == "subscribe_token_required"
    st_notok = rl_notok.get_settings()["subscribe"]
    assert st_notok["ready"] is False
    assert st_notok["disabled_reason"] == "token_required"


async def test_quote_guardrails_caps_and_balance(tmp_path):
    _, rl = make_relay(tmp_path, subscribe_max_coins=50, subscribe_daily_max_coins=100)

    # Exceeds single-chapter cap (80 > 50)
    t_drv = asyncio.create_task(drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML}, None)))
    q_hi = await rl.subscribe_quote("42", "1002")
    await t_drv
    assert q_hi["status"] == "blocked"
    assert q_hi["can_confirm"] is False
    assert q_hi["block_code"] == "exceeds_max_coins"
    assert q_hi["quote_token"] is None

    # Insufficient balance reported by DOM
    t_drv = asyncio.create_task(
        drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML, "quote": {"price": 12, "balance": 5}}, None))
    )
    q_low = await rl.subscribe_quote("42", "1001")
    await t_drv
    assert q_low["status"] == "blocked"
    assert q_low["can_confirm"] is False
    assert q_low["block_code"] == "insufficient_balance"

    # Already subscribed chapter does not mint quote token and marks TOC cache
    rl._store(("toc", "42"), {"book_id": "42", "title": "诡秘", "volumes": [{"name": "VIP", "is_vip": True, "chapters": [{"chapter_id": "1003", "title": "第三章", "is_vip": True, "subscribed": False}]}]})
    t_drv = asyncio.create_task(drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML}, None)))
    q_done = await rl.subscribe_quote("42", "1003")
    await t_drv
    assert q_done["status"] == "already_subscribed"
    assert q_done["subscribed"] is True
    assert rl._cached(("toc", "42"), 3600)["volumes"][0]["chapters"][0]["subscribed"] is True


async def test_quote_confirm_idempotency_and_single_use(tmp_path):
    _, rl = make_relay(tmp_path)
    rl._store(("toc", "42"), {"book_id": "42", "title": "诡秘", "volumes": [{"name": "VIP", "is_vip": True, "chapters": [{"chapter_id": "1001", "title": "第一章", "is_vip": True, "subscribed": False}]}]})
    rl._store(("ch", "42", "1001"), {"locked": True})

    t_q = asyncio.create_task(drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML}, None)))
    q = await rl.subscribe_quote("42", "1001")
    await t_q
    assert q["status"] == "quoted"
    assert q["can_confirm"] is True
    tok = q["quote_token"]
    assert tok

    # Confirm executes once and persists ledger + updates TOC + clears chapter cache
    dispatched = []

    def on_confirm(step, jid):
        dispatched.append(step)
        return True, {"status": "confirmed", "message": "ok"}, None

    t_c = asyncio.create_task(drive_once(rl, on_confirm))
    res = await rl.subscribe_confirm("42", "1001", tok, "idem_key_0001")
    await t_c
    assert res["status"] == "confirmed"
    assert res["subscribed"] is True
    assert res["charged_coins"] == 12
    assert res["replayed"] is False
    assert len(dispatched) == 1
    assert dispatched[0]["expected_price"] == 12
    assert rl._cached(("toc", "42"), 3600)["volumes"][0]["chapters"][0]["subscribed"] is True
    assert rl._cached(("ch", "42", "1001"), 3600) is None
    assert rl.subscribe_status()["daily_spent"] == 12

    # Replay with SAME idempotency_key returns saved tx WITHOUT dispatching again
    replay = await rl.subscribe_confirm("42", "1001", tok, "idem_key_0001")
    assert replay["replayed"] is True
    assert replay["tx_id"] == res["tx_id"]
    assert len(dispatched) == 1

    # Reusing same idempotency_key for another chapter raises Conflict
    try:
        await rl.subscribe_confirm("42", "1002", tok, "idem_key_0001")
        raise AssertionError("expected Conflict")
    except Conflict as e:
        assert e.code == "idempotency_conflict"

    # Reusing consumed quote_token with a NEW idempotency_key fails with quote_expired
    try:
        await rl.subscribe_confirm("42", "1001", tok, "idem_key_0002")
        raise AssertionError("expected Conflict")
    except Conflict as e:
        assert e.code == "quote_expired"

    # Ledger survives restart
    _, rl2 = make_relay(tmp_path)
    assert rl2.subscribe_status()["daily_spent"] == 12
    assert rl2.subscribe_history(5)["items"][0]["tx_id"] == res["tx_id"]


async def test_no_failover_and_reject_foreign_worker_on_confirm(tmp_path):
    _, rl = make_relay(tmp_path, job_timeout=5)
    rl._touch_worker("w2")
    t_q = asyncio.create_task(drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML}, None), worker_id="w1"))
    q = await rl.subscribe_quote("42", "1001")
    await t_q

    confirm_task = asyncio.create_task(rl.subscribe_confirm("42", "1001", q["quote_token"], "idem_nofail_1"))
    for _ in range(100):
        if rl.job and rl.job.current:
            break
        await asyncio.sleep(0.01)
    assert rl.job is not None
    picked_w1 = rl._pick_job_for("w1", rl.job.current["url"])
    assert picked_w1 is not None
    # Simulate > 25s idle on w1: w2 MUST NOT steal the confirm job
    rl.job.last_worker_activity = time.time() - 60
    assert rl._pick_job_for("w2", rl.job.current["url"]) is None

    # Foreign worker result MUST be ignored
    rl.agent_result(picked_w1["job_id"], True, {"status": "confirmed"}, None, worker_id="w2")
    assert not confirm_task.done()

    # Original worker completes with aborted price change
    rl.agent_result(
        picked_w1["job_id"],
        True,
        {"status": "price_changed", "aborted_before_click": True, "message": "价格变为 15 起点币"},
        None,
        worker_id="w1",
    )
    res = await confirm_task
    assert res["status"] == "failed"
    assert res["reason"] == "price_changed"
    assert rl.subscribe_status()["daily_spent"] == 0


async def test_timeout_unknown_blocks_until_reconciled(tmp_path):
    _, rl = make_relay(tmp_path, job_timeout=0.25)
    t_q = asyncio.create_task(drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML}, None)))
    q = await rl.subscribe_quote("42", "1001")
    await t_q

    # Let confirm time out with no result posted
    res = await rl.subscribe_confirm("42", "1001", q["quote_token"], "idem_timeout_1")
    assert res["status"] == "unknown"
    assert rl.subscribe_status()["daily_pending"] == 12
    assert rl.subscribe_status()["daily_remaining"] == 88

    # Subsequent quote on the same chapter is blocked with reconcile_required
    try:
        await rl.subscribe_quote("42", "1001")
        raise AssertionError("expected Conflict")
    except Conflict as e:
        assert e.code == "reconcile_required"
        assert e.details["tx_id"] == res["tx_id"]

    # Reconcile shows still unsubscribed -> unlocks fresh quotes & releases daily_pending
    t_r1 = asyncio.create_task(drive_once(rl, lambda s, jid: (True, {"html": SUB_HTML}, None)))
    rec1 = await rl.subscribe_reconcile("42", "1001", tx_id=res["tx_id"])
    await t_r1
    assert rec1["status"] == "unsubscribed"
    assert rec1["subscribed"] is False
    assert rl.subscribe_status()["daily_pending"] == 0

    # New quote -> needs_browser_action -> reconcile finds chapter subscribed
    rl2_s, rl2 = make_relay(tmp_path, job_timeout=5)
    t_q2 = asyncio.create_task(drive_once(rl2, lambda s, jid: (True, {"html": SUB_HTML}, None)))
    q2 = await rl2.subscribe_quote("42", "1001")
    await t_q2

    t_c2 = asyncio.create_task(
        drive_once(rl2, lambda s, jid: (True, {"status": "needs_browser_action", "reason": "sms_verify", "message": "需短信验证"}, None))
    )
    res2 = await rl2.subscribe_confirm("42", "1001", q2["quote_token"], "idem_verify_2")
    await t_c2
    assert res2["status"] == "needs_browser_action"
    assert rl2.subscribe_status()["unresolved_count"] == 1

    bought_html = SUB_HTML.replace('chapter-id="1001" chapter-price="12" checked="checked"', 'chapter-id="1001" chapter-price="12" disabled="disabled"')
    t_r2 = asyncio.create_task(drive_once(rl2, lambda s, jid: (True, {"html": bought_html}, None)))
    rec2 = await rl2.subscribe_reconcile("42", "1001", tx_id=res2["tx_id"])
    await t_r2
    assert rec2["status"] == "confirmed"
    assert rec2["subscribed"] is True
    assert rl2.subscribe_status()["daily_spent"] == 12
    assert rl2.subscribe_status()["unresolved_count"] == 0


def test_dispatched_tx_becomes_unknown_on_restart(tmp_path):
    ledger_path = tmp_path / "subscribe_ledger.json"
    ledger_path.write_text(
        json.dumps([
            {
                "tx_id": "sub_crash01",
                "idempotency_key": "idem_crash_01",
                "book_id": "42",
                "chapter_id": "1001",
                "expected_price": 12,
                "charged_coins": 0,
                "currency": "起点币",
                "status": "DISPATCHED",
                "day": time.strftime("%Y-%m-%d", time.localtime()),
            }
        ]),
        encoding="utf-8",
    )
    _, rl = make_relay(tmp_path)
    item = rl.subscribe_history(5)["items"][0]
    assert item["status"] == "UNKNOWN"
    assert item["reason"] == "bridge_restarted_while_dispatched"


def test_http_endpoints_and_error_details(tmp_path):
    s, rl = make_relay(tmp_path, enable_subscribe=False)
    client = TestClient(create_app(s, rl))
    r_h = client.get("/health", headers={"X-Token": "secret-tok"})
    assert r_h.status_code == 200
    assert r_h.json()["subscribe_enabled"] is False
    assert r_h.json()["subscribe_ready"] is False

    r_q = client.post("/books/42/chapters/1001/subscribe/quote", headers={"X-Token": "secret-tok"})
    assert r_q.status_code == 403
    assert r_q.json()["error"] == "subscribe_disabled"

    # Bad idempotency key validation when enabled
    s2, rl2 = make_relay(tmp_path / "on", enable_subscribe=True)
    client2 = TestClient(create_app(s2, rl2))
    r_bad = client2.post(
        "/books/42/chapters/1001/subscribe/confirm",
        headers={"X-Token": "secret-tok"},
        json={"quote_token": "abc", "idempotency_key": "short"},
    )
    assert r_bad.status_code == 400

    r_led = client2.get("/subscribe/ledger?limit=5", headers={"X-Token": "secret-tok"})
    assert r_led.status_code == 200
    assert r_led.json()["subscribe"]["ready"] is True
    assert r_led.json()["items"] == []
