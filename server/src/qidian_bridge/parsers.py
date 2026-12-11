"""Pure HTML/JSON parsers for qidian pages. No browser dependency -> unit-testable."""
from __future__ import annotations

import json
import re
from datetime import datetime
from typing import Any
from urllib.parse import urlparse

from lxml import html as lhtml


def _text(el) -> str:
    return re.sub(r"\s+", " ", el.text_content()).strip() if el is not None else ""


def _id_from_href(href: str, pos: int) -> str | None:
    m = re.findall(r"/(\d{4,})", href or "")
    return m[pos] if len(m) > pos else None


def parse_chapter(doc_html: str) -> dict[str, Any]:
    """Parse `/chapter/<book>/<chapter>/` SSR HTML."""
    root = lhtml.fromstring(doc_html)
    h1s = root.xpath("//main//h1") or root.xpath("//h1")
    title = ""
    if h1s:
        # Exclude embedded chapter-comment count badge spans inside <h1> (e.g. <span>104</span>)
        h1_el = h1s[0]
        parts = []
        if h1_el.text:
            parts.append(h1_el.text)
        for child in h1_el:
            cls = child.get("class") or ""
            ct = _text(child)
            if "review" in cls or re.fullmatch(r"\d+\+?", ct):
                if child.tail:
                    parts.append(child.tail)
                continue
            parts.append(ct)
            if child.tail:
                parts.append(child.tail)
        title = re.sub(r"\s+", " ", "".join(parts)).strip() or _text(h1_el)
    paragraphs: list[dict[str, Any]] = []
    for i, p in enumerate(root.xpath("//main//p"), start=1):
        span = p.xpath('.//span[contains(@class,"content-text")]')
        if span:
            s = span[0]
            idx = s.get("data-index")
            try:
                index = int(idx) if idx is not None else i
            except ValueError:
                index = i
            try:
                count = int(s.get("data-count") or 0)
            except ValueError:
                count = 0
            text = _text(s)
        else:
            idx = p.get("data-index")
            try:
                index = int(idx) if idx is not None else i
            except ValueError:
                index = i
            try:
                count = int(p.get("data-count") or 0)
            except ValueError:
                count = 0
            # Exclude embedded review-count badge spans inside <p class="content-text">
            parts = []
            if p.text:
                parts.append(p.text)
            for child in p:
                cls = child.get("class") or ""
                if "review" in cls.split():
                    if child.tail:
                        parts.append(child.tail)
                    continue
                parts.append(child.text_content())
                if child.tail:
                    parts.append(child.tail)
            text = re.sub(r"\s+", " ", "".join(parts)).strip()
        if text:
            paragraphs.append({"index": index, "text": text, "review_count": count})
    body = root.text_content()
    locked = "这是VIP章节" in body and "需要订阅" in body
    prev_id = next_id = None
    for a in root.xpath("//a[@href]"):
        label = _text(a)
        href = a.get("href")
        if label in ("上一章", "上一章节") and prev_id is None:
            prev_id = _id_from_href(href, 1)
        elif label in ("下一章", "下一章节") and next_id is None:
            next_id = _id_from_href(href, 1)
    return {
        "title": title,
        "paragraphs": paragraphs,
        "locked": locked,
        "prev_chapter_id": prev_id,
        "next_chapter_id": next_id,
    }


def parse_unicode_range(spec: str) -> list[tuple[int, int]]:
    """Parse CSS unicode-range (e.g. 'U+4E00-9FA5, U+3400-4DB5') into inclusive (lo, hi) tuples."""
    ranges: list[tuple[int, int]] = []
    for part in str(spec or "").split(","):
        tok = part.strip()
        if not tok:
            continue
        m = re.fullmatch(r"U\+([0-9A-Fa-f?]+)(?:-([0-9A-Fa-f]+))?", tok)
        if not m:
            continue
        start_s, end_s = m.group(1), m.group(2)
        if "?" in start_s:
            lo = int(start_s.replace("?", "0"), 16)
            hi = int(start_s.replace("?", "F"), 16)
            ranges.append((lo, hi))
        elif end_s:
            ranges.append((int(start_s, 16), int(end_s, 16)))
        else:
            v = int(start_s, 16)
            ranges.append((v, v))
    return ranges


def _xml_escape(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def wrap_paragraph_with_font_spans(text: str, fonts: list[dict[str, Any]]) -> str:
    """Wrap runs of characters matching each chapter font's unicode-range in <span class="qd-f{i}">.

    CREngine ignores CSS `unicode-range` and does not fall through multi-family embedded font
    lists per glyph, so tagging each character run with its explicit font class ensures every
    obfuscated glyph binds to the exact @font-face font while punctuation & badges keep the
    reader's normal font.
    """
    if not text:
        return ""
    if not fonts:
        return _xml_escape(text)
    default_cjk = [(0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xE000, 0xFAFF)]
    compiled: list[tuple[int, list[tuple[int, int]]]] = []
    for idx, f in enumerate(fonts):
        ur = parse_unicode_range(f.get("unicode_range") or "")
        compiled.append((idx, ur if ur else default_cjk))

    def match_font(cp: int) -> int | None:
        for idx, rngs in compiled:
            for lo, hi in rngs:
                if lo <= cp <= hi:
                    return idx
        return None

    parts: list[str] = []
    cur_idx: int | None = None
    buf: list[str] = []

    def flush() -> None:
        if not buf:
            return
        escaped = _xml_escape("".join(buf))
        if cur_idx is None:
            parts.append(escaped)
        else:
            parts.append(f'<span class="qd-f{cur_idx}">{escaped}</span>')
        buf.clear()

    for ch in text:
        idx = match_font(ord(ch))
        if idx != cur_idx:
            flush()
            cur_idx = idx
        buf.append(ch)
    flush()
    return "".join(parts)


def parse_toc(doc_html: str) -> dict[str, Any]:
    """Parse `/book/<id>/` catalog (SSR)."""
    root = lhtml.fromstring(doc_html)
    title = _text(root.find(".//h1"))
    volumes = []
    for vol in root.xpath('//*[contains(@class,"catalog-volume")]'):
        name_el = vol.xpath('.//h3[contains(@class,"volume-name")]')
        name = _text(name_el[0]) if name_el else ""
        head = _text(vol.xpath('.//*[contains(@class,"volume-header")]')[0]) if vol.xpath('.//*[contains(@class,"volume-header")]') else name
        is_vip = bool(vol.xpath('.//*[contains(@class,"volume-header")]//span[contains(@class,"vip")]'))
        # strip trailing "免费"/"VIP" tag text from the name
        name = re.sub(r"\s*(免费|VIP)\s*$", "", name or head).strip()
        chapters = []
        for a in vol.xpath('.//li[contains(@class,"chapter-item")]//a[contains(@class,"chapter-name")]'):
            raw_cid = (a.get("data-cid") or "").strip()
            cid = raw_cid if raw_cid.isdigit() else (_id_from_href(raw_cid, 1) or _id_from_href(a.get("href"), 1))
            if not cid:
                continue
            chapters.append({
                "chapter_id": cid,
                "title": _text(a),
                "is_vip": is_vip,
                "subscribed": not is_vip,  # refined by merge_subscriptions()
            })
        if chapters:
            volumes.append({"name": name, "is_vip": is_vip, "chapters": chapters})
    return {"title": title, "volumes": volumes}


def parse_subscribed_ids(doc_html: str) -> set[str]:
    """Parse `book.qidian.com/subscribe/<id>`: ids of already-bought VIP chapters."""
    root = lhtml.fromstring(doc_html)
    bought: set[str] = set()
    for inp in root.xpath('//input[contains(@class,"chapter-checkbox")][@chapter-id]'):
        li = inp.getparent()
        while li is not None and li.tag != "li":
            li = li.getparent()
        scope = li if li is not None else inp.getparent()
        if inp.get("disabled") is not None or "已订阅" in (scope.text_content() if scope is not None else ""):
            bought.add(inp.get("chapter-id"))
    return bought


def merge_subscriptions(toc: dict[str, Any], bought: set[str]) -> dict[str, Any]:
    for vol in toc["volumes"]:
        for ch in vol["chapters"]:
            ch["subscribed"] = (not ch["is_vip"]) or ch["chapter_id"] in bought
    return toc


def parse_shelf(payload: dict[str, Any]) -> list[dict[str, Any]]:
    """Normalise `/webcommon/bookshelf/booklist` JSON."""
    items = (payload.get("data") or {}).get("listInfo") or []
    out = []
    for b in items:
        out.append({
            "book_id": str(b.get("bid") or b.get("cbid") or ""),
            "title": b.get("bName") or "",
            "author": b.get("bAuth") or "",
            "category": b.get("cateName") or "",
            "latest_chapter": b.get("cnameLast") or b.get("lastVUCname") or "",
            "latest_chapter_id": str(b.get("cidLast") or b.get("lastVUCid") or "") or None,
            "read_chapter": b.get("readCname") or None,
            "read_chapter_id": str(b.get("readCid")) if b.get("readCid") else None,
            "is_vip": bool(b.get("isVip")),
        })
    return [b for b in out if b["book_id"]]


def parse_shelf_html(doc_html: str) -> list[dict[str, Any]]:
    """Fallback: parse the SSR table on `my.qidian.com/bookcase/`."""
    root = lhtml.fromstring(doc_html)
    out = []
    for tr in root.xpath('//*[@id="shelfTable"]//tr[.//a[@data-bid]]'):
        a = tr.xpath('.//a[@data-bid]')[0]
        c = tr.xpath('.//a[@data-cid]')
        tds = tr.xpath('./td')
        out.append({
            "book_id": a.get("data-bid"), "title": _text(a),
            "author": _text(tds[4]) if len(tds) > 4 else "", "category": "",
            "latest_chapter": _text(c[0]) if c else "",
            "latest_chapter_id": c[0].get("data-cid") if c else None,
            "read_chapter": None, "read_chapter_id": None, "is_vip": False,
        })
    return out


def parse_review_summary(payload: dict[str, Any]) -> dict[int, dict[str, Any]]:
    data = payload.get("data") or {}
    out: dict[int, dict[str, Any]] = {}
    for i in data.get("list") or []:
        seg = int(i["segmentId"])
        out[seg] = {
            "count": int(i.get("reviewNum") or 0),
            "is_hot": bool(i.get("isHotSegment") or i.get("isHotComment")),
        }
    return out


def filter_segments(summary: dict[int, dict[str, Any]], mode: str = "hot_or_count", min_count: int = 10) -> list[int]:
    """Select segment IDs to cache based on hot flag and/or comment count threshold."""
    if mode == "none":
        return []
    picked: list[tuple[int, int]] = []
    for seg, info in summary.items():
        cnt = int(info.get("count") or 0)
        hot = bool(info.get("is_hot"))
        if cnt <= 0:
            continue
        ok = (
            mode == "all"
            or (mode == "hot" and hot)
            or (mode == "count" and cnt >= min_count)
            or (mode == "hot_or_count" and (hot or cnt >= min_count))
        )
        if ok:
            picked.append((seg, cnt))
    # Chapter comments (-1) first, then highest count first
    picked.sort(key=lambda x: (0 if x[0] == -1 else 1, -x[1]))
    return [seg for seg, _ in picked]


def _fmt_time(ts: Any, fallback: Any) -> str:
    try:
        t = int(ts)
        if t > 10**12:
            t //= 1000
        return datetime.fromtimestamp(t).strftime("%Y-%m-%d %H:%M")
    except (TypeError, ValueError):
        return str(fallback or "")


def parse_review_list(payload: dict[str, Any], segment: int, page: int) -> dict[str, Any]:
    data = payload.get("data") or {}
    comments = []
    for c in data.get("list") or []:
        comments.append({
            "id": str(c.get("reviewId")),
            "root_id": str(c.get("rootReviewId") or c.get("reviewId")),
            "level": int(c.get("level") or 1),
            "user": c.get("nickName") or "",
            "content": c.get("content") or "",
            "quote": c.get("quoteContent") or None,
            "likes": int(c.get("likeCount") or 0),
            "reply_count": int(c.get("rootReviewReplyCount") or 0),
            "ip": c.get("ipAddress") or None,
            "time": _fmt_time(c.get("createTimestamp"), c.get("createTime")),
        })
    total = int(data.get("total") or len(comments))
    return {
        "segment": segment,
        "page": page,
        "total": total,
        "has_more": (not bool(data.get("isEnd", True))) if "isEnd" in data else page * 20 < total,
        "comments": comments,
    }


def parse_reply_list(payload: dict[str, Any], root_id: str, page: int) -> dict[str, Any]:
    data = payload.get("data") or {}
    raw_rows = (
        data.get("list")
        or data.get("replyList")
        or data.get("quoteReviewList")
        or data.get("subList")
        or []
    )
    replies = []
    for c in raw_rows:
        if not isinstance(c, dict):
            continue
        rid = c.get("reviewId") or c.get("replyId") or c.get("id") or ""
        reply_to = (
            c.get("replyNickName")
            or c.get("toNickName")
            or c.get("replyToNickName")
            or c.get("quoteNickName")
            or c.get("quoteUserName")
            or None
        )
        replies.append({
            "id": str(rid),
            "root_id": str(c.get("rootReviewId") or root_id),
            "user": c.get("nickName") or c.get("userName") or "",
            "reply_to": reply_to,
            "content": c.get("content") or "",
            "quote": c.get("quoteContent") or None,
            "likes": int(c.get("likeCount") or 0),
            "reply_count": 0,
            "ip": c.get("ipAddress") or None,
            "time": _fmt_time(c.get("createTimestamp"), c.get("createTime")),
        })
    total = int(data.get("total") or data.get("replyCount") or data.get("totalCount") or len(replies))
    if "isEnd" in data:
        has_more = not bool(data.get("isEnd"))
    elif "hasMore" in data:
        has_more = bool(data.get("hasMore"))
    else:
        has_more = bool(replies) and (page * max(20, len(replies)) < total)
    return {
        "root_id": str(root_id),
        "page": page,
        "total": total,
        "has_more": has_more,
        "comments": replies,
    }


def parse_jsonp(text: str) -> dict[str, Any]:
    m = re.search(r"\((\{.*\})\)\s*;?\s*$", text, re.S)
    if not m:
        raise ValueError("not jsonp")
    return json.loads(m.group(1))


# ------------------------------------------------------------ bookstore & detail
STORE_CHANNELS: tuple[dict[str, str], ...] = (
    {"id": "hotsales", "label": "畅销", "title": "畅销榜", "path": "/rank/hotsales/"},
    {"id": "yuepiao", "label": "月票", "title": "月票榜", "path": "/rank/yuepiao/"},
    {"id": "readindex", "label": "阅读", "title": "阅读指数榜", "path": "/rank/readindex/"},
    {"id": "recom", "label": "推荐", "title": "推荐票榜", "path": "/rank/recom/"},
    {"id": "finish", "label": "完本", "title": "完本精选", "path": "/finish/"},
    {"id": "home", "label": "首页", "title": "首页推荐", "path": "/"},
)
STORE_CHANNEL_MAP: dict[str, dict[str, str]] = {c["id"]: c for c in STORE_CHANNELS}
_ALLOWED_COVER_HOSTS = ("yuewen.com", "qpic.cn", "qidian.com")
_PUA_RE = re.compile(r"[\uE000-\uF8FF\U000F0000-\U000FFFFD\U00100000-\U0010FFFD]")
_BOOK_HREF_RE = re.compile(r"/book/(\d{4,20})(?:/|\?|#|$)")
_CHAPTER_HREF_RE = re.compile(r"/chapter/\d+/(\d{4,20})(?:/|\?|#|$)")
_WORDS_RE = re.compile(r"\d+(?:\.\d+)?\s*[万亿]?字")
_STATUS_RE = re.compile(r"连载中?|完本|已完结|完结")
_SKIP_ANCHOR_TITLES = frozenset({"书籍详情", "立即阅读", "免费试读", "加入书架", "已在书架", "查看详情", "点击阅读"})


def default_cover_url(book_id: str) -> str:
    return f"https://bookcover.yuewen.com/qdbimg/349573/{book_id}/180"


def normalize_cover_url(raw: str | None) -> str | None:
    if not raw or not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s or s.lower().startswith(("data:", "javascript:", "blob:")):
        return None
    if re.search(r"(?:spacer|blank|placeholder|loading)\.(?:gif|png|jpe?g|webp)(?:$|\?)", s, re.I):
        return None
    if s.startswith("//"):
        s = "https:" + s
    try:
        parsed = urlparse(s)
    except ValueError:
        return None
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        return None
    host = parsed.hostname.lower()
    if not any(host == h or host.endswith("." + h) for h in _ALLOWED_COVER_HOSTS):
        return None
    return s


def clean_public_text(raw: Any, max_len: int = 0) -> str:
    if raw is None:
        return ""
    s = _PUA_RE.sub("", str(raw))
    s = re.sub(r"\s+", " ", s).strip()
    return s[:max_len] if max_len > 0 else s


def _normalize_status(raw: Any) -> str:
    s = clean_public_text(raw, 16)
    m = _STATUS_RE.search(s)
    if not m:
        return ""
    return "完本" if m.group(0).startswith(("完", "已完")) else "连载"


def _extract_words(raw: Any) -> str:
    s = clean_public_text(raw, 80)
    m = _WORDS_RE.search(s)
    return re.sub(r"\s+", "", m.group(0)) if m else ""


def _pick_img_url(el) -> str | None:
    if el is None:
        return None
    for attr in ("data-original", "data-src", "data-lazy", "src"):
        url = normalize_cover_url(el.get(attr))
        if url:
            return url
    return None


def _parse_pagination(root, page: int) -> tuple[int, bool]:
    p = max(1, int(page or 1))
    total = p
    has_more = False
    pagers = root.xpath('//*[@id="page-container"] | //*[contains(@class,"pagination")] | //*[@data-pagemax or @data-totalpage]')
    for pager in pagers:
        for attr in ("data-pagemax", "data-totalpage"):
            raw = (pager.get(attr) or "").strip()
            if raw.isdigit() and int(raw) >= 1:
                total = max(total, min(20, int(raw)))
        for node in pager.xpath(".//a | .//button | .//span | .//li"):
            txt = clean_public_text(_text(node), 16)
            cls = (node.get("class") or "").lower()
            disabled = ("disabled" in cls) or ("disable" in cls) or (node.get("disabled") is not None)
            if txt.isdigit():
                n = int(txt)
                if 1 <= n <= 100:
                    total = max(total, min(20, n))
            elif any(tok in txt for tok in ("下一页", "下页", "›", "»")) and not disabled:
                has_more = True
        if pager.xpath('.//*[contains(@class,"lbf-pagination-next") and not(contains(@class,"disabled"))]'):
            has_more = True
    if total > p:
        has_more = True
    return total, has_more


def normalize_store_book(item: dict[str, Any], default_rank: int | None = None) -> dict[str, Any] | None:
    if not isinstance(item, dict):
        return None
    bid = str(item.get("book_id") or "").strip()
    if not re.fullmatch(r"\d{4,20}", bid):
        return None
    title = clean_public_text(item.get("title"), 80)
    if not title or title in _SKIP_ANCHOR_TITLES:
        return None
    raw_rank = item.get("rank")
    rank: int | None = None
    if isinstance(raw_rank, int) and not isinstance(raw_rank, bool) and raw_rank >= 1:
        rank = raw_rank
    elif isinstance(raw_rank, str) and raw_rank.strip().isdigit() and int(raw_rank.strip()) >= 1:
        rank = int(raw_rank.strip())
    elif default_rank is not None and default_rank >= 1:
        rank = default_rank
    latest_cid_raw = str(item.get("latest_chapter_id") or "").strip()
    latest_cid = latest_cid_raw if re.fullmatch(r"\d{4,20}", latest_cid_raw) else None
    latest_ch = re.sub(r"^最新更新\s*", "", clean_public_text(item.get("latest_chapter"), 80))
    cover = normalize_cover_url(item.get("cover_url")) or default_cover_url(bid)
    return {
        "book_id": bid,
        "title": title,
        "author": re.sub(r"\s*著$", "", clean_public_text(item.get("author"), 40)),
        "category": clean_public_text(item.get("category"), 24),
        "sub_category": clean_public_text(item.get("sub_category"), 24),
        "status": _normalize_status(item.get("status")),
        "words": _extract_words(item.get("words")),
        "intro": clean_public_text(item.get("intro"), 260),
        "latest_chapter": latest_ch,
        "latest_chapter_id": latest_cid,
        "latest_update": clean_public_text(item.get("latest_update"), 32),
        "cover_url": cover,
        "rank": rank,
        "is_vip": bool(item.get("is_vip")),
        "in_shelf": bool(item.get("in_shelf")),
    }


def _merge_book_fields(base: dict[str, Any], extra: dict[str, Any]) -> dict[str, Any]:
    out = dict(base)
    default_cov = default_cover_url(out["book_id"])
    for field in ("title", "author", "category", "sub_category", "status", "words", "latest_chapter", "latest_chapter_id", "latest_update"):
        if not out.get(field) and extra.get(field):
            out[field] = extra[field]
    if len(str(extra.get("intro") or "")) > len(str(out.get("intro") or "")):
        out["intro"] = extra["intro"]
    if (not out.get("cover_url") or out.get("cover_url") == default_cov) and extra.get("cover_url"):
        out["cover_url"] = extra["cover_url"]
    if out.get("rank") is None and extra.get("rank") is not None:
        out["rank"] = extra["rank"]
    out["is_vip"] = bool(out.get("is_vip") or extra.get("is_vip"))
    out["in_shelf"] = bool(out.get("in_shelf") or extra.get("in_shelf"))
    return out


def merge_store_books(
    primary: list[dict[str, Any]],
    secondary: list[dict[str, Any]],
    *,
    is_rank: bool = False,
    page: int = 1,
    limit: int = 60,
) -> list[dict[str, Any]]:
    base_rank = (max(1, int(page or 1)) - 1) * 20
    ordered: list[dict[str, Any]] = []
    index_by_id: dict[str, int] = {}
    for source in (primary or [], secondary or []):
        for raw in source:
            default_r = (base_rank + len(ordered) + 1) if is_rank else None
            rec = normalize_store_book(raw, default_rank=default_r)
            if not rec:
                continue
            bid = rec["book_id"]
            if bid in index_by_id:
                idx = index_by_id[bid]
                ordered[idx] = _merge_book_fields(ordered[idx], rec)
            elif len(ordered) < limit:
                index_by_id[bid] = len(ordered)
                ordered.append(rec)
    return ordered


def parse_store_page(doc_html: str, channel: str = "hotsales", page: int = 1) -> dict[str, Any]:
    """Parse Qidian ranking, finish, home, or search result HTML into normalized bookstore cards."""
    p = max(1, int(page or 1))
    ch = (channel or "hotsales").strip().lower()
    if not doc_html or not doc_html.strip():
        return {"books": [], "page": p, "total_pages": 1 if ch == "home" else p, "has_more": False}
    try:
        root = lhtml.fromstring(doc_html)
    except Exception:  # noqa: BLE001
        return {"books": [], "page": p, "total_pages": 1 if ch == "home" else p, "has_more": False}

    is_rank = ch in ("hotsales", "yuepiao", "readindex", "recom")
    card_xpaths = (
        '//*[contains(@class,"rank-view-list")]//*[contains(@class,"book-img-text")]/ul/li',
        '//*[@id="result-list"]//*[contains(@class,"book-img-text")]/ul/li',
        '//*[contains(@class,"book-img-text")]/ul/li',
        '//*[contains(@class,"all-img-list")]/li',
        '//li[@data-rid]',
        '//*[contains(@class,"res-book-item")]',
        '//*[contains(@class,"book-list-item")]',
        '//*[contains(@class,"rank-list")]//*[contains(@class,"book-list")]//li',
    )
    raw_items: list[dict[str, Any]] = []
    seen: set[str] = set()

    def parse_card(el) -> dict[str, Any] | None:
        bid = None
        title = ""
        for lxp in (
            './/h2//a[contains(@href,"/book/")]',
            './/h3//a[contains(@href,"/book/")]',
            './/h4//a[contains(@href,"/book/")]',
            './/*[contains(@class,"book-mid-info")]//a[contains(@href,"/book/")]',
            './/a[contains(@href,"/book/")]',
        ):
            for a in el.xpath(lxp):
                m = _BOOK_HREF_RE.search(a.get("href") or "")
                if not m:
                    continue
                cand = clean_public_text(a.get("title") or _text(a), 80)
                if cand and cand not in _SKIP_ANCHOR_TITLES:
                    bid = m.group(1)
                    title = cand
                    break
            if bid:
                break
        if not bid or bid in seen:
            return None

        author = ""
        for axp in (
            './/a[contains(@class,"name")]',
            './/*[contains(@class,"author")]//a[contains(@href,"author")]',
            './/*[contains(@class,"author")]//a',
        ):
            ah = el.xpath(axp)
            if ah:
                author = clean_public_text(_text(ah[0]), 40)
                if author:
                    break
        cat_hits = el.xpath('.//*[contains(@class,"author")]//a[contains(@href,"chanId") or contains(@href,"all") or contains(@class,"go-sub-type")] | .//*[contains(@class,"book-mid-info")]//*[contains(@class,"author")]//a')
        cats: list[str] = []
        for a in cat_hits:
            ct = clean_public_text(_text(a), 24)
            if ct and ct != author and ct not in cats and ct not in ("连载", "连载中", "完本", "完结", "签约", "VIP"):
                cats.append(ct)
        meta_nodes = el.xpath('.//*[contains(@class,"author")] | .//*[contains(@class,"book-meta")] | .//*[contains(@class,"state")] | .//*[contains(@class,"tag")]')
        meta_text = " ".join(_text(n) for n in meta_nodes)
        el_txt = _text(el)
        words_nodes = el.xpath('.//*[contains(@class,"total")] | .//*[contains(@class,"book-right-info")] | .//*[contains(@class,"author")]')
        words_text = " ".join(_text(n) for n in words_nodes) or el_txt
        intro_hits = el.xpath('.//p[contains(@class,"intro")] | .//*[contains(@class,"book-intro")] | .//*[contains(@class,"intro")]')
        latest_hits = el.xpath('.//*[contains(@class,"update")]//a[contains(@href,"/chapter/")] | .//*[contains(@class,"update")]//a')
        latest_cid = None
        latest_chapter = ""
        if latest_hits:
            latest_chapter = clean_public_text(_text(latest_hits[0]), 80)
            cm = _CHAPTER_HREF_RE.search(latest_hits[0].get("href") or "")
            if cm:
                latest_cid = cm.group(1)
        upd_hits = el.xpath('.//*[contains(@class,"update")]//span | .//*[contains(@class,"update")]//em')
        latest_update = clean_public_text(_text(upd_hits[0]), 32) if upd_hits else ""
        img_hits = el.xpath('.//*[contains(@class,"book-img-box")]//img | .//img[contains(@src,"bookcover") or contains(@data-original,"bookcover")] | .//img')
        cover_url = None
        for img in img_hits:
            cover_url = _pick_img_url(img)
            if cover_url:
                break
        rank = None
        if is_rank:
            rank_hits = el.xpath('.//*[contains(@class,"rank-tag")] | .//*[contains(@class,"num-box")]//span | .//*[contains(@class,"rank-num")]')
            if rank_hits:
                rt = clean_public_text(_text(rank_hits[0]), 8)
                if rt.isdigit():
                    rank = int(rt)
            if rank is None and (el.get("data-rid") or "").isdigit():
                rank = (p - 1) * 20 + int(el.get("data-rid"))
        is_vip = (
            bool(el.xpath('.//*[contains(@class,"vip")]'))
            or ("VIP" in meta_text.upper())
            or bool(re.search(r"(?:^|[^A-Za-z])VIP(?:[^A-Za-z]|$)|VIP作品", el_txt, re.I))
        )
        in_shelf = ("已在书架" in el_txt) or ("已加入书架" in el_txt)
        seen.add(bid)
        return {
            "book_id": bid,
            "title": title,
            "author": author,
            "category": cats[0] if len(cats) > 0 else "",
            "sub_category": cats[1] if len(cats) > 1 else "",
            "status": _normalize_status(meta_text),
            "words": _extract_words(words_text),
            "intro": clean_public_text(_text(intro_hits[0]), 260) if intro_hits else "",
            "latest_chapter": latest_chapter,
            "latest_chapter_id": latest_cid,
            "latest_update": latest_update,
            "cover_url": cover_url,
            "rank": rank,
            "is_vip": is_vip,
            "in_shelf": in_shelf,
        }

    for xp in card_xpaths:
        for node in root.xpath(xp):
            rec = parse_card(node)
            if rec:
                raw_items.append(rec)
            if len(raw_items) >= 60:
                break
        if len(raw_items) >= 3 and ch != "home":
            break

    if len(raw_items) < 3:
        for a in root.xpath('//a[contains(@href,"/book/")]'):
            m = _BOOK_HREF_RE.search(a.get("href") or "")
            if not m:
                continue
            bid = m.group(1)
            if bid in seen:
                continue
            title = clean_public_text(a.get("title") or _text(a), 80)
            if len(title) < 2 or title in _SKIP_ANCHOR_TITLES:
                continue
            cover_url = None
            for img in a.xpath(".//img"):
                cover_url = _pick_img_url(img)
                if cover_url:
                    break
            if not cover_url:
                parent = a.getparent()
                if parent is not None:
                    for img in parent.xpath(".//img"):
                        cover_url = _pick_img_url(img)
                        if cover_url:
                            break
            seen.add(bid)
            raw_items.append({"book_id": bid, "title": title, "cover_url": cover_url})
            if len(raw_items) >= 60:
                break

    books = merge_store_books(raw_items, [], is_rank=is_rank, page=p, limit=60)
    total_pages, has_more = _parse_pagination(root, p)
    if ch == "home":
        total_pages, has_more = 1, False
    return {"books": books, "page": p, "total_pages": total_pages, "has_more": has_more}


def parse_book_detail(doc_html: str, book_id: str) -> dict[str, Any]:
    """Parse `/book/<id>/` SSR HTML into book detail metadata."""
    bid = str(book_id)
    empty = {
        "book_id": bid,
        "title": "",
        "author": "",
        "category": "",
        "sub_category": "",
        "status": "",
        "words": "",
        "intro": "",
        "tags": [],
        "latest_chapter": "",
        "latest_chapter_id": None,
        "latest_update": "",
        "first_chapter_id": None,
        "cover_url": default_cover_url(bid),
        "is_vip": False,
        "in_shelf": False,
    }
    if not doc_html or not doc_html.strip():
        return empty
    try:
        root = lhtml.fromstring(doc_html)
    except Exception:  # noqa: BLE001
        return empty

    title = ""
    for xp in ('//*[@id="bookName"]//em', '//*[contains(@class,"book-info")]//h1//em', '//*[@id="bookName"]', '//*[contains(@class,"book-info")]//h1', '//*[contains(@class,"book-information")]//h1'):
        hits = root.xpath(xp)
        if hits:
            title = clean_public_text(_text(hits[0]), 80)
            if title:
                break

    author = ""
    for xp in ('//*[contains(@class,"book-info")]//*[contains(@class,"writer")]', '//a[contains(@class,"writer")]', '//*[contains(@class,"author-info")]//a[contains(@href,"author")]'):
        hits = root.xpath(xp)
        if hits:
            author = re.sub(r"\s*著$", "", clean_public_text(_text(hits[0]), 40))
            if author:
                break

    raw_tags: list[str] = []
    for node in root.xpath(
        '//*[contains(@class,"book-info")]//*[contains(@class,"tag")]//a | '
        '//*[contains(@class,"book-info")]//*[contains(@class,"tag")]//span | '
        '//*[contains(@class,"book-attribute")]//a | '
        '//*[contains(@class,"book-attribute")]//span | '
        '//*[contains(@class,"intro-honor-label")]//a | '
        '//*[contains(@class,"tag-wrap")]//a'
    ):
        t = clean_public_text(_text(node), 16)
        if t and t not in raw_tags:
            raw_tags.append(t)

    status = ""
    is_vip = False
    cats: list[str] = []
    tags: list[str] = []
    for t in raw_tags:
        st = _normalize_status(t)
        if st:
            status = status or st
        elif "VIP" in t.upper():
            is_vip = True
        else:
            if t not in ("签约", "免费", "新书") and len(cats) < 2:
                cats.append(t)
            if t not in ("签约",) and len(tags) < 8:
                tags.append(t)
    if not is_vip:
        is_vip = bool(root.xpath('//*[contains(@class,"volume-header")]//span[contains(@class,"vip")]'))

    words_scope = " ".join(_text(x) for x in root.xpath('//*[contains(@class,"book-info")]//p | //*[contains(@class,"count")]'))
    words = _extract_words(words_scope)

    intro = ""
    for xp in ('//*[@id="book-intro-detail"]', '//*[contains(@class,"book-intro")]', '//*[contains(@class,"synopsis")]'):
        hits = root.xpath(xp)
        if hits:
            raw_lines = [clean_public_text(x) for x in hits[0].itertext()]
            joined = "\n".join(line for line in raw_lines if line)
            if joined:
                intro = joined[:1500]
                break
    if not intro:
        meta_desc = root.xpath('//meta[@name="description"]/@content | //meta[@property="og:description"]/@content')
        if meta_desc:
            intro = clean_public_text(meta_desc[0], 600)

    cover_url = None
    for xp in ('//*[@id="bookImg"]//img', '//*[contains(@class,"book-img")]//img', '//*[contains(@class,"book-cover")]//img'):
        hits = root.xpath(xp)
        for img in hits:
            cover_url = _pick_img_url(img)
            if cover_url:
                break
        if cover_url:
            break
    if not cover_url:
        og_img = root.xpath('//meta[@property="og:image"]/@content')
        if og_img:
            cover_url = normalize_cover_url(og_img[0])

    first_chapter_id = None
    for xp in ('//*[@id="readBtn"]', '//a[contains(@data-eid,"read")]', '//*[contains(@class,"catalog-volume")]//a[contains(@href,"/chapter/")]'):
        hits = root.xpath(xp)
        if hits:
            cm = _CHAPTER_HREF_RE.search(hits[0].get("href") or "")
            if cm:
                first_chapter_id = cm.group(1)
                break

    latest_chapter = ""
    latest_chapter_id = None
    for xp in ('//*[contains(@class,"update")]//a[contains(@href,"/chapter/")]', '//a[contains(@class,"book-latest-chapter")]', '//li[contains(@class,"update")]//a'):
        hits = root.xpath(xp)
        if hits:
            latest_chapter = re.sub(r"^最新更新\s*", "", clean_public_text(_text(hits[0]), 80))
            cm = _CHAPTER_HREF_RE.search(hits[0].get("href") or "")
            if cm:
                latest_chapter_id = cm.group(1)
            break

    latest_update = ""
    upd_hits = root.xpath('//*[contains(@class,"update")]//*[contains(@class,"time")] | //*[contains(@class,"latest-chapter")]//*[contains(@class,"time")]')
    if upd_hits:
        latest_update = clean_public_text(_text(upd_hits[0]), 32)

    in_shelf = False
    for btn in root.xpath('//*[@id="addBookBtn"] | //*[contains(@class,"add-book")] | //*[contains(@class,"in-shelf")] | //a[contains(@data-eid,"addBook")] | //button[contains(@data-eid,"addBook")]'):
        btxt = clean_public_text(_text(btn), 32)
        bcls = (btn.get("class") or "").lower()
        if any(k in btxt for k in ("已在书架", "已加入书架", "移出书架")) or "in-shelf" in bcls.split() or btn.get("data-in-shelf") == "1":
            in_shelf = True
            break

    return {
        "book_id": bid,
        "title": title,
        "author": author,
        "category": cats[0] if len(cats) > 0 else "",
        "sub_category": cats[1] if len(cats) > 1 else "",
        "status": status,
        "words": words,
        "intro": intro,
        "tags": tags[:8],
        "latest_chapter": latest_chapter,
        "latest_chapter_id": latest_chapter_id,
        "latest_update": latest_update,
        "first_chapter_id": first_chapter_id,
        "cover_url": cover_url or default_cover_url(bid),
        "is_vip": is_vip,
        "in_shelf": in_shelf,
    }


def merge_book_detail(parsed: dict[str, Any], dom_detail: dict[str, Any] | None) -> dict[str, Any]:
    out = dict(parsed)
    if not isinstance(dom_detail, dict):
        return out
    bid = str(out.get("book_id") or dom_detail.get("book_id") or "")
    default_cov = default_cover_url(bid) if bid else ""
    for field, max_len in (
        ("title", 80),
        ("author", 40),
        ("category", 24),
        ("sub_category", 24),
        ("latest_chapter", 80),
        ("latest_update", 32),
    ):
        if not out.get(field) and dom_detail.get(field):
            val = clean_public_text(dom_detail.get(field), max_len)
            if field == "author":
                val = re.sub(r"\s*著$", "", val)
            out[field] = val
    if not out.get("status") and dom_detail.get("status"):
        out["status"] = _normalize_status(dom_detail.get("status"))
    if not out.get("words") and dom_detail.get("words"):
        out["words"] = _extract_words(dom_detail.get("words"))
    dom_intro_lines = [clean_public_text(ln) for ln in str(dom_detail.get("intro") or "").splitlines()]
    dom_intro = "\n".join(ln for ln in dom_intro_lines if ln)[:1500]
    if len(dom_intro) > len(str(out.get("intro") or "")):
        out["intro"] = dom_intro
    if not out.get("tags") and isinstance(dom_detail.get("tags"), list):
        tags: list[str] = []
        for t in dom_detail["tags"]:
            ct = clean_public_text(t, 16)
            if ct and ct not in tags:
                tags.append(ct)
            if len(tags) >= 8:
                break
        out["tags"] = tags
    for id_field in ("first_chapter_id", "latest_chapter_id"):
        if not out.get(id_field):
            raw_id = str(dom_detail.get(id_field) or "").strip()
            if re.fullmatch(r"\d{4,20}", raw_id):
                out[id_field] = raw_id
    dom_cov = normalize_cover_url(dom_detail.get("cover_url"))
    if dom_cov and (not out.get("cover_url") or out.get("cover_url") == default_cov):
        out["cover_url"] = dom_cov
    out["is_vip"] = bool(out.get("is_vip") or dom_detail.get("is_vip"))
    out["in_shelf"] = bool(out.get("in_shelf") or dom_detail.get("in_shelf"))
    return out


def _parse_nonneg_int(val: Any) -> int | None:
    """Parse a strict non-negative integer coin amount (reject decimals like 12.5)."""
    if val is None or isinstance(val, bool):
        return None
    if isinstance(val, int):
        return val if val >= 0 else None
    if isinstance(val, float):
        if val >= 0 and val.is_integer():
            return int(val)
        return None
    s = str(val).strip()
    if not s:
        return None
    m = re.search(r"-?\d[\d,]*(?:\.\d+)?", s)
    if not m:
        return None
    token = m.group(0).replace(",", "")
    if token.startswith("-"):
        return None
    if "." in token:
        whole, frac = token.split(".", 1)
        if any(ch != "0" for ch in frac):
            return None
        token = whole
    try:
        return int(token)
    except ValueError:
        return None


def _first_xpath(node, xpaths: list[str], **kwargs):
    for xp in xpaths:
        hits = node.xpath(xp, **kwargs)
        if hits:
            return hits[0]
    return None


def _extract_labeled_int(root, xpaths: list[str], fallback_patterns: list[str]) -> int | None:
    el = _first_xpath(root, xpaths)
    if el is not None:
        val = _parse_nonneg_int(_text(el))
        if val is not None:
            return val
    body_txt = _text(root)
    for pat in fallback_patterns:
        m = re.search(pat, body_txt)
        if m:
            val = _parse_nonneg_int(m.group(1))
            if val is not None:
                return val
    return None


def parse_subscribe_quote(doc_html: str, book_id: str, chapter_id: str) -> dict[str, Any]:
    """Parse `book.qidian.com/subscribe/<book_id>` for a single VIP chapter's quote state."""
    bid = str(book_id)
    cid = str(chapter_id)
    raw_html = doc_html or "<html></html>"
    root = lhtml.fromstring(raw_html)

    inp = _first_xpath(
        root,
        [
            '//input[contains(@class,"chapter-checkbox")][@chapter-id=$cid]',
            '//input[@type="checkbox"][@chapter-id=$cid]',
            '//input[@type="checkbox"][@data-chapterid=$cid]',
            '//input[@type="checkbox"][@data-chapter-id=$cid]',
            '//input[@type="checkbox"][@data-cid=$cid]',
        ],
        cid=cid,
    )
    row = None
    if inp is not None:
        cur = inp.getparent()
        while cur is not None and cur.tag not in ("li", "tr"):
            cur = cur.getparent()
        row = cur if cur is not None else inp.getparent()
    else:
        row = _first_xpath(
            root,
            [
                '//li[@chapter-id=$cid]',
                '//li[@data-chapterid=$cid]',
                '//li[@data-chapter-id=$cid]',
                '//tr[@chapter-id=$cid]',
                '//tr[@data-chapterid=$cid]',
            ],
            cid=cid,
        )
        if row is not None:
            inp = _first_xpath(row, ['.//input[@type="checkbox"]'])

    body_txt = _text(root)
    login_required = (
        row is None
        and any(tok in body_txt for tok in ("请先登录", "账号密码登录", "扫码登录", "登录起点"))
    )

    balance = _extract_labeled_int(
        root,
        [
            '//*[@id="j-balance"]',
            '//*[@id="j-userBalance"]',
            '//*[@id="balance"]',
            '//*[contains(@class,"balance-num")]',
            '//*[contains(@class,"user-balance")]',
            '//*[contains(@class,"account-balance")]',
            '//*[contains(@class,"my-coin")]',
        ],
        [
            r"(?:账户余额|当前余额|可用余额|余额)[：:\s]*([\d,]+)\s*(?:起点币|点币|币)",
        ],
    )
    gift_balance = _extract_labeled_int(
        root,
        [
            '//*[@id="j-giftBalance"]',
            '//*[contains(@class,"gift-balance")]',
            '//*[contains(@class,"gift-coin")]',
        ],
        [
            r"赠币[：:\s]*([\d,]+)",
        ],
    )

    auto_el = _first_xpath(
        root,
        [
            '//input[@type="checkbox"][@id="autoSub"]',
            '//input[@type="checkbox"][@id="j-autoSub"]',
            '//input[@type="checkbox"][@id="auto-sub"]',
            '//input[@type="checkbox"][@id="autoSubscribe"]',
            '//label[contains(.,"自动订阅")]//input[@type="checkbox"]',
            '//input[@type="checkbox"][contains(translate(@id,"AUTOSUB","autosub"),"autosub")]',
            '//input[@type="checkbox"][contains(translate(@name,"AUTOSUB","autosub"),"autosub")]',
        ],
    )
    auto_checked = (auto_el.get("checked") is not None) if auto_el is not None else None

    if row is None:
        return {
            "book_id": bid,
            "chapter_id": cid,
            "found": False,
            "already_subscribed": False,
            "chapter_title": "",
            "price": None,
            "original_price": None,
            "currency": "起点币",
            "balance": balance,
            "gift_balance": gift_balance,
            "auto_subscribe_checked": auto_checked,
            "price_conflict": False,
            "login_required": login_required,
        }

    row_txt = _text(row)
    row_cls = (row.get("class") or "").lower()
    already_subscribed = (
        (inp is not None and inp.get("disabled") is not None)
        or "已订阅" in row_txt
        or "subscribed" in row_cls
    )

    title_el = _first_xpath(
        row,
        [
            './/*[contains(@class,"chapter-name")]',
            './/*[contains(@class,"cname")]',
            './/a[normalize-space()]',
            './/label[normalize-space()]',
        ],
    )
    raw_title = _text(title_el) if title_el is not None else ""
    if not raw_title and inp is not None:
        raw_title = inp.get("data-title") or inp.get("title") or ""
    raw_title = re.sub(r"\s*(?:\d[\d,]*\s*(?:起点币|点币|币)|已订阅)\s*$", "", raw_title).strip()
    chapter_title = clean_public_text(raw_title, 120)

    price: int | None = None
    for node in (inp, row):
        if node is None:
            continue
        for attr in ("chapter-price", "data-actual-price", "data-pay-price", "data-price", "data-coins", "data-coin"):
            if node.get(attr) is not None:
                parsed_p = _parse_nonneg_int(node.get(attr))
                if parsed_p is None:
                    # Attribute present but malformed (e.g. decimal); stop trusting fallback price silently
                    price = None
                    break
                price = parsed_p
                break
        else:
            continue
        break
    else:
        price_el = _first_xpath(
            row,
            [
                './/*[contains(@class,"actual-price")]',
                './/*[contains(@class,"vip-price")]',
                './/*[contains(@class,"chapter-price")]',
                './/*[contains(@class,"price")]',
            ],
        )
        if price_el is not None:
            price = _parse_nonneg_int(_text(price_el))
        else:
            m_price = re.search(r"(\d[\d,]*(?:\.\d+)?)\s*(?:起点币|点币|币)", row_txt)
            if m_price:
                price = _parse_nonneg_int(m_price.group(1))

    original_price: int | None = None
    for node in (inp, row):
        if node is None:
            continue
        for attr in ("data-origin-price", "data-original-price", "origin-price"):
            if node.get(attr) is not None:
                original_price = _parse_nonneg_int(node.get(attr))
                break
        if original_price is not None:
            break

    return {
        "book_id": bid,
        "chapter_id": cid,
        "found": True,
        "already_subscribed": already_subscribed,
        "chapter_title": chapter_title,
        "price": price,
        "original_price": original_price,
        "currency": "起点币",
        "balance": balance,
        "gift_balance": gift_balance,
        "auto_subscribe_checked": auto_checked,
        "price_conflict": False,
        "login_required": False,
    }


def merge_subscribe_quote(parsed: dict[str, Any], dom_quote: dict[str, Any] | None) -> dict[str, Any]:
    """Merge HTML-parsed quote with live DOM readings; fail closed if prices disagree."""
    out = dict(parsed)
    if not isinstance(dom_quote, dict):
        return out
    if dom_quote.get("found"):
        out["found"] = True
    if dom_quote.get("already_subscribed"):
        out["already_subscribed"] = True
    if not out.get("chapter_title") and dom_quote.get("chapter_title"):
        out["chapter_title"] = clean_public_text(dom_quote.get("chapter_title"), 120)
    dom_price = _parse_nonneg_int(dom_quote.get("price")) if dom_quote.get("price") is not None else None
    html_price = out.get("price")
    if dom_price is not None and html_price is not None and dom_price != html_price:
        out["price"] = None
        out["price_conflict"] = True
    elif dom_price is not None and html_price is None:
        out["price"] = dom_price
    if out.get("original_price") is None and dom_quote.get("original_price") is not None:
        out["original_price"] = _parse_nonneg_int(dom_quote.get("original_price"))
    if dom_quote.get("balance") is not None:
        dom_bal = _parse_nonneg_int(dom_quote.get("balance"))
        if dom_bal is not None:
            out["balance"] = dom_bal
    if dom_quote.get("gift_balance") is not None:
        dom_gift = _parse_nonneg_int(dom_quote.get("gift_balance"))
        if dom_gift is not None:
            out["gift_balance"] = dom_gift
    if isinstance(dom_quote.get("auto_subscribe_checked"), bool):
        out["auto_subscribe_checked"] = dom_quote["auto_subscribe_checked"]
    if dom_quote.get("currency"):
        cur = clean_public_text(dom_quote.get("currency"), 12)
        if cur:
            out["currency"] = cur
    return out
