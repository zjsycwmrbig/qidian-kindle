"""Pure HTML/JSON parsers for qidian pages. No browser dependency -> unit-testable."""
from __future__ import annotations

import json
import re
from datetime import datetime
from typing import Any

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
