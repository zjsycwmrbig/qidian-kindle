import base64
from io import BytesIO
from pathlib import Path

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

from qidian_bridge.config import Settings
from qidian_bridge.fonts import PUA_FIRST, compose_chapter_font
from qidian_bridge.relay import Relay


def make_font(family: str, chars: dict[int, int]) -> bytes:
    """Build a minimal font where each codepoint has a differently sized rectangle."""
    glyph_order = [".notdef"]
    glyphs = {}
    horizontal_metrics = {".notdef": (1000, 0)}
    cmap = {}

    notdef_pen = TTGlyphPen(None)
    glyphs[".notdef"] = notdef_pen.glyph()

    for index, (cp, size) in enumerate(chars.items(), start=1):
        glyph_name = f"glyph{index}"
        pen = TTGlyphPen(None)
        pen.moveTo((100, 0))
        pen.lineTo((size, 0))
        pen.lineTo((size, size))
        pen.lineTo((100, size))
        pen.closePath()
        glyphs[glyph_name] = pen.glyph()
        horizontal_metrics[glyph_name] = (1000, 0)
        glyph_order.append(glyph_name)
        cmap[cp] = glyph_name

    builder = FontBuilder(1000, isTTF=True)
    builder.setupGlyphOrder(glyph_order)
    builder.setupCharacterMap(cmap)
    builder.setupGlyf(glyphs)
    builder.setupHorizontalMetrics(horizontal_metrics)
    builder.setupHorizontalHeader(ascent=880, descent=-120)
    builder.setupOS2(
        sTypoAscender=880,
        sTypoDescender=-120,
        sTypoLineGap=0,
        usWinAscent=1000,
        usWinDescent=120,
    )
    builder.setupNameTable({
        "familyName": family,
        "styleName": "Regular",
        "uniqueFontIdentifier": family,
        "fullName": family,
        "psName": family,
        "version": "Version 1.0",
    })
    builder.setupPost()
    builder.setupMaxp()
    out = BytesIO()
    builder.save(out)
    return out.getvalue()


def test_composite_font_uses_real_cmap_and_preserves_codepoints():
    common = make_font("CommonFace", {0x4E00: 400, 0x4E01: 410})
    rare = make_font("RareFace", {0x3400: 420})
    result = compose_chapter_font(
        [
            {"family": "CommonFace", "raw": common},
            {"family": "RareFace", "raw": rare},
        ],
        [{
            "index": 1,
            "text": "一㐀<",
            "review_count": 3,
            "runs": [
                {"text": "一", "families": ["CommonFace"]},
                {"text": "㐀", "families": ["RareFace"]},
                {"text": "<", "families": ["CommonFace"]},
            ],
        }],
    )

    assert result.family.startswith("QidianComposite-")
    assert result.paragraphs[0]["html"] == '<span class="qd-f0">一㐀</span>&lt;'
    assert result.stats["glyphs"] == 2
    font = TTFont(BytesIO(result.data))
    assert {0x4E00, 0x3400}.issubset(font.getBestCmap())

    different = compose_chapter_font(
        [{"family": "CommonFace", "raw": make_font("CommonFace", {0x4E02: 430})}],
        [{"index": 1, "text": "丂", "runs": [{"text": "丂", "families": ["CommonFace"]}]}],
    )
    assert different.family != result.family


def test_composite_font_uses_pua_for_conflicting_faces():
    first = make_font("FirstFace", {0x4E00: 400})
    second = make_font("SecondFace", {0x4E00: 500})
    result = compose_chapter_font(
        [
            {"family": "FirstFace", "raw": first},
            {"family": "SecondFace", "raw": second},
        ],
        [{
            "index": 1,
            "text": "一一",
            "runs": [
                {"text": "一", "families": ["FirstFace"]},
                {"text": "一", "families": ["SecondFace"]},
            ],
        }],
    )

    assert result.paragraphs[0]["html"] == f'<span class="qd-f0">一{chr(PUA_FIRST)}</span>'
    assert result.stats["pua_aliases"] == 1
    font = TTFont(BytesIO(result.data))
    cmap = font.getBestCmap()
    assert 0x4E00 in cmap and PUA_FIRST in cmap
    assert cmap[0x4E00] != cmap[PUA_FIRST]


def test_composite_font_bakes_flipped_and_unflipped_glyphs_separately():
    face = make_font("MirrorFace", {0x4E00: 400})
    result = compose_chapter_font(
        [{"family": "MirrorFace", "raw": face}],
        [{
            "index": 1,
            "text": "一一",
            "runs": [
                {"text": "一", "families": ["MirrorFace"], "flip_x": False},
                {"text": "一", "families": ["MirrorFace"], "flip_x": True},
            ],
        }],
    )

    assert result.stats["pua_aliases"] == 1
    font = TTFont(BytesIO(result.data))
    cmap = font.getBestCmap()
    assert cmap[0x4E00] != cmap[PUA_FIRST]


def test_composite_font_leaves_chars_missing_from_all_cmaps_unstyled():
    face = make_font("OnlyFace", {0x4E00: 400})
    result = compose_chapter_font(
        [{"family": "OnlyFace", "raw": face}],
        [{
            "index": 1,
            "text": "一未",
            "runs": [{"text": "一未", "families": ["OnlyFace"]}],
        }],
    )

    assert result.paragraphs[0]["html"] == '<span class="qd-f0">一</span>未'
    assert result.stats["plain_chars"] == 1


def test_visible_text_replaces_hidden_extension_a_placeholders():
    face = make_font("PlaceholderFace", {0x4E00: 400})
    result = compose_chapter_font(
        [{"family": "PlaceholderFace", "raw": face}],
        [{
            "index": 1,
            "text": "㐀㐁一。",
            "visible_text": "真实文字。",
            "runs": [{"text": "㐀㐁一。", "families": ["PlaceholderFace"]}],
        }],
    )

    assert result.paragraphs[0]["text"] == "真实文字。"
    assert result.paragraphs[0]["html"] == "真实文字。"
    assert result.stats["visible_fallback_indices"] == [1]


def test_chapter_payload_saves_only_the_composite_font(tmp_path):
    face = make_font("ChapterFace", {0x4E00: 400})
    relay = Relay(Settings(cache_dir=tmp_path, min_nav_interval=0, job_timeout=5, decode_mode="composite"))
    chapter, _comments, _expected = relay._process_chapter_payload(
        "123",
        "456",
        {
            "html": (
                "<html><body><main><h1>标题</h1>"
                "<p><span class='content-text' data-index='1' data-count='2'>一</span></p>"
                "</main></body></html>"
            ),
            "font_assets": {
                "families": ["ChapterFace"],
                "fonts": [{
                    "family": "ChapterFace",
                    "format": "ttf",
                    "unicode_range": "U+4E00-9FA5",
                    "b64": base64.b64encode(face).decode("ascii"),
                }],
                "paragraphs": [{
                    "index": 1,
                    "text": "一",
                    "review_count": 2,
                    "runs": [{"text": "一", "families": ["ChapterFace"]}],
                }],
            },
        },
    )

    assert chapter["paragraphs"][0]["html"] == '<span class="qd-f0">一</span>'
    assert "runs" not in chapter["paragraphs"][0]
    assert len(chapter["fonts"]) == 1
    assert chapter["fonts"][0]["composite"] is True
    assert chapter["font_mode"] == "composite-v4"
    assert chapter["font_sources"][0]["family"] == "ChapterFace"
    assert (Path(tmp_path) / "fonts" / chapter["fonts"][0]["file"]).is_file()


def test_legacy_encrypted_chapters_are_not_reused():
    assert not Relay._chapter_cache_valid({
        "encrypted": True,
        "fonts": [{"family": "OldRangeFont", "file": "old.woff2", "format": "woff2"}],
    })
    assert Relay._chapter_cache_valid({
        "encrypted": True,
        "font_mode": "composite-v4",
        "fonts": [{"family": "QidianComposite-x", "file": "new.ttf", "format": "ttf", "composite": True}],
    })
    assert Relay._chapter_cache_valid({
        "encrypted": True,
        "font_mode": "legacy-range",
        "fonts": [{"family": "FallbackFont", "file": "old.woff2", "format": "woff2"}],
    })
