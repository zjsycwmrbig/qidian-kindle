"""Lightweight glyph-level OCR decoder with persistent outline-fingerprint cache.

Decodes Qidian's per-chapter dynamic obfuscated fonts into plain UTF-8 text on
the bridge server so Kindle KOReader can render normal lightweight HTML with the
user's own fonts, search, and dictionary lookup.

Pipeline per unique (face, codepoint, flip_x):
  1. Decompose + normalize glyph outlines to a 1000-UPM grid -> SHA-256 fingerprint.
  2. L1 lookup: manual overrides (glyph_overrides.json) -> persistent glyph cache
     (glyph_cache.json). Across chapters, identical master glyphs hit in 0ms.
  3. L2 miss: render crisp antialiased 64x64 single-glyph bitmap via Pillow +
     FreeType (converting WOFF2/WOFF to TTF in-memory) and run lightweight OCR
     recognition (RapidOCR rec-only or macOS Vision, or an injected test callable).
"""
from __future__ import annotations

import hashlib
import json
import logging
import sys
import threading
from dataclasses import dataclass
from io import BytesIO
from pathlib import Path
from typing import Any, Callable

from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.pens.transformPen import TransformPen
from PIL import Image, ImageDraw, ImageFont

from .fonts import Face, _family_list, _xml_escape, load_face, paragraph_runs, select_face

log = logging.getLogger("qidian.decoder")

OcrCallable = Callable[[Image.Image], tuple[str, float]]


@dataclass
class DecodedChapter:
    paragraphs: list[dict[str, Any]]
    stats: dict[str, Any]


class GlyphStore:
    """Thread-safe persistent glyph-hash -> character cache + manual overrides."""

    def __init__(self, cache_dir: Path | None):
        self._dir = cache_dir
        self._lock = threading.Lock()
        self._cache: dict[str, dict[str, Any]] = {}
        self._overrides: dict[str, str] = {}
        self._dirty = False
        self._load()

    @property
    def cache_path(self) -> Path | None:
        return (self._dir / "glyph_cache.json") if self._dir else None

    @property
    def overrides_path(self) -> Path | None:
        return (self._dir / "glyph_overrides.json") if self._dir else None

    def _load(self) -> None:
        if self.cache_path and self.cache_path.is_file():
            try:
                raw = json.loads(self.cache_path.read_text(encoding="utf-8"))
                if isinstance(raw, dict):
                    self._cache = raw
            except Exception as e:  # noqa: BLE001
                log.warning("glyph_cache_load_failed err=%s", e)
        if self.overrides_path and self.overrides_path.is_file():
            try:
                raw = json.loads(self.overrides_path.read_text(encoding="utf-8"))
                if isinstance(raw, dict):
                    self._overrides = {str(k): str(v) for k, v in raw.items() if str(v)}
            except Exception as e:  # noqa: BLE001
                log.warning("glyph_overrides_load_failed err=%s", e)

    def size(self) -> int:
        with self._lock:
            return len(self._cache)

    def get(self, glyph_hash: str) -> tuple[str, float, str] | None:
        with self._lock:
            if glyph_hash in self._overrides:
                return self._overrides[glyph_hash], 1.0, "override"
            rec = self._cache.get(glyph_hash)
            if isinstance(rec, dict) and rec.get("char"):
                return str(rec["char"]), float(rec.get("confidence", 1.0)), str(rec.get("backend", "cache"))
        return None

    def put(self, glyph_hash: str, char: str, confidence: float, backend: str) -> None:
        if not char:
            return
        with self._lock:
            self._cache[glyph_hash] = {
                "char": char,
                "confidence": round(float(confidence), 4),
                "backend": backend,
            }
            self._dirty = True

    def flush(self) -> None:
        with self._lock:
            if not self._dirty or not self.cache_path:
                return
            data = dict(self._cache)
            self._dirty = False
        try:
            self.cache_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.cache_path.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
            tmp.replace(self.cache_path)
        except Exception as e:  # noqa: BLE001
            log.warning("glyph_cache_save_failed err=%s", e)


class _OcrEngineManager:
    """Lazy singleton manager for lightweight local OCR backends."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._rapid: Any = None
        self._rapid_checked = False
        self._vision_checked = False
        self._vision_ok = False

    def _init_rapidocr(self) -> Any:
        if not self._rapid_checked:
            self._rapid_checked = True
            try:
                from rapidocr_onnxruntime import RapidOCR  # type: ignore[import-not-found]
                # Disable angle classifier and detector when invoking rec-only for speed.
                self._rapid = RapidOCR(det_use_cuda=False, cls_use_cuda=False, rec_use_cuda=False)
                log.info("ocr_backend_loaded backend=rapidocr")
            except Exception as e:  # noqa: BLE001
                log.info("ocr_backend_unavailable backend=rapidocr err=%s", e)
                self._rapid = None
        return self._rapid

    def _check_vision(self) -> bool:
        if not self._vision_checked:
            self._vision_checked = True
            if sys.platform == "darwin":
                try:
                    import Quartz  # type: ignore[import-not-found]  # noqa: F401
                    import Vision  # type: ignore[import-not-found]  # noqa: F401
                    self._vision_ok = True
                    log.info("ocr_backend_loaded backend=vision")
                except Exception:  # noqa: BLE001
                    self._vision_ok = False
        return self._vision_ok

    def resolve_backend(self, preference: str = "auto") -> tuple[str, OcrCallable] | None:
        pref = (preference or "auto").strip().lower()
        if pref == "none":
            return None
        with self._lock:
            order = (
                ["rapidocr", "vision"] if pref == "auto"
                else ([pref] if pref in ("rapidocr", "vision") else ["rapidocr", "vision"])
            )
            for name in order:
                if name == "rapidocr":
                    engine = self._init_rapidocr()
                    if engine is not None:
                        return "rapidocr", self._make_rapid_fn(engine)
                elif name == "vision":
                    if self._check_vision():
                        return "vision", self._recognize_vision
        return None

    def available_backend_name(self, preference: str = "auto") -> str | None:
        resolved = self.resolve_backend(preference)
        return resolved[0] if resolved else None

    @staticmethod
    def _make_rapid_fn(engine: Any) -> OcrCallable:
        def _recognize(img: Image.Image) -> tuple[str, float]:
            # Convert to RGB numpy-compatible array via Pillow (rapidocr accepts PIL/bytes/ndarray)
            import numpy as np  # type: ignore[import-not-found]
            arr = np.asarray(img.convert("RGB"))
            # Fast rec-only path (skips text detection for centered single glyphs)
            try:
                res, _ = engine(arr, use_det=False, use_cls=False, use_rec=True)
            except TypeError:
                res, _ = engine(arr)
            if not res:
                return "", 0.0
            # RapidOCR rec-only returns [[text, score]] or [(text, score)];
            # det+rec returns [[box, text, score], ...].
            first = res[0]
            if isinstance(first, (list, tuple)):
                if len(first) == 2 and isinstance(first[0], str):
                    return first[0].strip(), float(first[1])
                if len(first) >= 3 and isinstance(first[1], str):
                    return first[1].strip(), float(first[2])
            return "", 0.0

        return _recognize

    @staticmethod
    def _recognize_vision(img: Image.Image) -> tuple[str, float]:
        import Quartz  # type: ignore[import-not-found]
        import Vision  # type: ignore[import-not-found]
        buf = BytesIO()
        img.convert("RGB").save(buf, format="PNG")
        ns_data = Quartz.CFDataCreate(None, buf.getvalue(), len(buf.getvalue()))
        handler = Vision.VNImageRequestHandler.alloc().initWithData_options_(ns_data, None)
        req = Vision.VNRecognizeTextRequest.alloc().init()
        req.setRecognitionLanguages_(["zh-Hans", "zh-Hant", "en-US"])
        req.setRecognitionLevel_(Vision.VNRequestTextRecognitionLevelAccurate)
        req.setUsesLanguageCorrection_(False)
        ok, _err = handler.performRequests_error_([req], None)
        if not ok:
            return "", 0.0
        obs = req.results() or []
        if not obs:
            return "", 0.0
        cand = obs[0].topCandidates_(1)
        if not cand:
            return "", 0.0
        return str(cand[0].string() or "").strip(), float(cand[0].confidence())


_OCR_MANAGER = _OcrEngineManager()


def available_ocr_backend(preference: str = "auto") -> str | None:
    return _OCR_MANAGER.available_backend_name(preference)


def glyph_fingerprint(face: Face, source_name: str, flip_x: bool = False) -> str:
    """Compute a stable SHA-256 fingerprint of a glyph's normalized outline."""
    glyph_set = face.font.getGlyphSet()
    advance, _lsb = face.font["hmtx"][source_name]
    scale = 1000.0 / float(face.upm or 1000)

    rec = DecomposingRecordingPen(glyph_set)
    if flip_x:
        matrix = (-scale, 0.0, 0.0, scale, advance * scale, 0.0)
    else:
        matrix = (scale, 0.0, 0.0, scale, 0.0, 0.0)
    glyph_set[source_name].draw(TransformPen(rec, matrix))

    h = hashlib.sha256()
    for op, pts in rec.value:
        h.update(op.encode("ascii"))
        h.update(b":")
        for pt in pts:
            if pt is None:
                h.update(b"N;")
            elif isinstance(pt, (tuple, list)) and len(pt) == 2:
                h.update(f"{int(round(pt[0]))},{int(round(pt[1]))};".encode("ascii"))
            else:
                h.update(f"{pt};".encode("ascii"))
        h.update(b"|")
    return h.hexdigest()[:20]


def _face_ttf_bytes(face: Face) -> bytes:
    """Return uncompressed TTF/OTF bytes suitable for Pillow/FreeType rendering."""
    raw = face.raw
    if len(raw) >= 4 and raw[:4] in (b"\x00\x01\x00\x00", b"true", b"OTTO"):
        return raw
    buf = BytesIO()
    orig_flavor = face.font.flavor
    try:
        face.font.flavor = None
        face.font.save(buf)
        return buf.getvalue()
    finally:
        face.font.flavor = orig_flavor


def render_glyph_image(
    face: Face,
    cp: int,
    *,
    flip_x: bool = False,
    canvas_size: int = 72,
    font_px: int = 48,
    pil_font: ImageFont.FreeTypeFont | None = None,
) -> Image.Image:
    """Render a single obfuscated glyph centered on a crisp white canvas."""
    if pil_font is None:
        pil_font = ImageFont.truetype(BytesIO(_face_ttf_bytes(face)), size=font_px)

    img = Image.new("L", (canvas_size, canvas_size), color=255)
    draw = ImageDraw.Draw(img)
    ch = chr(cp)
    try:
        bbox = draw.textbbox((0, 0), ch, font=pil_font)
        bw = max(1, bbox[2] - bbox[0])
        bh = max(1, bbox[3] - bbox[1])
        x = (canvas_size - bw) / 2.0 - bbox[0]
        y = (canvas_size - bh) / 2.0 - bbox[1]
        draw.text((x, y), ch, fill=0, font=pil_font)
    except Exception:  # noqa: BLE001
        draw.text((12, 12), ch, fill=0, font=pil_font)

    if flip_x:
        img = img.transpose(Image.FLIP_LEFT_RIGHT)
    return img.convert("RGB")


def decode_chapter_ocr(
    font_inputs: list[dict[str, Any]],
    paragraphs: list[dict[str, Any]],
    *,
    page_families: list[str] | None = None,
    glyph_store: GlyphStore | None = None,
    ocr_backend: str = "auto",
    min_confidence: float = 0.80,
    ocr_fn: OcrCallable | None = None,
) -> DecodedChapter:
    """Decode font-encrypted chapter paragraphs into plain UTF-8 text."""
    faces: list[Face] = []
    try:
        for index, item in enumerate(font_inputs):
            faces.append(load_face(index, item))
        if not faces:
            raise ValueError("no dynamic font faces")

        normalized_page_families = _family_list(page_families)

        # Resolve every unique (face_index, cp, flip_x) triple used in the chapter.
        unique_keys: list[tuple[int, int, bool]] = []
        seen_keys: set[tuple[int, int, bool]] = set()
        encoded_chars = 0
        plain_chars = 0
        for paragraph in paragraphs:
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
                        plain_chars += 1
                        continue
                    encoded_chars += 1
                    key = (face.index, cp, run.get("flip_x") is True)
                    if key not in seen_keys:
                        seen_keys.add(key)
                        unique_keys.append(key)

        if not unique_keys:
            raise ValueError("no encrypted glyphs selected for OCR decoding")

        backend_name = "custom"
        recognize: OcrCallable | None = ocr_fn
        if recognize is None:
            resolved = _OCR_MANAGER.resolve_backend(ocr_backend)
            if resolved is not None:
                backend_name, recognize = resolved

        # Decode each unique glyph via L1 fingerprint cache -> L2 OCR.
        key_to_char: dict[tuple[int, int, bool], str] = {}
        pil_fonts: dict[int, ImageFont.FreeTypeFont] = {}
        cache_hits = 0
        override_hits = 0
        ocr_calls = 0
        low_confidence = 0
        failed = 0

        for key in unique_keys:
            face_index, cp, flip_x = key
            face = faces[face_index]
            source_name = face.cmap[cp]
            g_hash = glyph_fingerprint(face, source_name, flip_x=flip_x)

            cached = glyph_store.get(g_hash) if glyph_store else None
            if cached is not None:
                ch_val, conf, src = cached
                key_to_char[key] = ch_val
                if src == "override":
                    override_hits += 1
                else:
                    cache_hits += 1
                if conf < min_confidence:
                    low_confidence += 1
                continue

            if recognize is None:
                raise RuntimeError("no OCR backend available (install rapidocr-onnxruntime or switch to composite mode)")

            if face_index not in pil_fonts:
                pil_fonts[face_index] = ImageFont.truetype(BytesIO(_face_ttf_bytes(face)), size=48)
            img = render_glyph_image(face, cp, flip_x=flip_x, pil_font=pil_fonts[face_index])
            text_out, conf = recognize(img)
            ocr_calls += 1

            # Take the first non-whitespace character if OCR returned a single-char string.
            cleaned = "".join(text_out.split())
            if len(cleaned) >= 1:
                decoded_ch = cleaned[0]
                key_to_char[key] = decoded_ch
                if conf >= min_confidence:
                    if glyph_store:
                        glyph_store.put(g_hash, decoded_ch, conf, backend_name)
                else:
                    low_confidence += 1
                    log.info(
                        "ocr_low_conf hash=%s cp=U+%04X pred=%r conf=%.3f",
                        g_hash, cp, decoded_ch, conf,
                    )
            else:
                failed += 1
                low_confidence += 1
                key_to_char[key] = chr(cp)
                log.warning("ocr_empty hash=%s cp=U+%04X", g_hash, cp)

        if glyph_store:
            glyph_store.flush()

        # Reconstruct plain UTF-8 paragraphs.
        decoded_paragraphs: list[dict[str, Any]] = []
        for paragraph in paragraphs:
            chars: list[str] = []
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
                        chars.append(ch)
                    else:
                        chars.append(key_to_char[(face.index, cp, run.get("flip_x") is True)])
            plain_text = "".join(chars)
            rendered = dict(paragraph)
            rendered.pop("runs", None)
            rendered.pop("visible_text", None)
            rendered["text"] = plain_text
            rendered["html"] = _xml_escape(plain_text)
            decoded_paragraphs.append(rendered)

        total_unique = len(unique_keys)
        low_conf_ratio = round(low_confidence / total_unique, 4) if total_unique else 0.0
        return DecodedChapter(
            paragraphs=decoded_paragraphs,
            stats={
                "backend": backend_name if ocr_calls > 0 else "cache",
                "faces": len(faces),
                "unique_glyphs": total_unique,
                "encoded_chars": encoded_chars,
                "plain_chars": plain_chars,
                "cache_hits": cache_hits,
                "override_hits": override_hits,
                "ocr_calls": ocr_calls,
                "low_confidence": low_confidence,
                "failed": failed,
                "low_conf_ratio": low_conf_ratio,
            },
        )
    finally:
        for face in faces:
            face.font.close()
