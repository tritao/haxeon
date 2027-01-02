"""Offline hash-cached TTS narration (Kokoro-82M / Edge-TTS / mock) and ffmpeg freeze-pad muxing."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import wave

from . import config

LANGUAGE_LABELS = {
    "en": "English",
    "pt": "Português",
    "pt-br": "Português (BR)",
    "es": "Español",
    "fr": "Français",
    "de": "Deutsch",
    "it": "Italiano",
    "ja": "日本語",
    "ko": "한국어",
    "zh": "中文",
}


def language_label(lang: str) -> str:
    code = (lang or "en").strip().lower()
    return LANGUAGE_LABELS.get(code, code.upper())


def shift_input_events(inputs: list, pad_points: list) -> list:
    """Remaps structured `inputs.json` timestamps through the narration freeze-pad schedule."""
    shifted = []
    for ev in inputs or []:
        if not isinstance(ev, dict):
            continue
        orig_s = max(0.0, float(ev.get("startSeconds", 0.0)))
        orig_e = max(orig_s, float(ev.get("endSeconds", orig_s)))
        shift_s = sum(pad for anchor, pad in pad_points if anchor < orig_s - 1e-3)
        shift_e = sum(pad for anchor, pad in pad_points if anchor < orig_e - 1e-3)
        new_s = round(orig_s + shift_s, 3)
        new_e = max(round(new_s + 0.1, 3), round(orig_e + shift_e, 3))
        shifted.append({
            "startSeconds": new_s,
            "endSeconds": new_e,
            "kind": str(ev.get("kind", "key")),
            "keys": list(ev.get("keys", [])),
            "text": str(ev.get("text", "")),
            "label": str(ev.get("label", "")),
        })
    return shifted


def _build_captions_payload(cues: list, lang: str) -> dict:
    return {
        "lang": lang,
        "label": language_label(lang),
        "cues": [
            {
                "start": round(float(c["startSeconds"]), 3),
                "end": round(float(c["endSeconds"]), 3),
                "text": str(c["text"]),
            }
            for c in cues
        ],
    }


def _export_audio_m4a(src_wav: Path, dst_m4a: Path) -> None:
    dst_m4a.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-i", str(src_wav),
            "-c:a", "aac", "-b:a", "128k",
            "-movflags", "+faststart",
            str(dst_m4a),
        ],
        check=True,
    )


def _write_narration_sidecars(jdir: Path, plan: "NarrationPlan", lang: str, audio_only: bool) -> dict:
    """Writes per-language `captions.<lang>.json` and shifted `inputs-narrated.json` (when `inputs.json` exists)."""
    captions_path = jdir / f"captions.{lang}.json"
    captions_path.write_text(
        json.dumps(_build_captions_payload(plan.cues, lang), indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    extra = {"captionFile": f"{jdir.name}/captions.{lang}.json", "lang": lang}
    if not audio_only:
        inputs_path = jdir / "inputs.json"
        if inputs_path.is_file():
            raw_inputs = config.load_json(inputs_path)
            shifted = shift_input_events(raw_inputs, plan.pad_points)
            out_inputs = jdir / "inputs-narrated.json"
            out_inputs.write_text(json.dumps(shifted, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
            extra["narratedInputs"] = f"{jdir.name}/inputs-narrated.json"
    return extra


def default_tts_voice(engine: str) -> str:
    if engine == "kokoro":
        return "af_heart"
    if engine == "edge":
        return "en-US-AndrewMultilingualNeural"
    if engine in ("mock", "silent"):
        return "mock-v1"
    return ""


def _write_pcm_wav(path: Path, samples: list, sample_rate: int = 24000):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        raw = bytearray()
        for s in samples:
            v = max(-32767, min(32767, int(round(s * 32767.0))))
            raw.extend(struct.pack("<h", v))
        wf.writeframes(bytes(raw))


def _wav_duration(path: Path) -> float:
    with wave.open(str(path), "rb") as wf:
        rate = wf.getframerate()
        return wf.getnframes() / float(rate) if rate > 0 else 0.0


def _read_wav_mono_pcm(path: Path, target_rate: int = 24000):
    """Reads a mono 16-bit PCM WAV, resampling simply if its rate differs from target_rate."""
    with wave.open(str(path), "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        rate = wf.getframerate()
        frames = wf.readframes(wf.getnframes())
    if sampwidth != 2:
        raise ValueError(f"Expected 16-bit PCM WAV at {path}, got sampwidth={sampwidth}")
    total_shorts = len(frames) // 2
    raw = struct.unpack(f"<{total_shorts}h", frames)
    if channels > 1:
        mono = [raw[i] for i in range(0, len(raw), channels)]
    else:
        mono = list(raw)
    if rate == target_rate or not mono:
        return mono
    ratio = rate / float(target_rate)
    out_len = max(1, int(round(len(mono) / ratio)))
    return [mono[min(len(mono) - 1, int(i * ratio))] for i in range(out_len)]


def synthesize_mock_wav(text: str, out_wav: Path, silent: bool = False, sample_rate: int = 24000):
    """Deterministic offline TTS stub: duration scales with word count (used for fast unit tests)."""
    words = max(1, len(text.split()))
    duration = max(0.6, min(6.0, 0.35 + words * 0.28))
    count = int(round(duration * sample_rate))
    if silent:
        samples = [0.0] * count
    else:
        freq = 330.0 + (hashlib.sha256(text.encode("utf-8")).digest()[0] % 180)
        fade = max(1, int(sample_rate * 0.03))
        samples = []
        for i in range(count):
            env = 1.0
            if i < fade:
                env = i / float(fade)
            elif i > count - fade:
                env = (count - i) / float(fade)
            samples.append(0.18 * env * math.sin(2.0 * math.pi * freq * (i / float(sample_rate))))
    _write_pcm_wav(out_wav, samples, sample_rate=sample_rate)


_KOKORO_CACHE = {}


def _resolve_kokoro_paths() -> tuple:
    model_env = os.environ.get("KOKORO_MODEL_PATH")
    voices_env = os.environ.get("KOKORO_VOICES_PATH")
    model_path = Path(model_env) if model_env else None
    voices_path = Path(voices_env) if voices_env else None
    if model_path is None:
        for d in config.TTS_MODEL_DIRS:
            cand = d / "kokoro-v1.0.onnx"
            if cand.is_file():
                model_path = cand
                break
    if voices_path is None:
        for d in config.TTS_MODEL_DIRS:
            cand = d / "voices-v1.0.bin"
            if cand.is_file():
                voices_path = cand
                break
    return str(model_path or "kokoro-v1.0.onnx"), str(voices_path or "voices-v1.0.bin")


def _get_kokoro(model_path: str, voices_path: str):
    key = (model_path, voices_path)
    inst = _KOKORO_CACHE.get(key)
    if inst is None:
        from kokoro_onnx import Kokoro
        inst = Kokoro(model_path, voices_path)
        _KOKORO_CACHE[key] = inst
    return inst


def _maybe_reexec_tts_venv(engine: str) -> None:
    """If the requested TTS engine isn't in this Python, transparently re-exec into the local TTS venv."""
    if engine not in ("kokoro", "edge") or os.environ.get("VISUAL_GALLERY_TTS_REEXEC"):
        return
    mod = "kokoro_onnx" if engine == "kokoro" else "edge_tts"
    try:
        __import__(mod)
        return
    except ImportError:
        pass
    env_py = os.environ.get("VISUAL_GALLERY_TTS_PYTHON") or os.environ.get("HAXEON_TTS_PYTHON")
    venv_py = Path(env_py) if env_py else config.TTS_VENV
    if venv_py.is_file() and os.access(venv_py, os.X_OK):
        env = dict(os.environ)
        env["VISUAL_GALLERY_TTS_REEXEC"] = "1"
        os.execve(str(venv_py), [str(venv_py), *sys.argv], env)


def tts_cache_wav(cache_dir: Path, engine: str, voice: str, text: str) -> Path:
    digest = hashlib.sha256(f"{engine}|{voice}|{text}".encode("utf-8")).hexdigest()
    return cache_dir / f"{digest}.wav"


def synthesize_tts_clip(engine: str, voice: str, text: str, cache_dir: Path) -> tuple:
    """Synthesizes (or reuses from SHA-256 cache) a WAV narration clip. Returns (wav_path, cache_hit)."""
    cache_dir.mkdir(parents=True, exist_ok=True)
    wav_path = tts_cache_wav(cache_dir, engine, voice, text)
    if wav_path.is_file() and wav_path.stat().st_size > 44:
        return wav_path, True

    if engine == "mock":
        synthesize_mock_wav(text, wav_path, silent=False)
    elif engine == "silent":
        synthesize_mock_wav(text, wav_path, silent=True)
    elif engine == "kokoro":
        try:
            import soundfile as sf
            model_path, voices_path = _resolve_kokoro_paths()
            kokoro = _get_kokoro(model_path, voices_path)
        except ImportError as exc:
            raise RuntimeError(
                "TTS engine 'kokoro' requires 'kokoro-onnx' and 'soundfile' packages installed."
            ) from exc
        samples, sample_rate = kokoro.create(text, voice=voice, speed=1.0, lang="en-us")
        sf.write(str(wav_path), samples, sample_rate, subtype="PCM_16")
    elif engine == "edge":
        try:
            import asyncio
            import edge_tts
        except ImportError as exc:
            raise RuntimeError("TTS engine 'edge' requires the 'edge-tts' package installed.") from exc
        with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
            mp3_path = Path(tmp.name)
        try:
            async def _gen():
                communicate = edge_tts.Communicate(text, voice)
                await communicate.save(str(mp3_path))
            asyncio.run(_gen())
            subprocess.run(
                ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                 "-i", str(mp3_path), "-ar", "24000", "-ac", "1", "-c:a", "pcm_s16le", str(wav_path)],
                check=True,
            )
        finally:
            mp3_path.unlink(missing_ok=True)
    else:
        raise ValueError(f"Unsupported TTS engine: {engine!r}")
    return wav_path, False


def _probe_duration(video_path: Path) -> float:
    out = subprocess.check_output(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=noprint_wrappers=1:nokey=1", str(video_path)],
        text=True,
    ).strip()
    return float(out)


_VTT_TIME_RE = re.compile(
    r"^(?:(\d+):)?(\d{2}):(\d{2})[.,](\d{3})\s*-->\s*(?:(\d+):)?(\d{2}):(\d{2})[.,](\d{3})"
)


def _parse_vtt_seconds(hr, mn, sec, ms) -> float:
    return (int(hr or 0) * 3600) + (int(mn) * 60) + int(sec) + (int(ms) / 1000.0)


def parse_vtt(vtt_path: Path) -> list:
    """Parses a WebVTT file into JSON-serializable `[{start, end, text}]` cues for reliable browser playback."""
    if not vtt_path or not vtt_path.is_file():
        return []
    cues = []
    lines = vtt_path.read_text(encoding="utf-8", errors="replace").splitlines()
    i = 0
    while i < len(lines):
        m = _VTT_TIME_RE.match(lines[i].strip())
        if m:
            start = _parse_vtt_seconds(m.group(1), m.group(2), m.group(3), m.group(4))
            end = _parse_vtt_seconds(m.group(5), m.group(6), m.group(7), m.group(8))
            i += 1
            text_lines = []
            while i < len(lines) and lines[i].strip() != "":
                text_lines.append(lines[i].strip())
                i += 1
            text = " ".join(text_lines).strip()
            if text:
                cues.append({"start": round(start, 3), "end": round(end, 3), "text": text})
        else:
            i += 1
    return cues


def _format_vtt_time(seconds: float) -> str:
    total_ms = max(0, int(round(seconds * 1000.0)))
    ms = total_ms % 1000
    total_sec = total_ms // 1000
    sec = total_sec % 60
    total_min = total_sec // 60
    minute = total_min % 60
    hr = total_min // 60
    return f"{hr:02d}:{minute:02d}:{sec:02d}.{ms:03d}"


def _build_master_narration_wav(clips: list, total_duration: float, out_wav: Path, sample_rate: int = 24000):
    """Mixes `(start_sec, wav_path)` clips into one sample-exact mono 16-bit PCM WAV track."""
    total_samples = max(1, int(math.ceil(total_duration * sample_rate)))
    buf = [0] * total_samples
    for start_sec, wav_path in clips:
        pcm = _read_wav_mono_pcm(wav_path, target_rate=sample_rate)
        offset = max(0, int(round(start_sec * sample_rate)))
        end = min(total_samples, offset + len(pcm))
        for i in range(offset, end):
            mixed = buf[i] + pcm[i - offset]
            buf[i] = -32767 if mixed < -32767 else (32767 if mixed > 32767 else mixed)
    out_wav.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(out_wav), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(struct.pack(f"<{len(buf)}h", *buf))


@dataclass
class NarrationPlan:
    """Precomputed narration timeline, VTT cues, freeze-pad schedule, and mixed master WAV."""

    cues: list
    segments: list
    pad_points: list
    vtt_text: str
    master_wav: Path
    original_duration: float
    narrated_duration: float
    pad_added: float
    cache_hits: int
    synthesized: int
    signature: tuple
    engine: str
    voice: str

    def matches(self, other_cues: list, other_orig_dur: float,
                time_tol: float = 0.05, dur_tol: float = 0.10) -> bool:
        """Returns True if `other_cues` and `other_orig_dur` match this plan within tolerance."""
        if len(other_cues) != len(self.signature):
            return False
        if abs(other_orig_dur - self.original_duration) > dur_tol:
            return False
        for cue, (text, phase, start_s, hold_s) in zip(other_cues, self.signature):
            if cue["text"] != text or cue["phase"] != phase:
                return False
            if abs(cue["startSeconds"] - start_s) > time_tol:
                return False
            if abs(cue["holdSeconds"] - hold_s) > time_tol:
                return False
        return True

    def cleanup(self) -> None:
        if self.master_wav:
            self.master_wav.unlink(missing_ok=True)


def _load_normalized_cues(events_path: Path) -> list:
    raw_events = config.load_json(events_path)
    cues = [
        {
            "startSeconds": max(0.0, float(e.get("startSeconds", 0.0))),
            "phase": str(e.get("phase", "after")),
            "holdSeconds": max(0.0, float(e.get("holdSeconds", 0.0))),
            "text": str(e.get("text", "")).strip(),
        }
        for e in raw_events
        if e.get("kind") == "step" and str(e.get("text", "")).strip()
    ]
    cues.sort(key=lambda c: c["startSeconds"])
    return cues


def build_narration_plan(
    events_path: Path,
    orig_dur: float,
    engine: str,
    voice: str,
    cache_dir: Path,
    out_wav: Path = None,
    breath_seconds: float = None,
    normalized_cues: list = None,
):
    """Synthesizes milestone TTS clips, computes the freeze-pad schedule & VTT text, and mixes one master WAV.
    Returns `None` when `events_path` contains no milestone step cues."""
    if breath_seconds is None:
        breath_seconds = config.NARRATION_BREATH_SECONDS
    cues = _load_normalized_cues(events_path) if normalized_cues is None else normalized_cues
    if not cues:
        return None

    signature = tuple(
        (cue["text"], cue["phase"], cue["startSeconds"], cue["holdSeconds"])
        for cue in cues
    )

    cache_hits = 0
    synthesized = 0
    clip_info = []
    for cue in cues:
        text = cue["text"]
        wav_path, hit = synthesize_tts_clip(engine, voice, text, cache_dir)
        if hit:
            cache_hits += 1
        else:
            synthesized += 1
        clip_info.append({
            "origStart": max(0.0, min(orig_dur, cue["startSeconds"])),
            "phase": cue["phase"],
            "holdSeconds": cue["holdSeconds"],
            "text": text,
            "wav": wav_path,
            "clipDur": _wav_duration(wav_path),
        })

    # Compute freeze-pad duration needed so spoken audio + breathing room never overlaps or bleeds across steps:
    # - "after" cues with a known holdSeconds pad their settled hold frame before the next step's actions begin.
    # - "before" cues speak naturally over the actions they introduce, padding at the end of their step if needed.
    cum_pad = 0.0
    shifted_cues = []
    segments = []
    cursor = 0.0
    for i, item in enumerate(clip_info):
        next_start = clip_info[i + 1]["origStart"] if i + 1 < len(clip_info) else orig_dur
        full_gap = max(0.0, next_start - item["origStart"])
        if item["phase"] == "after" and item["holdSeconds"] > 0.05:
            available_gap = min(full_gap, item["holdSeconds"])
        else:
            available_gap = full_gap
        needed_gap = item["clipDur"] + breath_seconds
        pad_dur = max(0.0, needed_gap - available_gap)
        item["pad"] = pad_dur
        item["newStart"] = item["origStart"] + cum_pad

        if pad_dur > 0.01:
            if item["phase"] == "before":
                anchor = min(orig_dur, max(item["origStart"] + 0.05, next_start - 0.05))
            else:
                anchor = min(orig_dur, item["origStart"] + 0.05)
        else:
            anchor = next_start
        item["padAnchor"] = anchor
        if anchor > cursor + 0.005:
            segments.append((cursor, anchor, 0.0))
            cursor = anchor
        if pad_dur > 0.01:
            if not segments:
                segments.append((0.0, min(orig_dur, max(0.05, anchor)), pad_dur))
                cursor = min(orig_dur, max(0.05, anchor))
            else:
                s0, s1, prev_pad = segments[-1]
                segments[-1] = (s0, s1, prev_pad + pad_dur)
        cum_pad += pad_dur

    if cursor < orig_dur - 0.005:
        segments.append((cursor, orig_dur, 0.0))
    if not segments:
        segments = [(0.0, orig_dur, 0.0)]

    total_dur = orig_dur + cum_pad
    for i, item in enumerate(clip_info):
        next_new_start = clip_info[i + 1]["newStart"] if i + 1 < len(clip_info) else total_dur
        shifted_cues.append({
            "startSeconds": item["newStart"],
            "endSeconds": max(item["newStart"] + 0.2, next_new_start),
            "text": item["text"],
            "wav": item["wav"],
        })

    if out_wav is None:
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp_wav:
            master_wav = Path(tmp_wav.name)
    else:
        master_wav = Path(out_wav)

    try:
        _build_master_narration_wav(
            [(c["startSeconds"], c["wav"]) for c in shifted_cues],
            total_duration=total_dur,
            out_wav=master_wav,
        )
    except Exception:
        if out_wav is None:
            master_wav.unlink(missing_ok=True)
        raise

    vtt_lines = ["WEBVTT", ""]
    for cue in shifted_cues:
        vtt_lines.append(f"{_format_vtt_time(cue['startSeconds'])} --> {_format_vtt_time(cue['endSeconds'])}")
        vtt_lines.append(cue["text"])
        vtt_lines.append("")

    return NarrationPlan(
        cues=shifted_cues,
        segments=segments,
        pad_points=[(item["padAnchor"], item["pad"]) for item in clip_info if item["pad"] > 0.01],
        vtt_text="\n".join(vtt_lines),
        master_wav=master_wav,
        original_duration=orig_dur,
        narrated_duration=total_dur,
        pad_added=cum_pad,
        cache_hits=cache_hits,
        synthesized=synthesized,
        signature=signature,
        engine=engine,
        voice=voice,
    )


def mux_narrated_video(src_mp4: Path, plan: NarrationPlan, dst_mp4: Path) -> None:
    """Applies `plan`'s freeze-pad video filter and muxes its pre-mixed master WAV onto `src_mp4`."""
    segments = plan.segments or [(0.0, plan.original_duration, 0.0)]
    fc_parts = []
    concat_inputs = []
    for idx, (s0, s1, pad) in enumerate(segments):
        label = f"v{idx}"
        chain = f"[0:v]trim=start={s0:.3f}:end={s1:.3f},setpts=PTS-STARTPTS"
        if pad > 0.01:
            chain += f",tpad=stop_mode=clone:stop_duration={pad:.3f}"
        chain += f"[{label}]"
        fc_parts.append(chain)
        concat_inputs.append(f"[{label}]")
    fc_parts.append(f"{''.join(concat_inputs)}concat=n={len(segments)}:v=1:a=0[vout]")
    filter_complex = ";".join(fc_parts)

    dst_mp4.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-i", str(src_mp4),
            "-i", str(plan.master_wav),
            "-filter_complex", filter_complex,
            "-map", "[vout]",
            "-map", "1:a",
            "-c:v", "libx264", "-preset", "fast", "-crf", "22",
            "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "128k",
            "-movflags", "+faststart",
            "-shortest",
            str(dst_mp4),
        ],
        check=True,
    )


def _plan_stats(jdir: Path, plan: NarrationPlan, reused: bool = False,
                lang: str = "en", audio_only: bool = False, sidecars: dict = None) -> dict:
    stats = {
        "skipped": False,
        "reusedPlan": reused,
        "cues": len(plan.cues),
        "cacheHits": 0 if reused else plan.cache_hits,
        "synthesized": 0 if reused else plan.synthesized,
        "originalDuration": round(plan.original_duration, 3),
        "narratedDuration": round(plan.narrated_duration, 3),
        "padAdded": round(plan.pad_added, 3),
        "padPoints": list(plan.pad_points),
        "lang": lang,
        "audioOnly": audio_only,
    }
    if audio_only:
        stats["audioFile"] = f"{jdir.name}/audio.{lang}.m4a"
    else:
        stats["narratedVideo"] = f"{jdir.name}/journey-narrated.mp4"
        stats["narratedCaptions"] = f"{jdir.name}/journey-narrated.vtt"
    if sidecars:
        stats.update(sidecars)
    return stats


def narrate_journey(jdir: Path, src_mp4: Path, events_path: Path, engine: str, voice: str, cache_dir: Path,
                    breath_seconds: float = None,
                    plan: NarrationPlan = None,
                    lang: str = "en",
                    audio_only: bool = False) -> dict:
    if breath_seconds is None:
        breath_seconds = config.NARRATION_BREATH_SECONDS
    """Synthesizes milestone TTS clips (or reuses a prebuilt `NarrationPlan`), freeze-pads video segments
    so narration never overlaps, muxes audio into `journey-narrated.mp4` (or exports `audio.<lang>.m4a`
    when `audio_only=True`), and writes time-shifted `journey-narrated.vtt`, `captions.<lang>.json`,
    and `inputs-narrated.json` (when `inputs.json` exists)."""
    clean_lang = (lang or "en").strip().lower()
    owns_plan = plan is None
    if owns_plan:
        orig_dur = _probe_duration(src_mp4)
        plan = build_narration_plan(
            events_path=events_path,
            orig_dur=orig_dur,
            engine=engine,
            voice=voice,
            cache_dir=cache_dir,
            breath_seconds=breath_seconds,
        )
        if plan is None:
            return {"skipped": True, "reason": "no milestone cues"}
    try:
        if audio_only:
            out_m4a = jdir / f"audio.{clean_lang}.m4a"
            _export_audio_m4a(plan.master_wav, out_m4a)
        else:
            out_mp4 = jdir / "journey-narrated.mp4"
            out_vtt = jdir / "journey-narrated.vtt"
            mux_narrated_video(src_mp4, plan, out_mp4)
            out_vtt.write_text(plan.vtt_text, encoding="utf-8")
        sidecars = _write_narration_sidecars(jdir, plan, clean_lang, audio_only=audio_only)
        return _plan_stats(jdir, plan, reused=not owns_plan, lang=clean_lang,
                           audio_only=audio_only, sidecars=sidecars)
    finally:
        if owns_plan:
            plan.cleanup()


def _collect_narrate_work(capture_dir: Path, only: set = None) -> tuple:
    manifest_path = capture_dir / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"No manifest.json in {capture_dir}")
    manifest = config.load_json(manifest_path)
    work = []
    skipped = 0
    for j in manifest.get("journeys", []):
        if only and j["name"] not in only:
            continue
        if not j.get("video"):
            skipped += 1
            continue
        jdir = capture_dir / j["name"]
        src_mp4 = capture_dir / j["video"]
        events_path = jdir / "events.json"
        if not src_mp4.is_file() or not events_path.is_file():
            skipped += 1
            continue
        work.append((j, jdir, src_mp4, events_path))
    return manifest_path, manifest, work, skipped


def narrate_capture_dirs(
    capture_dir: Path,
    dark_dir: Path = None,
    engine: str = "kokoro",
    voice: str = None,
    cache_dir: Path = None,
    only: set = None,
    jobs: int = 4,
    breath_seconds: float = None,
    time_tol: float = 0.05,
    dur_tol: float = 0.10,
    lang: str = "en",
    audio_only: bool = False,
) -> dict:
    if cache_dir is None:
        cache_dir = config.DEFAULT_TTS_CACHE
    if breath_seconds is None:
        breath_seconds = config.NARRATION_BREATH_SECONDS
    """Narrates a primary capture dir and optional paired dark capture dir, reusing each journey's
    `NarrationPlan` (TTS clips, mixed WAV, freeze-pad schedule, and VTT cues) whenever Light and Dark
    match within `time_tol`/`dur_tol`, then muxes all Light + Dark videos in one parallel pool."""
    if engine == "none":
        return {"narrated": 0, "skipped": 0, "plansBuilt": 0, "reusedPlans": 0}
    clean_lang = (lang or "en").strip().lower()
    chosen_voice = voice or default_tts_voice(engine)

    targets = [("light", capture_dir)]
    if dark_dir is not None and (dark_dir / "manifest.json").is_file():
        targets.append(("dark", dark_dir))

    with tempfile.TemporaryDirectory(prefix="visual-gallery-narrate-plans-") as tmp_dir:
        plan_dir = Path(tmp_dir)
        primary_plans = {}
        dir_states = {}
        mux_jobs = []
        plans_built = 0
        reused_plans = 0
        total_skipped = 0

        # Phase 1: build unique NarrationPlans sequentially so Kokoro ONNX stays thread-safe and single-instance,
        # and reuse matching Light plans for Dark so TTS synthesis + PCM mixing run once per identical journey.
        for label, cdir in targets:
            manifest_path, manifest, work, skipped = _collect_narrate_work(cdir, only=only)
            total_skipped += skipped
            dir_states[label] = {
                "manifest_path": manifest_path,
                "manifest": manifest,
                "changed": False,
            }
            for j, jdir, src_mp4, events_path in work:
                jname = j["name"]
                cues = _load_normalized_cues(events_path)
                if not cues:
                    total_skipped += 1
                    continue
                orig_dur = _probe_duration(src_mp4)
                candidate = primary_plans.get(jname) if label != "light" else None
                if candidate is not None and candidate.matches(cues, orig_dur, time_tol=time_tol, dur_tol=dur_tol):
                    plan = candidate
                    reused = True
                    reused_plans += 1
                else:
                    out_wav = plan_dir / f"{plans_built:04d}-{label}-{jname}.wav"
                    plan = build_narration_plan(
                        events_path=events_path,
                        orig_dur=orig_dur,
                        engine=engine,
                        voice=chosen_voice,
                        cache_dir=cache_dir,
                        out_wav=out_wav,
                        breath_seconds=breath_seconds,
                        normalized_cues=cues,
                    )
                    reused = False
                    plans_built += 1
                    if jname not in primary_plans:
                        primary_plans[jname] = plan
                mux_jobs.append((label, j, jdir, src_mp4, plan, reused))

        # Phase 2: mux freeze-padded narrated MP4s (or export lightweight audio.<lang>.m4a) in parallel.
        def _mux_one(item):
            label, j, jdir, src_mp4, plan, reused = item
            if audio_only:
                out_m4a = jdir / f"audio.{clean_lang}.m4a"
                _export_audio_m4a(plan.master_wav, out_m4a)
            else:
                out_mp4 = jdir / "journey-narrated.mp4"
                out_vtt = jdir / "journey-narrated.vtt"
                mux_narrated_video(src_mp4, plan, out_mp4)
                out_vtt.write_text(plan.vtt_text, encoding="utf-8")
            sidecars = _write_narration_sidecars(jdir, plan, clean_lang, audio_only=audio_only)
            return label, j, _plan_stats(jdir, plan, reused=reused, lang=clean_lang,
                                           audio_only=audio_only, sidecars=sidecars)

        workers = max(1, min(int(jobs or 1), len(mux_jobs))) if mux_jobs else 1
        if workers > 1:
            with ThreadPoolExecutor(max_workers=workers) as pool:
                results = list(pool.map(_mux_one, mux_jobs))
        else:
            results = [_mux_one(item) for item in mux_jobs]

    narrated = 0
    for label, j, stats in results:
        state = dir_states[label]
        caption_tracks = dict(j.get("captionTracks") or {})
        caption_tracks[clean_lang] = stats["captionFile"]
        j["captionTracks"] = caption_tracks
        if audio_only:
            audio_tracks = dict(j.get("audioTracks") or {})
            audio_tracks[clean_lang] = stats["audioFile"]
            j["audioTracks"] = audio_tracks
        else:
            j["narratedVideo"] = stats["narratedVideo"]
            j["narratedCaptions"] = stats["narratedCaptions"]
            j["ttsEngine"] = engine
            j["ttsVoice"] = chosen_voice
            if stats.get("narratedInputs"):
                j["narratedInputs"] = stats["narratedInputs"]
            pad_points = stats["padPoints"]
            for step in j.get("steps", []):
                orig_t = float(step.get("videoTimeSeconds", 0.0))
                shift = sum(pad for orig_s, pad in pad_points if orig_s < orig_t - 1e-3)
                step["narratedVideoTimeSeconds"] = round(orig_t + shift, 3)
        state["changed"] = True
        narrated += 1
        tag = f" ({label})" if label != "light" else ""
        if stats["reusedPlan"]:
            print(
                f"narrate {j['name']}{tag}: reused plan ({stats['cues']} cues, "
                f"{stats['originalDuration']:.2f}s -> {stats['narratedDuration']:.2f}s)",
                flush=True,
            )
        else:
            print(
                f"narrate {j['name']}{tag}: {stats['cues']} cues "
                f"({stats['cacheHits']} cached, {stats['synthesized']} synth), "
                f"{stats['originalDuration']:.2f}s -> {stats['narratedDuration']:.2f}s",
                flush=True,
            )

    for state in dir_states.values():
        if state["changed"]:
            state["manifest_path"].write_text(json.dumps(state["manifest"], indent=2) + "\n", encoding="utf-8")

    return {
        "narrated": narrated,
        "skipped": total_skipped,
        "plansBuilt": plans_built,
        "reusedPlans": reused_plans,
    }


def narrate_capture_dir(capture_dir: Path, engine: str, voice: str = None,
                        cache_dir: Path = None, only: set = None,
                        jobs: int = 4, lang: str = "en", audio_only: bool = False) -> dict:
    if cache_dir is None:
        cache_dir = config.DEFAULT_TTS_CACHE
    return narrate_capture_dirs(
        capture_dir,
        dark_dir=None,
        engine=engine,
        voice=voice,
        cache_dir=cache_dir,
        only=only,
        jobs=jobs,
        lang=lang,
        audio_only=audio_only,
    )
