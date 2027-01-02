"""On-demand rich-graphics video exporter (Pillow TrueType PNG overlay intervals + single-pass ffmpeg)."""

import json
from pathlib import Path
import subprocess
import tempfile

from . import config
from .narrate import parse_vtt

_REGULAR_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
)
_BOLD_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf",
)


def _load_font(size: int, bold: bool = False):
    from PIL import ImageFont
    candidates = _BOLD_FONT_CANDIDATES if bold else _REGULAR_FONT_CANDIDATES
    for path in candidates:
        if Path(path).is_file():
            return ImageFont.truetype(path, size=size)
    return ImageFont.load_default()


def _probe_video_info(video_path: Path) -> dict:
    raw = subprocess.check_output(
        [
            "ffprobe", "-v", "error",
            "-show_streams", "-show_format",
            "-of", "json", str(video_path),
        ],
        text=True,
    )
    info = json.loads(raw)
    streams = info.get("streams", [])
    v_stream = next((s for s in streams if s.get("codec_type") == "video"), None)
    if v_stream is None:
        raise RuntimeError(f"No video stream found in {video_path}")
    has_audio = any(s.get("codec_type") == "audio" for s in streams)
    duration = float(info.get("format", {}).get("duration") or v_stream.get("duration") or 0.0)
    return {
        "width": int(v_stream["width"]),
        "height": int(v_stream["height"]),
        "duration": duration,
        "has_audio": has_audio,
    }


def _load_cues_for_lang(capture_dir: Path, journey: dict, lang: str, narrated: bool) -> list:
    jdir = capture_dir / journey["name"]
    clean_lang = (lang or "en").strip().lower()
    cap_tracks = journey.get("captionTracks") or {}
    candidates = []
    if isinstance(cap_tracks, dict) and clean_lang in cap_tracks:
        candidates.append(capture_dir / cap_tracks[clean_lang])
    candidates.append(jdir / f"captions.{clean_lang}.json")
    for p in candidates:
        if p.is_file():
            data = config.load_json(p)
            cues = data.get("cues", []) if isinstance(data, dict) else (data if isinstance(data, list) else [])
            if cues:
                return [
                    {
                        "start": float(c.get("start", c.get("startSeconds", 0.0))),
                        "end": float(c.get("end", c.get("endSeconds", 0.0))),
                        "text": str(c.get("text", "")).strip(),
                    }
                    for c in cues
                    if str(c.get("text", "")).strip()
                ]
    vtt_candidates = []
    if narrated and journey.get("narratedCaptions"):
        vtt_candidates.append(capture_dir / journey["narratedCaptions"])
    if journey.get("captions"):
        vtt_candidates.append(capture_dir / journey["captions"])
    if narrated:
        vtt_candidates.append(jdir / "journey-narrated.vtt")
    vtt_candidates.append(jdir / "journey.vtt")
    for vtt in vtt_candidates:
        if vtt.is_file():
            return parse_vtt(vtt)
    return []


def _load_inputs_for_export(capture_dir: Path, journey: dict, narrated: bool) -> list:
    jdir = capture_dir / journey["name"]
    candidates = []
    if narrated:
        if journey.get("narratedInputs"):
            candidates.append(capture_dir / journey["narratedInputs"])
        candidates.append(jdir / "inputs-narrated.json")
    if journey.get("inputs"):
        candidates.append(capture_dir / journey["inputs"])
    candidates.append(jdir / "inputs.json")
    for p in candidates:
        if p.is_file():
            data = config.load_json(p)
            if isinstance(data, list):
                return data
    return []


def _input_state_key(ev):
    if not ev:
        return None
    kind = str(ev.get("kind", "key"))
    keys = tuple(str(k) for k in ev.get("keys", []))
    text = str(ev.get("text", ""))
    label = str(ev.get("label", ""))
    return (kind, keys, text, label)


def build_overlay_intervals(duration: float, cues: list, inputs: list,
                            show_subtitles: bool = True, show_keys: bool = True) -> list:
    """Computes the minimal sorted list of non-overlapping `(t0, t1, subtitle_text, input_event)` intervals."""
    if duration <= 0.0:
        return []
    active_cues = cues if show_subtitles else []
    active_inputs = inputs if show_keys else []
    bounds = {0.0, round(duration, 3)}
    for c in active_cues:
        s = max(0.0, min(duration, float(c["start"])))
        e = max(0.0, min(duration, float(c["end"])))
        if e > s:
            bounds.add(round(s, 3))
            bounds.add(round(e, 3))
    for ev in active_inputs:
        s = max(0.0, min(duration, float(ev.get("startSeconds", 0.0))))
        e = max(0.0, min(duration, float(ev.get("endSeconds", s))))
        if e > s:
            bounds.add(round(s, 3))
            bounds.add(round(e, 3))

    sorted_pts = sorted(bounds)
    intervals = []
    for i in range(len(sorted_pts) - 1):
        t0 = sorted_pts[i]
        t1 = sorted_pts[i + 1]
        if t1 - t0 < 0.02:
            continue
        mid = (t0 + t1) * 0.5
        sub = None
        for c in active_cues:
            if float(c["start"]) <= mid < float(c["end"]):
                sub = str(c["text"]).strip() or None
                break
        inp = None
        for ev in active_inputs:
            if float(ev.get("startSeconds", 0.0)) <= mid < float(ev.get("endSeconds", 0.0)):
                inp = ev
                break
        if sub is None and inp is None:
            continue
        if (intervals and intervals[-1][2] == sub
                and _input_state_key(intervals[-1][3]) == _input_state_key(inp)
                and abs(intervals[-1][1] - t0) < 0.005):
            prev = intervals[-1]
            intervals[-1] = (prev[0], t1, prev[2], prev[3])
        else:
            intervals.append((t0, t1, sub, inp))
    return intervals


def _wrap_text(draw, text: str, font, max_width: float) -> list:
    words = text.split()
    if not words:
        return []
    lines = []
    current = words[0]
    for word in words[1:]:
        candidate = current + " " + word
        if draw.textlength(candidate, font=font) <= max_width:
            current = candidate
        else:
            lines.append(current)
            current = word
    lines.append(current)
    return lines


def render_overlay_png(width: int, height: int, subtitle_text, input_event, out_path: Path) -> None:
    """Renders a transparent RGBA PNG matching the gallery's frosted-glass subtitle card + Retina keycaps."""
    from PIL import Image, ImageDraw

    img = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img, "RGBA")
    scale = max(0.35, min(2.5, height / 1000.0))

    bottom_anchor = height - max(12, round(52 * scale))
    key_bottom = bottom_anchor

    if subtitle_text:
        font = _load_font(max(10, round(24 * scale)), bold=False)
        pad_x = max(8, round(26 * scale))
        pad_y = max(6, round(15 * scale))
        accent_w = max(3, round(5 * scale))
        radius = max(5, round(12 * scale))
        max_card_w = max(60, int(width * 0.80))
        max_text_w = max(32, max_card_w - pad_x * 2 - accent_w)

        lines = _wrap_text(draw, subtitle_text, font, max_text_w)
        line_h = max(12, round(32 * scale))
        content_w = max((draw.textlength(line, font=font) for line in lines), default=0.0)
        card_w = min(max_card_w, int(round(content_w)) + pad_x * 2 + accent_w)
        card_h = len(lines) * line_h + pad_y * 2

        x0 = (width - card_w) // 2
        y0 = max(4, bottom_anchor - card_h)
        x1 = x0 + card_w
        y1 = y0 + card_h

        # Soft drop shadow
        shadow_off = max(2, round(4 * scale))
        draw.rounded_rectangle(
            [x0, y0 + shadow_off, x1, y1 + shadow_off],
            radius=radius,
            fill=(0, 0, 0, 105),
        )
        # Frosted dark glass card
        draw.rounded_rectangle(
            [x0, y0, x1, y1],
            radius=radius,
            fill=(13, 17, 24, 222),
            outline=(255, 255, 255, 44),
            width=max(1, round(1.2 * scale)),
        )
        # Blue left accent bar (inset cleanly inside the rounded left edge)
        bar_inset = max(2, round(4 * scale))
        draw.rounded_rectangle(
            [x0 + bar_inset, y0 + bar_inset + 2, x0 + bar_inset + accent_w, y1 - bar_inset - 2],
            radius=max(1, accent_w // 2),
            fill=(79, 140, 255, 255),
        )

        text_x = x0 + bar_inset + accent_w + max(6, round(18 * scale))
        text_y = y0 + pad_y
        for line in lines:
            bbox = draw.textbbox((0, 0), line, font=font)
            lh = bbox[3] - bbox[1]
            draw.text(
                (text_x, text_y + max(0, (line_h - lh) // 2 - bbox[1])),
                line,
                font=font,
                fill=(241, 245, 249, 255),
            )
            text_y += line_h

        key_bottom = y0 - max(8, round(18 * scale))

    if input_event:
        kind = str(input_event.get("kind", "key"))
        if kind == "type":
            typed_text = str(input_event.get("text") or input_event.get("label") or "").strip()
            if typed_text:
                tag_font = _load_font(max(9, round(16 * scale)), bold=True)
                body_font = _load_font(max(10, round(22 * scale)), bold=True)
                tag = "TYPE"
                dot_r = max(3, round(5.5 * scale))
                gap = max(5, round(10 * scale))
                pad_x = max(8, round(20 * scale))
                pad_y = max(5, round(11 * scale))
                tag_w = draw.textlength(tag, font=tag_font)
                body_w = draw.textlength(typed_text, font=body_font)
                pill_h = max(18, round(30 * scale)) + pad_y * 2
                pill_w = min(int(width * 0.85), int(round(pad_x * 2 + dot_r * 2 + gap * 2 + tag_w + body_w)))
                x0 = (width - pill_w) // 2
                y0 = max(4, key_bottom - pill_h)
                x1 = x0 + pill_w
                y1 = y0 + pill_h
                rad = pill_h // 2

                draw.rounded_rectangle(
                    [x0, y0 + max(2, round(3 * scale)), x1, y1 + max(2, round(3 * scale))],
                    radius=rad,
                    fill=(0, 0, 0, 95),
                )
                draw.rounded_rectangle(
                    [x0, y0, x1, y1],
                    radius=rad,
                    fill=(12, 24, 22, 234),
                    outline=(52, 211, 153, 195),
                    width=max(1, round(1.5 * scale)),
                )
                dot_cx = x0 + pad_x + dot_r
                dot_cy = y0 + pill_h // 2
                draw.ellipse(
                    [dot_cx - dot_r, dot_cy - dot_r, dot_cx + dot_r, dot_cy + dot_r],
                    fill=(34, 197, 94, 255),
                )
                tag_x = dot_cx + dot_r + gap
                tb = draw.textbbox((0, 0), tag, font=tag_font)
                draw.text(
                    (tag_x, dot_cy - (tb[3] - tb[1]) // 2 - tb[1]),
                    tag,
                    font=tag_font,
                    fill=(110, 231, 183, 255),
                )
                body_x = tag_x + tag_w + gap
                bb = draw.textbbox((0, 0), typed_text, font=body_font)
                draw.text(
                    (body_x, dot_cy - (bb[3] - bb[1]) // 2 - bb[1]),
                    typed_text,
                    font=body_font,
                    fill=(248, 250, 252, 255),
                )
        else:
            keys = [str(k).strip() for k in (input_event.get("keys") or []) if str(k).strip()]
            if not keys:
                label = str(input_event.get("label", "")).strip()
                keys = [label] if label else []
            if keys:
                key_font = _load_font(max(10, round(22 * scale)), bold=True)
                plus_font = _load_font(max(9, round(20 * scale)), bold=True)
                pad_x = max(7, round(18 * scale))
                pad_y = max(4, round(10 * scale))
                bevel = max(2, round(4 * scale))
                cap_gap = max(4, round(10 * scale))
                cap_h = max(18, round(28 * scale)) + pad_y * 2
                cap_rad = max(5, round(9 * scale))
                plus_w = draw.textlength("+", font=plus_font)

                widths = [max(cap_h, int(round(draw.textlength(k, font=key_font))) + pad_x * 2) for k in keys]
                total_w = sum(widths) + (len(keys) - 1) * (cap_gap * 2 + int(round(plus_w)))
                cx = (width - total_w) // 2
                y0 = max(4, key_bottom - cap_h - bevel)
                y1 = y0 + cap_h

                for idx, (k, cw) in enumerate(zip(keys, widths)):
                    # Shadow + 3D bottom bevel
                    draw.rounded_rectangle(
                        [cx, y0 + bevel + 2, cx + cw, y1 + bevel + 2],
                        radius=cap_rad,
                        fill=(0, 0, 0, 100),
                    )
                    draw.rounded_rectangle(
                        [cx, y0 + bevel, cx + cw, y1 + bevel],
                        radius=cap_rad,
                        fill=(18, 22, 32, 248),
                        outline=(148, 163, 184, 70),
                        width=1,
                    )
                    # Keycap face
                    draw.rounded_rectangle(
                        [cx, y0, cx + cw, y1],
                        radius=cap_rad,
                        fill=(35, 43, 58, 246),
                        outline=(255, 255, 255, 88),
                        width=max(1, round(1.2 * scale)),
                    )
                    kb = draw.textbbox((0, 0), k, font=key_font)
                    draw.text(
                        (cx + (cw - (kb[2] - kb[0])) // 2 - kb[0],
                         y0 + (cap_h - (kb[3] - kb[1])) // 2 - kb[1]),
                        k,
                        font=key_font,
                        fill=(248, 250, 252, 255),
                    )
                    cx += cw
                    if idx + 1 < len(keys):
                        pb = draw.textbbox((0, 0), "+", font=plus_font)
                        pw = pb[2] - pb[0]
                        ph = pb[3] - pb[1]
                        px = cx + cap_gap
                        py = y0 + (cap_h - ph) // 2 - pb[1]
                        badge_r = max(9, round(15 * scale))
                        bcx = int(round(cx + cap_gap + plus_w * 0.5))
                        bcy = y0 + cap_h // 2
                        draw.ellipse(
                            [bcx - badge_r, bcy - badge_r, bcx + badge_r, bcy + badge_r],
                            fill=(15, 23, 42, 196),
                        )
                        draw.text((bcx - pw // 2 - pb[0], py), "+", font=plus_font, fill=(248, 250, 252, 255))
                        cx += cap_gap * 2 + int(round(plus_w))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    img.save(out_path, format="PNG")


def export_burned_video(
    capture_dir: Path,
    journey_name: str,
    out_mp4: Path,
    lang: str = "en",
    show_keys: bool = True,
    show_subtitles: bool = True,
    narrated: bool = True,
) -> dict:
    """Exports an MP4 with crisp Pillow-rendered subtitle cards and keycap/typing badges in one ffmpeg pass."""
    capture_dir = Path(capture_dir)
    out_mp4 = Path(out_mp4)
    manifest_path = capture_dir / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"No manifest.json in {capture_dir}")
    manifest = config.load_json(manifest_path)
    journey = next((j for j in manifest.get("journeys", []) if j.get("name") == journey_name), None)
    if journey is None:
        raise ValueError(f"Journey {journey_name!r} not found in {manifest_path}")

    video_rel = (journey.get("narratedVideo") if narrated else None) or journey.get("video")
    if not video_rel:
        raise ValueError(f"Journey {journey_name!r} has no video in {manifest_path}")
    src_mp4 = capture_dir / video_rel
    if not src_mp4.is_file():
        raise FileNotFoundError(f"Video file not found: {src_mp4}")

    using_narrated = bool(narrated and journey.get("narratedVideo") and video_rel == journey.get("narratedVideo"))
    info = _probe_video_info(src_mp4)
    cues = _load_cues_for_lang(capture_dir, journey, lang, narrated=using_narrated) if show_subtitles else []
    inputs = _load_inputs_for_export(capture_dir, journey, narrated=using_narrated) if show_keys else []
    intervals = build_overlay_intervals(
        info["duration"], cues, inputs, show_subtitles=show_subtitles, show_keys=show_keys
    )

    out_mp4.parent.mkdir(parents=True, exist_ok=True)
    if not intervals:
        cmd = [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-i", str(src_mp4),
            "-c:v", "libx264", "-preset", "fast", "-crf", "20", "-pix_fmt", "yuv420p",
            "-movflags", "+faststart",
        ]
        if info["has_audio"]:
            cmd.extend(["-c:a", "copy"])
        cmd.append(str(out_mp4))
        subprocess.run(cmd, check=True)
        return {"output": str(out_mp4), "intervals": 0, "uniqueOverlays": 0, "size": (info["width"], info["height"])}

    with tempfile.TemporaryDirectory(prefix="visual-gallery-overlays-") as tmp:
        tmp_dir = Path(tmp)
        state_to_idx = {}
        state_windows = {}
        overlay_files = []
        for t0, t1, sub, inp in intervals:
            key = (sub, _input_state_key(inp))
            idx = state_to_idx.get(key)
            if idx is None:
                idx = len(overlay_files)
                state_to_idx[key] = idx
                png_path = tmp_dir / f"overlay-{idx:03d}.png"
                render_overlay_png(info["width"], info["height"], sub, inp, png_path)
                overlay_files.append(png_path)
                state_windows[idx] = []
            state_windows[idx].append((t0, t1))

        cmd = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-i", str(src_mp4)]
        for png in overlay_files:
            cmd.extend(["-i", str(png)])

        fc_parts = []
        prev_label = "[0:v]"
        for idx in range(len(overlay_files)):
            enable_expr = "+".join(f"between(t,{s:.3f},{e:.3f})" for s, e in state_windows[idx])
            out_label = "[vout]" if idx == len(overlay_files) - 1 else f"[v{idx}]"
            fc_parts.append(f"{prev_label}[{idx + 1}:v]overlay=0:0:enable='{enable_expr}'{out_label}")
            prev_label = out_label

        cmd.extend([
            "-filter_complex", ";".join(fc_parts),
            "-map", "[vout]",
        ])
        if info["has_audio"]:
            cmd.extend(["-map", "0:a?", "-c:a", "copy"])
        cmd.extend([
            "-c:v", "libx264", "-preset", "fast", "-crf", "20",
            "-pix_fmt", "yuv420p",
            "-movflags", "+faststart",
            str(out_mp4),
        ])
        subprocess.run(cmd, check=True)

    return {
        "output": str(out_mp4),
        "intervals": len(intervals),
        "uniqueOverlays": len(overlay_files),
        "size": (info["width"], info["height"]),
        "lang": lang,
    }


def cmd_export_video(args) -> int:
    stats = export_burned_video(
        capture_dir=args.capture_dir.resolve(),
        journey_name=args.journey,
        out_mp4=args.out.resolve(),
        lang=args.lang,
        show_keys=not args.no_keys,
        show_subtitles=not args.no_subtitles,
        narrated=not args.silent,
    )
    print(
        f"Exported {stats['output']} "
        f"({stats['size'][0]}x{stats['size'][1]}, {stats['intervals']} intervals, "
        f"{stats['uniqueOverlays']} unique overlays)"
    )
    return 0
