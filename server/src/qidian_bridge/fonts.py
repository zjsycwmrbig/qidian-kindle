"""Build a single chapter font from Qidian's per-chapter dynamic font faces.

The dynamic fonts use CSS ``unicode-range`` declarations and per-chapter cmaps.
This module resolves characters strictly against each face's ``unicode-range``
(when declared) AND actual ``cmap``, preserves plain system-font runs untouched,
and copies only the used glyphs into one self-contained TTF.
"""
from __future__ import annotations

import hashlib
from dataclasses import dataclass
from io import BytesIO
from typing import Any

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.pens.reverseContourPen import ReverseContourPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

from . import parsers

COMPOSITE_FAMILY_PREFIX = "QidianComposite"
PUA_FIRST = 0xE000
PUA_LAST = 0xF8FF


@dataclass
class Face:
    index: int
    family: str
    raw: bytes
    font: TTFont
    cmap: dict[int, str]
    unicode_ranges: list[tuple[int, int]]
    upm: int


# Backward-compatible alias for any internal callers
_Face = Face


@dataclass
class CompositeFont:
    data: bytes
    family: str
    paragraphs: list[dict[str, Any]]
    stats: dict[str, Any]


def _clean_family(value: Any) -> str:
    return str(value or "").strip().strip("'\"").strip()


def _family_list(value: Any) -> list[str]:
    if isinstance(value, list):
        parts = value
    else:
        parts = str(value or "").split(",")
    out: list[str] = []
    for part in parts:
        family = _clean_family(part)
        if family and family not in out:
            out.append(family)
    return out


def _xml_escape(value: str) -> str:
    return value.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def load_face(index: int, item: dict[str, Any]) -> Face:
    raw = item.get("raw")
    family = _clean_family(item.get("family"))
    if not isinstance(raw, (bytes, bytearray)) or not raw or not family:
        raise ValueError("font face requires family and raw bytes")
    font = TTFont(BytesIO(bytes(raw)))
    cmap = font.getBestCmap() or {}
    if not cmap:
        font.close()
        raise ValueError(f"font face {family!r} has no Unicode cmap")
    upm = int(font["head"].unitsPerEm)
    unicode_ranges = parsers.parse_unicode_range(str(item.get("unicode_range") or ""))
    return Face(
        index=index,
        family=family,
        raw=bytes(raw),
        font=font,
        cmap=cmap,
        unicode_ranges=unicode_ranges,
        upm=upm,
    )


def face_matches_cp(face: Face, cp: int) -> bool:
    if cp not in face.cmap:
        return False
    if not face.unicode_ranges:
        return True
    return any(lo <= cp <= hi for lo, hi in face.unicode_ranges)


def select_face(
    cp: int,
    run_families: list[str],
    page_families: list[str],
    faces: list[Face],
    *,
    has_explicit_families: bool = True,
) -> Face | None:
    by_family: dict[str, list[Face]] = {}
    for face in faces:
        by_family.setdefault(face.family, []).append(face)

    # A text run carries its computed font-family stack. Respect its exact order
    # and require both unicode-range (if declared) and real cmap membership.
    if run_families:
        for family in run_families:
            for face in by_family.get(family, []):
                if face_matches_cp(face, cp):
                    return face
        # When the browser explicitly reported a font-family stack for this run
        # (e.g. plain system fonts like "PingFang SC" on a plaintext node), do NOT
        # hijack the character by falling back to another dynamic font!
        if has_explicit_families:
            return None

    # Legacy payloads without per-run font metadata fall back to page-level stack.
    for family in page_families:
        for face in by_family.get(family, []):
            if face_matches_cp(face, cp):
                return face

    owners = [face for face in faces if face_matches_cp(face, cp)]
    if len(owners) == 1:
        return owners[0]
    return None


# Backward-compatible internal alias
_select_face = select_face


def paragraph_runs(paragraph: dict[str, Any], page_families: list[str]) -> list[dict[str, Any]]:
    runs = paragraph.get("runs")
    if not isinstance(runs, list) or not runs:
        return [{
            "text": str(paragraph.get("text") or ""),
            "families": page_families,
            "flip_x": False,
            "_explicit_families": False,
        }]
    out: list[dict[str, Any]] = []
    for run in runs:
        if not isinstance(run, dict):
            continue
        text = str(run.get("text") or "")
        families = _family_list(run.get("families"))
        out.append({
            "text": text,
            "families": families or page_families,
            "flip_x": run.get("flip_x") is True,
            "_explicit_families": bool(families),
        })
    return out


_paragraph_runs = paragraph_runs


def _source_metrics(face: Face) -> dict[str, int]:
    font = face.font
    upm = int(font["head"].unitsPerEm)
    hhea = font["hhea"]
    os2 = font.get("OS/2")
    typo_ascender = int(getattr(os2, "sTypoAscender", hhea.ascent)) if os2 else int(hhea.ascent)
    typo_descender = int(getattr(os2, "sTypoDescender", hhea.descent)) if os2 else int(hhea.descent)
    return {
        "unitsPerEm": upm,
        "ascent": int(hhea.ascent),
        "descent": int(hhea.descent),
        "typoAscender": typo_ascender,
        "typoDescender": typo_descender,
    }


def _should_use_visible_text(
    paragraph: dict[str, Any],
    faces: list[Face],
    page_families: list[str],
    owner_cps: set[int],
) -> bool:
    raw = str(paragraph.get("text") or "")
    visible = str(paragraph.get("visible_text") or "").strip()
    if not visible or visible == raw:
        return False
    # Never strip dynamic font styling when `visible_text` itself still contains
    # obfuscated codepoints from the dynamic font cmaps (font encryption does not
    # decode innerText, so stripping the font would render raw garbled codepoints).
    if any(ord(ch) in owner_cps for ch in visible if not ch.isspace()):
        return False
    raw_chars = [ch for ch in raw if not ch.isspace()]
    if not raw_chars:
        return False
    unresolved_rare = 0
    mapped = 0
    for run in paragraph_runs(paragraph, page_families):
        for ch in str(run.get("text") or ""):
            cp = ord(ch)
            if ch.isspace():
                continue
            face = select_face(
                cp,
                _family_list(run.get("families")),
                page_families,
                faces,
                has_explicit_families=run.get("_explicit_families", True),
            )
            if face is not None:
                mapped += 1
            elif 0x3400 <= cp <= 0x4DBF:
                unresolved_rare += 1
    return unresolved_rare >= 2 and (mapped / len(raw_chars)) < 0.72


def _prepare_paragraphs(
    paragraphs: list[dict[str, Any]],
    faces: list[Face],
    page_families: list[str],
    owner_cps: set[int],
) -> tuple[list[dict[str, Any]], list[int]]:
    prepared: list[dict[str, Any]] = []
    fallback_indices: list[int] = []
    for paragraph in paragraphs:
        item = dict(paragraph)
        if _should_use_visible_text(item, faces, page_families, owner_cps):
            item["text"] = str(item.get("visible_text") or "").strip()
            item["runs"] = []
            item["_plain_visible"] = True
            fallback_indices.append(int(item.get("index") or 0))
        prepared.append(item)
    return prepared, fallback_indices


def _draw_normalized_glyph(
    face: Face,
    source_name: str,
    target_upm: int,
    flip_x: bool,
) -> tuple[Any, tuple[int, int]]:
    """Decompose, scale to target_upm, optionally flip horizontally, and return (TTGlyph, (adv, lsb))."""
    glyph_set = face.font.getGlyphSet()
    advance, lsb = face.font["hmtx"][source_name]
    scale = target_upm / face.upm if face.upm and face.upm != target_upm else 1.0
    scaled_advance = int(round(advance * scale))

    # Decompose any composite glyphs into simple contours so renamed glyphs never
    # retain dangling references to source component names.
    rec_pen = DecomposingRecordingPen(glyph_set)
    glyph_set[source_name].draw(rec_pen)

    tt_pen = TTGlyphPen(None)
    if flip_x:
        # Mirror horizontally around [0, scaled_advance] and reverse winding so
        # TrueType fill direction stays valid in FreeType / CREngine.
        winding_pen = ReverseContourPen(tt_pen)
        matrix = (-scale, 0, 0, scale, scaled_advance, 0)
        rec_pen.replay(TransformPen(winding_pen, matrix))
    elif scale != 1.0:
        rec_pen.replay(TransformPen(tt_pen, (scale, 0, 0, scale, 0, 0)))
    else:
        rec_pen.replay(tt_pen)

    glyph = tt_pen.glyph()
    if flip_x and glyph.numberOfContours > 0:
        glyph.recalcBounds(None)
        scaled_lsb = int(glyph.xMin)
    else:
        scaled_lsb = int(round(lsb * scale))
    return glyph, (scaled_advance, scaled_lsb)


def compose_chapter_font(
    font_inputs: list[dict[str, Any]],
    paragraphs: list[dict[str, Any]],
    page_families: list[str] | None = None,
) -> CompositeFont:
    """Resolve chapter text against real cmaps + unicode-range and build one embedded TTF."""
    faces: list[Face] = []
    try:
        for index, item in enumerate(font_inputs):
            faces.append(load_face(index, item))
        if not faces:
            raise ValueError("no dynamic font faces")

        metrics = _source_metrics(faces[0])
        upm = metrics["unitsPerEm"]

        normalized_page_families = _family_list(page_families)
        owner_cps = {cp for face in faces for cp in face.cmap if face_matches_cp(face, cp)}
        paragraphs, visible_fallback_indices = _prepare_paragraphs(
            paragraphs,
            faces,
            normalized_page_families,
            owner_cps,
        )
        identity = hashlib.sha256()
        for face in faces:
            identity.update(face.family.encode("utf-8"))
            identity.update(face.raw)
        for paragraph in paragraphs:
            identity.update(str(paragraph.get("text") or "").encode("utf-8"))
            for run in paragraph_runs(paragraph, normalized_page_families):
                identity.update(str(run.get("text") or "").encode("utf-8"))
                identity.update((
                    "\x1f".join(_family_list(run.get("families")))
                    + ("\x1cflip" if run.get("flip_x") is True else "")
                    + "\x1e"
                ).encode("utf-8"))
        composite_family = f"{COMPOSITE_FAMILY_PREFIX}-{identity.hexdigest()[:12]}"

        # Resolve every (face, source codepoint, flip_x) triple used by the chapter.
        pair_counts: dict[tuple[int, int, bool], int] = {}
        missing = 0
        plain = 0
        for paragraph in paragraphs:
            if paragraph.get("_plain_visible") is True:
                continue
            for run in paragraph_runs(paragraph, normalized_page_families):
                for ch in str(run.get("text") or ""):
                    cp = ord(ch)
                    face = select_face(
                        cp,
                        _family_list(run.get("families")),
                        normalized_page_families,
                        faces,
                        has_explicit_families=run.get("_explicit_families", True),
                    )
                    if face is None:
                        if cp in owner_cps and not run.get("_explicit_families", True):
                            missing += 1
                        else:
                            plain += 1
                        continue
                    key = (face.index, cp, run.get("flip_x") is True)
                    pair_counts[key] = pair_counts.get(key, 0) + 1

        if not pair_counts:
            if visible_fallback_indices and faces[0].cmap:
                pair_counts[(faces[0].index, min(faces[0].cmap), False)] = 0
            else:
                raise ValueError("no encrypted glyphs selected")

        # Preserve original codepoint whenever possible so CREngine can apply
        # normal CJK line breaking. Conflicting faces / flipped copies get PUA aliases.
        pair_to_outcp: dict[tuple[int, int, bool], int] = {}
        cp_owner: dict[int, tuple[int, bool]] = {}
        next_pua = PUA_FIRST
        pua_aliases = 0
        for key in sorted(pair_counts, key=lambda item: (item[1], item[0], item[2])):
            face_index, cp, flip_x = key
            owner = cp_owner.get(cp)
            if owner is None:
                cp_owner[cp] = (face_index, flip_x)
                pair_to_outcp[key] = cp
                continue
            if owner == (face_index, flip_x):
                pair_to_outcp[key] = cp
                continue
            while next_pua in cp_owner and next_pua <= PUA_LAST:
                next_pua += 1
            if next_pua > PUA_LAST:
                raise ValueError("too many conflicting glyphs for PUA aliases")
            cp_owner[next_pua] = (face_index, flip_x)
            pair_to_outcp[key] = next_pua
            pua_aliases += 1

        glyph_order = [".notdef"]
        glyphs: dict[str, Any] = {}
        horizontal_metrics: dict[str, tuple[int, int]] = {".notdef": (upm, 0)}
        cmap: dict[int, str] = {}
        pen = TTGlyphPen(None)
        glyphs[".notdef"] = pen.glyph()

        for glyph_index, (key, out_cp) in enumerate(
            sorted(pair_to_outcp.items(), key=lambda item: item[1]),
            start=1,
        ):
            face_index, source_cp, flip_x = key
            face = faces[face_index]
            source_name = face.cmap[source_cp]
            glyph_name = f"qd_g{glyph_index}"
            glyph_obj, hmtx = _draw_normalized_glyph(face, source_name, upm, flip_x)
            glyphs[glyph_name] = glyph_obj
            horizontal_metrics[glyph_name] = hmtx
            glyph_order.append(glyph_name)
            cmap[out_cp] = glyph_name

        builder = FontBuilder(upm, isTTF=True)
        builder.setupGlyphOrder(glyph_order)
        builder.setupCharacterMap(cmap)
        builder.setupGlyf(glyphs)
        builder.setupHorizontalMetrics(horizontal_metrics)
        builder.setupHorizontalHeader(
            ascent=metrics["ascent"],
            descent=metrics["descent"],
        )
        builder.setupOS2(
            sTypoAscender=metrics["typoAscender"],
            sTypoDescender=metrics["typoDescender"],
            sTypoLineGap=0,
            usWinAscent=max(metrics["ascent"], metrics["typoAscender"], upm),
            usWinDescent=max(-metrics["descent"], -metrics["typoDescender"], 0),
        )
        builder.setupNameTable({
            "familyName": composite_family,
            "styleName": "Regular",
            "uniqueFontIdentifier": f"{composite_family}-Regular",
            "fullName": f"{composite_family} Regular",
            "psName": f"{composite_family}-Regular",
            "version": "Version 1.0",
        })
        builder.setupPost()
        builder.setupMaxp()
        out = BytesIO()
        builder.save(out)

        rendered_paragraphs: list[dict[str, Any]] = []
        for paragraph in paragraphs:
            if paragraph.get("_plain_visible") is True:
                rendered = dict(paragraph)
                rendered.pop("runs", None)
                rendered.pop("visible_text", None)
                rendered.pop("_plain_visible", None)
                rendered["html"] = _xml_escape(str(rendered.get("text") or ""))
                rendered_paragraphs.append(rendered)
                continue
            html_parts: list[str] = []
            span_open = False
            for run in paragraph_runs(paragraph, normalized_page_families):
                for ch in str(run.get("text") or ""):
                    cp = ord(ch)
                    face = select_face(
                        cp,
                        _family_list(run.get("families")),
                        normalized_page_families,
                        faces,
                        has_explicit_families=run.get("_explicit_families", True),
                    )
                    if face is None:
                        if span_open:
                            html_parts.append("</span>")
                            span_open = False
                        html_parts.append(_xml_escape(ch))
                        continue
                    out_cp = pair_to_outcp[(face.index, cp, run.get("flip_x") is True)]
                    if not span_open:
                        html_parts.append('<span class="qd-f0">')
                        span_open = True
                    html_parts.append(_xml_escape(chr(out_cp)))
            if span_open:
                html_parts.append("</span>")
            rendered = dict(paragraph)
            rendered.pop("runs", None)
            rendered.pop("visible_text", None)
            rendered.pop("_plain_visible", None)
            rendered["html"] = "".join(html_parts)
            rendered_paragraphs.append(rendered)

        return CompositeFont(
            data=out.getvalue(),
            family=composite_family,
            paragraphs=rendered_paragraphs,
            stats={
                "faces": len(faces),
                "glyphs": len(cmap),
                "font_bytes": len(out.getvalue()),
                "encoded_chars": sum(pair_counts.values()),
                "pua_aliases": pua_aliases,
                "plain_chars": plain,
                "unresolved_chars": missing,
                "visible_fallback_indices": visible_fallback_indices,
            },
        )
    finally:
        for face in faces:
            face.font.close()
