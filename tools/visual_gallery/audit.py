"""Automated quality linter for recorded walkthrough videos and narration timing."""

import json
from pathlib import Path
import subprocess

from . import config
from .narrate import _probe_duration, _wav_duration, default_tts_voice, tts_cache_wav

def audit_journey(capture_dir: Path, journey: dict, cache_dir: Path = None,
                  check_frames: bool = False, max_burst_seconds: float = 16.0) -> list:
    """Audits a recorded walkthrough journey for video/narration quality regressions."""
    if cache_dir is None:
        cache_dir = config.DEFAULT_TTS_CACHE
    warnings = []
    name = journey["name"]
    tier = journey.get("tier") or ("qa" if name in config.QA_JOURNEYS else "walkthrough")
    if tier == "qa" or not journey.get("video"):
        return warnings

    jdir = capture_dir / name
    events_path = jdir / "events.json"
    src_mp4 = capture_dir / journey["video"]
    events = config.load_json(events_path) if events_path.is_file() else []
    cues = [e for e in events if e.get("kind") == "step" and str(e.get("text", "")).strip()]

    if not cues:
        warnings.append("no milestone narration cues recorded in events.json")
    else:
        orig_dur = _probe_duration(src_mp4) if src_mp4.is_file() else float(cues[-1].get("endSeconds", 0.0))
        engine = journey.get("ttsEngine") or "kokoro"
        voice = journey.get("ttsVoice") or default_tts_voice(engine)
        for i, cue in enumerate(cues):
            text = str(cue.get("text", "")).strip()
            phase = str(cue.get("phase", "after"))
            hold_sec = float(cue.get("holdSeconds", 0.0))
            start_s = float(cue.get("startSeconds", 0.0))
            next_s = float(cues[i + 1].get("startSeconds", orig_dur)) if i + 1 < len(cues) else orig_dur
            span = max(0.0, next_s - start_s)

            if text.lower() == "launch":
                warnings.append(f"cue {i + 1}: boilerplate 'Launch' cue at {start_s:.1f}s")
            elif len(text.split()) <= 4:
                warnings.append(f"cue {i + 1}: terse non-explanatory cue ({text!r})")

            limit = max_burst_seconds if phase == "before" else max(8.0, max_burst_seconds - 4.0)
            active_span = span if phase == "before" else max(0.0, span - (hold_sec or 1.8))
            if active_span > limit:
                warnings.append(
                    f"cue {i + 1} ({start_s:.1f}s): long un-narrated burst ({active_span:.1f}s > {limit:.1f}s)"
                )

            if phase == "after" and hold_sec <= 0.0 and span > 2.5 and journey.get("narratedVideo"):
                wav = tts_cache_wav(cache_dir, engine, voice, text)
                if wav.is_file():
                    tts_dur = _wav_duration(wav)
                    if tts_dur > 2.2 and (span - 1.8) > 0.5:
                        warnings.append(
                            f"cue {i + 1} ({start_s:.1f}s): legacy 'after' cue ({tts_dur:.1f}s TTS) may bleed into next action"
                        )

    vid_steps = [s for s in journey.get("steps", []) if s.get("inVideo", True)]
    for i in range(1, len(vid_steps)):
        prev_t = float(vid_steps[i - 1].get("videoTimeSeconds", 0.0))
        curr_t = float(vid_steps[i].get("videoTimeSeconds", 0.0))
        if abs(curr_t - prev_t) < 0.05:
            warnings.append(
                f"step '{vid_steps[i]['name']}': 0.0s gap after '{vid_steps[i - 1]['name']}' (possible teleport)"
            )

    if check_frames and src_mp4.is_file():
        probe = json.loads(subprocess.check_output(
            ["ffprobe", "-v", "error", "-select_streams", "v:0",
             "-show_entries", "stream=width,height", "-of", "json", str(src_mp4)],
            text=True,
        ))
        streams = probe.get("streams", [])
        if streams:
            w = int(streams[0]["width"])
            h = int(streams[0]["height"])
            if w >= 1200 and h >= 700:
                raw = subprocess.check_output(
                    ["ffmpeg", "-v", "error", "-i", str(src_mp4),
                     "-vf", "fps=2", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"]
                )
                fb = w * h * 3
                n_frames = len(raw) // fb
                pts = [(50, 50), (50, h // 2), (w - 50, h // 2), (w // 2, 50)]
                hits = 0
                for fi in range(n_frames):
                    off = fi * fb
                    if all(
                        abs(raw[off + (y * w + x) * 3] - 24) <= 6
                        and abs(raw[off + (y * w + x) * 3 + 1] - 26) <= 6
                        and abs(raw[off + (y * w + x) * 3 + 2] - 31) <= 6
                        for x, y in pts
                    ):
                        hits += 1
                if hits > 0:
                    warnings.append(f"video contains {hits} letterboxed resize frame(s) (#181A1F border)")

    return warnings


def audit_capture_dir(capture_dir: Path, only: set = None, cache_dir: Path = None,
                      check_frames: bool = False, max_burst_seconds: float = 16.0,
                      flagships: bool = False) -> dict:
    if cache_dir is None:
        cache_dir = config.DEFAULT_TTS_CACHE
    manifest_path = capture_dir / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"No manifest.json in {capture_dir}")
    manifest = config.load_json(manifest_path)
    allowed = only
    if flagships:
        flagship_set = config.resolve_flagship_journeys(manifest)
        allowed = flagship_set if allowed is None else (allowed & flagship_set)
    results = {}
    for j in manifest.get("journeys", []):
        if allowed is not None and j["name"] not in allowed:
            continue
        tier = j.get("tier") or ("qa" if j["name"] in config.QA_JOURNEYS else "walkthrough")
        if tier == "qa" or not j.get("video"):
            continue
        results[j["name"]] = audit_journey(
            capture_dir, j, cache_dir=cache_dir, check_frames=check_frames, max_burst_seconds=max_burst_seconds
        )
    return results


def cmd_audit(args) -> int:
    only = {name.strip() for item in (args.only or []) for name in item.split(",") if name.strip()} or None
    results = audit_capture_dir(
        args.capture_dir.resolve(),
        only=only,
        cache_dir=args.cache_dir.resolve(),
        check_frames=args.check_frames,
        max_burst_seconds=args.max_burst,
        flagships=getattr(args, "flagships", False),
    )
    total_warnings = 0
    for name, warns in results.items():
        if warns:
            total_warnings += len(warns)
            print(f"WARN {name} ({len(warns)}):")
            for w in warns:
                print(f"  - {w}")
        else:
            print(f"OK   {name}")
    print(f"Audited {len(results)} walkthrough video(s): {total_warnings} warning(s)")
    return 1 if (args.strict and total_warnings > 0) else 0

