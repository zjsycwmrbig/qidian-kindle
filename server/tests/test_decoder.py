import base64
from pathlib import Path

from fastapi.testclient import TestClient

from qidian_bridge.app import create_app
from qidian_bridge.config import Settings
from qidian_bridge.decoder import GlyphStore, decode_chapter_ocr, glyph_fingerprint
from qidian_bridge.fonts import compose_chapter_font, load_face
from qidian_bridge.relay import Relay

from test_fonts import make_font


def test_glyph_ocr_decodes_to_plaintext_and_caches_fingerprint(tmp_path):
    # Two chapters use completely different random codepoints (0x4E00 vs 0x5555)
    # for the exact same glyph outline (size=420). The second chapter must hit L1 cache!
    font_ch1 = make_font("FaceA", {0x4E00: 420})
    font_ch2 = make_font("FaceB", {0x5555: 420})
    store = GlyphStore(tmp_path)

    calls = []

    def fake_ocr(_img):
        calls.append(1)
        return ("天", 0.98)

    res1 = decode_chapter_ocr(
        [{"family": "FaceA", "raw": font_ch1}],
        [{
            "index": 1,
            "text": "一！",
            "runs": [
                {"text": "一", "families": ["FaceA"]},
                {"text": "！", "families": ["PingFang SC"]},
            ],
        }],
        glyph_store=store,
        ocr_fn=fake_ocr,
    )
    assert res1.paragraphs[0]["text"] == "天！"
    assert res1.paragraphs[0]["html"] == "天！"
    assert res1.stats["ocr_calls"] == 1
    assert res1.stats["cache_hits"] == 0
    assert store.size() == 1

    # Reload store from disk to verify persistence across restarts
    store2 = GlyphStore(tmp_path)
    res2 = decode_chapter_ocr(
        [{"family": "FaceB", "raw": font_ch2}],
        [{
            "index": 1,
            "text": chr(0x5555) + "！",
            "runs": [
                {"text": chr(0x5555), "families": ["FaceB"]},
                {"text": "！", "families": ["PingFang SC"]},
            ],
        }],
        glyph_store=store2,
        ocr_fn=fake_ocr,
    )
    assert res2.paragraphs[0]["text"] == "天！"
    assert res2.stats["ocr_calls"] == 0
    assert res2.stats["cache_hits"] == 1
    assert len(calls) == 1


def test_manual_glyph_override_takes_priority(tmp_path):
    raw = make_font("FaceA", {0x4E00: 430})
    face = load_face(0, {"family": "FaceA", "raw": raw})
    g_hash = glyph_fingerprint(face, face.cmap[0x4E00], flip_x=False)
    face.font.close()

    (tmp_path / "glyph_overrides.json").write_text(f'{{"{g_hash}": "道"}}', encoding="utf-8")
    store = GlyphStore(tmp_path)

    def should_not_be_called(_img):
        raise AssertionError("OCR should not be called when override exists")

    res = decode_chapter_ocr(
        [{"family": "FaceA", "raw": raw}],
        [{"index": 1, "text": "一", "runs": [{"text": "一", "families": ["FaceA"]}]}],
        glyph_store=store,
        ocr_fn=should_not_be_called,
    )
    assert res.paragraphs[0]["text"] == "道"
    assert res.stats["override_hits"] == 1


def test_select_face_does_not_hijack_system_font_plaintext_or_violate_unicode_range():
    face = make_font("DynFace", {0x4E00: 400, 0x4E01: 410})
    result = compose_chapter_font(
        [{"family": "DynFace", "raw": face, "unicode_range": "U+4E00"}],
        [{
            "index": 1,
            "text": "一丁一",
            "runs": [
                # In DynFace unicode-range -> encrypted
                {"text": "一", "families": ["DynFace"]},
                # Outside DynFace unicode-range -> must remain plain
                {"text": "丁", "families": ["DynFace"]},
                # Explicit system font -> must NOT be hijacked by DynFace
                {"text": "一", "families": ["PingFang SC", "sans-serif"]},
            ],
        }],
        page_families=["DynFace", "PingFang SC"],
    )
    assert result.paragraphs[0]["html"] == '<span class="qd-f0">一</span>丁一'
    assert result.stats["encoded_chars"] == 1
    assert result.stats["plain_chars"] == 2


def test_relay_dual_mode_ocr_and_composite_switching(tmp_path):
    face = make_font("ChapterFace", {0x4E00: 400})
    payload = {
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
    }

    relay = Relay(Settings(cache_dir=tmp_path, min_nav_interval=0, job_timeout=5, decode_mode="auto"))

    # 1. Auto mode with high-confidence OCR -> plain UTF-8, no fonts attached
    ch_ocr, _, _ = relay._process_chapter_payload("123", "456", payload, ocr_fn=lambda _img: ("剑", 0.96))
    assert ch_ocr["encrypted"] is False
    assert ch_ocr["decoded_from_encrypted"] is True
    assert ch_ocr["font_mode"] == "ocr-v1"
    assert "fonts" not in ch_ocr
    assert ch_ocr["paragraphs"][0]["text"] == "剑"
    assert ch_ocr["paragraphs"][0]["html"] == "剑"

    # 2. Auto mode with low-confidence OCR -> seamless fallback to composite-v4
    relay2 = Relay(Settings(cache_dir=tmp_path / "r2", min_nav_interval=0, job_timeout=5, decode_mode="auto"))
    ch_fb, _, _ = relay2._process_chapter_payload("123", "456", payload, ocr_fn=lambda _img: ("?", 0.20))
    assert ch_fb["encrypted"] is True
    assert ch_fb["font_mode"] == "composite-v4"
    assert len(ch_fb["fonts"]) == 1

    # 3. Explicit composite mode -> skips OCR entirely
    ch_comp, _, _ = relay._process_chapter_payload(
        "123", "456", payload, decode_mode="composite",
        ocr_fn=lambda _img: (_ for _ in ()).throw(AssertionError("OCR must not run in composite mode")),
    )
    assert ch_comp["encrypted"] is True
    assert ch_comp["font_mode"] == "composite-v4"
    assert ch_comp["paragraphs"][0]["html"] == '<span class="qd-f0">一</span>'


def test_settings_api_persists_decode_mode(tmp_path):
    settings = Settings(cache_dir=tmp_path, min_nav_interval=0, job_timeout=5, decode_mode="auto", ocr_backend="none")
    app = create_app(settings=settings)
    client = TestClient(app)

    r = client.get("/settings")
    assert r.status_code == 200
    body = r.json()
    assert body["decode_mode"] == "auto"
    assert body["ocr_available"] is False

    r2 = client.post("/settings", json={"decode_mode": "composite"})
    assert r2.status_code == 200
    assert r2.json()["decode_mode"] == "composite"

    # New Relay instance reads persisted runtime_settings.json
    relay_reloaded = Relay(settings)
    assert relay_reloaded.decode_mode == "composite"

    # Invalid mode returns 400
    r3 = client.post("/settings", json={"decode_mode": "invalid"})
    assert r3.status_code == 400
