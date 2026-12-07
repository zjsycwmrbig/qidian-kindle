from qidian_bridge import parsers

CHAPTER = """<html><body><main><h1>第1章 测试</h1>
<p><span class="content-text" data-count="3" data-index="1">第一段文字。</span><span class="review" data-index="1">3</span></p>
<p><span class="content-text" data-count="0" data-index="2">第二段文字。</span></p>
<a href="//www.qidian.com/chapter/11111/222222/">上一章</a>
<a href="//www.qidian.com/chapter/11111/333333/">下一章</a>
</main></body></html>"""

LOCKED = "<html><body><main><h1>t</h1><p><span class='content-text' data-index='1'>试读</span></p><div>这是VIP章节 需要订阅后才能阅读</div></main></body></html>"

TOC = """<div id="r"><div class="catalog-volume"><div class="volume-header"><h3 class="volume-name">正文卷 <span class="vip">VIP</span></h3></div>
<ul class="volume-chapters"><li class="chapter-item"><a class="chapter-name" data-cid="//www.qidian.com/chapter/90000/10000/" href="//www.qidian.com/chapter/90000/10000/">第一章</a></li>
<li class="chapter-item"><a class="chapter-name" data-cid="10100" href="//www.qidian.com/chapter/90000/10100/">第二章</a></li></ul></div>
<div class="catalog-volume"><div class="volume-header"><h3 class="volume-name">免费卷 <span class="free">免费</span></h3></div>
<ul class="volume-chapters"><li class="chapter-item"><a class="chapter-name" href="//www.qidian.com/chapter/90000/50000/">序</a></li></ul></div></div>"""

SUB = """<ul><li><input class="chapter-checkbox" chapter-id="10000" disabled="disabled"><label><strong>已订阅</strong></label></li>
<li><input class="chapter-checkbox" chapter-id="10100" chapter-price="5"><label>未订阅</label></li></ul>"""


def test_chapter():
    ch = parsers.parse_chapter(CHAPTER)
    assert ch["title"] == "第1章 测试"
    assert [p["index"] for p in ch["paragraphs"]] == [1, 2]
    assert ch["paragraphs"][0]["review_count"] == 3
    assert ch["prev_chapter_id"] == "222222" and ch["next_chapter_id"] == "333333"
    assert not ch["locked"]


def test_locked():
    assert parsers.parse_chapter(LOCKED)["locked"]


def test_toc_and_subscriptions():
    toc = parsers.parse_toc(TOC)
    assert [v["is_vip"] for v in toc["volumes"]] == [True, False]
    assert toc["volumes"][1]["chapters"][0]["chapter_id"] == "50000"
    bought = parsers.parse_subscribed_ids(SUB)
    assert bought == {"10000"}
    toc = parsers.merge_subscriptions(toc, bought)
    subs = {c["chapter_id"]: c["subscribed"] for v in toc["volumes"] for c in v["chapters"]}
    assert subs == {"10000": True, "10100": False, "50000": True}


def test_shelf():
    books = parsers.parse_shelf({"data": {"listInfo": [
        {"bid": 1, "bName": "书", "bAuth": "作者", "cidLast": 5, "cnameLast": "末章", "readCid": 3, "readCname": "三", "isVip": 1}]}})
    assert books[0]["book_id"] == "1" and books[0]["read_chapter_id"] == "3" and books[0]["is_vip"]


def test_reviews():
    sm = parsers.parse_review_summary({"data": {"list": [
        {"segmentId": -1, "reviewNum": 2, "isHotSegment": 0},
        {"segmentId": 9, "reviewNum": 15, "isHotSegment": 0},
        {"segmentId": 12, "reviewNum": 4, "isHotSegment": 1},
    ]}})
    assert sm[-1]["count"] == 2 and sm[12]["is_hot"] is True
    assert parsers.filter_segments(sm, "hot", 10) == [12]
    assert parsers.filter_segments(sm, "count", 10) == [9]
    assert parsers.filter_segments(sm, "hot_or_count", 10) == [9, 12]
    r = parsers.parse_review_list({"data": {"total": 1, "list": [{"reviewId": 7, "nickName": "u", "content": "好", "createTimestamp": 1700000000, "likeCount": 2}]}}, 9, 1)
    assert r["comments"][0]["user"] == "u" and r["total"] == 1 and not r["has_more"]


def test_jsonp():
    assert parsers.parse_jsonp('jQuery123({"code":0,"data":{"a":1}});')["data"]["a"] == 1
