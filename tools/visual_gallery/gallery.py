"""Static HTML gallery generator for UsabilitySuite captures and Component Lab goldens."""

import html
import json
import os
from pathlib import Path
import re

from . import config
from .narrate import language_label, parse_vtt

TEMPLATES_DIR = Path(__file__).resolve().parent / "templates"


def _load_json_list(path: Path) -> list:
    if not path or not path.is_file():
        return []
    data = config.load_json(path)
    return data if isinstance(data, list) else []


def _load_inputs(base_dir: Path, journey: dict, key: str, fallback_rel: str) -> list:
    rel = journey.get(key)
    if rel:
        loaded = _load_json_list(base_dir / rel)
        if loaded:
            return loaded
    return _load_json_list(base_dir / fallback_rel)


def _load_caption_tracks(base_dir: Path, journey: dict, fallback_cues: list,
                         rel_prefix: str = "") -> dict:
    """Discovers per-language `captions.<lang>.json` tracks (and optional `audio.<lang>.m4a`),
    falling back to VTT-derived cues as `"en"` when no JSON track exists."""
    jname = journey["name"]
    jdir = base_dir / jname
    tracks = {}
    manifest_tracks = journey.get("captionTracks") or {}
    audio_tracks = journey.get("audioTracks") or {}

    candidate_files = {}
    if isinstance(manifest_tracks, dict):
        for lang, rel in manifest_tracks.items():
            p = base_dir / rel
            if p.is_file():
                candidate_files[str(lang).strip().lower()] = p
    if jdir.is_dir():
        for p in sorted(jdir.glob("captions.*.json")):
            stem = p.name[len("captions."):-len(".json")].strip().lower()
            if stem and stem not in candidate_files:
                candidate_files[stem] = p

    for lang, p in candidate_files.items():
        raw = config.load_json(p)
        if isinstance(raw, dict):
            cues = raw.get("cues", [])
            label = raw.get("label") or language_label(lang)
        elif isinstance(raw, list):
            cues = raw
            label = language_label(lang)
        else:
            continue
        entry = {"label": str(label), "cues": cues}
        audio_rel = audio_tracks.get(lang) if isinstance(audio_tracks, dict) else None
        if audio_rel and (base_dir / audio_rel).is_file():
            entry["audio"] = f"{rel_prefix}{audio_rel}"
        else:
            auto_audio = jdir / f"audio.{lang}.m4a"
            if auto_audio.is_file():
                entry["audio"] = f"{rel_prefix}{jname}/audio.{lang}.m4a"
        tracks[lang] = entry

    if "en" not in tracks and fallback_cues:
        entry = {"label": language_label("en"), "cues": fallback_cues}
        audio_rel = audio_tracks.get("en") if isinstance(audio_tracks, dict) else None
        if audio_rel and (base_dir / audio_rel).is_file():
            entry["audio"] = f"{rel_prefix}{audio_rel}"
        tracks["en"] = entry

    ordered = {}
    if "en" in tracks:
        ordered["en"] = tracks["en"]
    for lang in sorted(tracks.keys()):
        if lang != "en":
            ordered[lang] = tracks[lang]
    return ordered


def compute_diff(current_png: Path, baseline_png: Path, diff_out: Path):
    """Computes pixel diff percentage and writes a highlighted diff PNG if Pillow is available."""
    try:
        from PIL import Image, ImageChops
    except ImportError:
        return None
    if not current_png.is_file() or not baseline_png.is_file():
        return None
    with Image.open(current_png) as cur_img, Image.open(baseline_png) as base_img:
        cur = cur_img.convert("RGB")
        base = base_img.convert("RGB")
        if cur.size != base.size:
            return {"percent": 100.0, "sizeMismatch": True, "diffImage": None}
        diff = ImageChops.difference(cur, base)
        # Highlight any pixel whose RGB delta exceeds a small anti-aliasing threshold.
        gray = diff.convert("L")
        mask = gray.point(lambda v: 255 if v > 6 else 0)
        hist = mask.histogram()
        changed = hist[255] if len(hist) > 255 else 0
        total = cur.width * cur.height
        pct = round(100.0 * changed / max(1, total), 3)
        if changed > 0:
            overlay = cur.copy()
            red = Image.new("RGB", cur.size, (239, 68, 68))
            overlay.paste(red, mask=mask.point(lambda v: 180 if v else 0))
            diff_out.parent.mkdir(parents=True, exist_ok=True)
            overlay.save(diff_out, optimize=True)
            return {"percent": pct, "sizeMismatch": False, "diffImage": diff_out}
        return {"percent": 0.0, "sizeMismatch": False, "diffImage": None}


def build_gallery_data(
    capture_dir: Path,
    dark_dir: Path = None,
    baseline_dir: Path = None,
    *,
    include_widgets: bool = True,
    image_rewrite=None,
    only_journeys: set = None,
):
    manifest_path = capture_dir / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"No manifest.json in {capture_dir}")
    manifest = config.load_json(manifest_path)

    dark_steps = {}
    dark_step_times = {}
    dark_narrated_step_times = {}
    dark_videos = {}
    dark_captions = {}
    dark_narrated_videos = {}
    dark_narrated_captions = {}
    dark_cues = {}
    dark_narrated_cues = {}
    dark_inputs = {}
    dark_narrated_inputs = {}
    dark_caption_tracks = {}
    if dark_dir and (dark_dir / "manifest.json").is_file():
        dark_manifest = config.load_json(dark_dir / "manifest.json")
        rel_dark = os.path.relpath(dark_dir, capture_dir).replace("\\", "/")
        for journey in dark_manifest.get("journeys", []):
            jname = journey["name"]
            if journey.get("video"):
                dark_videos[jname] = f"{rel_dark}/{journey['video']}"
            if journey.get("captions"):
                dark_captions[jname] = f"{rel_dark}/{journey['captions']}"
                dark_cues[jname] = parse_vtt(dark_dir / journey["captions"])
            if journey.get("narratedVideo"):
                dark_narrated_videos[jname] = f"{rel_dark}/{journey['narratedVideo']}"
            if journey.get("narratedCaptions"):
                dark_narrated_captions[jname] = f"{rel_dark}/{journey['narratedCaptions']}"
                dark_narrated_cues[jname] = parse_vtt(dark_dir / journey["narratedCaptions"])
            dark_inputs[jname] = _load_inputs(dark_dir, journey, "inputs", f"{jname}/inputs.json")
            dark_narrated_inputs[jname] = _load_inputs(
                dark_dir, journey, "narratedInputs", f"{jname}/inputs-narrated.json"
            )
            dark_fallback_cues = dark_narrated_cues.get(jname) or dark_cues.get(jname, [])
            dark_caption_tracks[jname] = _load_caption_tracks(
                dark_dir, journey, dark_fallback_cues, rel_prefix=f"{rel_dark}/"
            )
            for step in journey.get("steps", []):
                dark_steps[(jname, step["name"])] = f"{rel_dark}/{step['image']}"
                if "videoTimeSeconds" in step:
                    dark_step_times[(jname, step["name"])] = step["videoTimeSeconds"]
                if "narratedVideoTimeSeconds" in step:
                    dark_narrated_step_times[(jname, step["name"])] = step["narratedVideoTimeSeconds"]

    baseline_steps = {}
    if baseline_dir and (baseline_dir / "manifest.json").is_file():
        base_manifest = config.load_json(baseline_dir / "manifest.json")
        rel_base = os.path.relpath(baseline_dir, capture_dir).replace("\\", "/")
        for journey in base_manifest.get("journeys", []):
            jname = journey["name"]
            for step in journey.get("steps", []):
                baseline_steps[(jname, step["name"])] = (baseline_dir / step["image"], f"{rel_base}/{step['image']}")

    enriched_journeys = []
    for journey in manifest.get("journeys", []):
        jname = journey["name"]
        if only_journeys and jname not in only_journeys:
            continue
        fallback_domain, fallback_subcat, fallback_title = config.classify_journey(jname)
        domain = journey.get("domain") or fallback_domain
        subcategory = journey.get("subcategory") or fallback_subcat
        title = journey.get("title") or fallback_title
        tier = journey.get("tier") or ("qa" if jname in config.QA_JOURNEYS else "walkthrough")
        enriched_steps = []
        total_findings = 0
        max_diff = 0.0
        for step in journey.get("steps", []):
            meta_file = capture_dir / step["meta"]
            meta = config.load_json(meta_file) if meta_file.is_file() else {}
            findings = meta.get("findings", [])
            widgets = meta.get("widgets", []) if include_widgets else []
            total_findings += len(findings)

            diff_info = None
            base_entry = baseline_steps.get((jname, step["name"]))
            if base_entry is not None:
                base_abs, base_rel = base_entry
                diff_rel = f"_diffs/{jname}/{step['index']:02d}-{step['slug']}.png"
                computed = compute_diff(capture_dir / step["image"], base_abs, capture_dir / diff_rel)
                if computed is not None:
                    max_diff = max(max_diff, computed["percent"])
                    diff_info = {
                        "baselineImage": base_rel,
                        "diffImage": diff_rel if computed["diffImage"] else None,
                        "percent": computed["percent"],
                        "sizeMismatch": computed["sizeMismatch"],
                    }

            enriched_steps.append({
                "index": step["index"],
                "name": step["name"],
                "slug": step["slug"],
                "image": step["image"],
                "darkImage": dark_steps.get((jname, step["name"])),
                "width": step["width"],
                "height": step["height"],
                "logicalWidth": meta.get("logicalWidth", step["width"]),
                "logicalHeight": meta.get("logicalHeight", step["height"]),
                "pixelScale": meta.get("pixelScale", manifest.get("pixelScale", 1.0)),
                "videoTimeSeconds": step.get("videoTimeSeconds", 0.0),
                "narratedVideoTimeSeconds": step.get("narratedVideoTimeSeconds"),
                "darkVideoTimeSeconds": dark_step_times.get((jname, step["name"])),
                "darkNarratedVideoTimeSeconds": dark_narrated_step_times.get((jname, step["name"])),
                "inVideo": step.get("inVideo"),
                "findings": findings,
                "widgets": widgets,
                "diff": diff_info,
            })

        max_logical_w = max((s["logicalWidth"] for s in enriched_steps), default=0)
        for s in enriched_steps:
            if s["inVideo"] is None:
                is_secondary_resize = (
                    tier == "walkthrough"
                    and max_logical_w >= 1200
                    and s["logicalWidth"] < max_logical_w
                    and bool(re.search(r"\s+at\s+\d+x\d+$", s["name"]))
                )
                s["inVideo"] = not is_secondary_resize
            else:
                s["inVideo"] = bool(s["inVideo"])

        cover_step = None
        if enriched_steps:
            wide_steps = [s for s in enriched_steps if s["logicalWidth"] >= 1000]
            pool = wide_steps if wide_steps else enriched_steps
            if jname in config.FIRST_STEP_COVERS or len(pool) <= 2:
                cover_step = pool[0]
            else:
                cover_step = pool[len(pool) // 2]

        cover_image = cover_step["image"] if cover_step else None
        cover_dark_image = cover_step["darkImage"] if cover_step else None
        if image_rewrite is not None:
            cover_image = image_rewrite(cover_image, is_cover=True)
            cover_dark_image = image_rewrite(cover_dark_image, is_cover=True)
            for s in enriched_steps:
                s["image"] = image_rewrite(s["image"], is_cover=False)
                s["darkImage"] = image_rewrite(s["darkImage"], is_cover=False)

        cues = parse_vtt(capture_dir / journey["captions"]) if journey.get("captions") else []
        narrated_cues = (
            parse_vtt(capture_dir / journey["narratedCaptions"]) if journey.get("narratedCaptions") else []
        )
        inputs = _load_inputs(capture_dir, journey, "inputs", f"{jname}/inputs.json")
        narrated_inputs = _load_inputs(capture_dir, journey, "narratedInputs", f"{jname}/inputs-narrated.json")
        caption_tracks = _load_caption_tracks(capture_dir, journey, narrated_cues or cues)

        enriched_journeys.append({
            "name": jname,
            "title": title,
            "domain": domain,
            "subcategory": subcategory,
            "tier": tier,
            "passed": journey.get("passed", True),
            "error": journey.get("error"),
            "durationMs": journey.get("durationMs", 0),
            "video": journey.get("video"),
            "captions": journey.get("captions"),
            "cues": cues,
            "inputs": inputs,
            "narratedVideo": journey.get("narratedVideo"),
            "narratedCaptions": journey.get("narratedCaptions"),
            "narratedCues": narrated_cues,
            "narratedInputs": narrated_inputs,
            "captionTracks": caption_tracks,
            "darkVideo": dark_videos.get(jname),
            "darkCaptions": dark_captions.get(jname),
            "darkCues": dark_cues.get(jname, []),
            "darkInputs": dark_inputs.get(jname, []),
            "darkNarratedVideo": dark_narrated_videos.get(jname),
            "darkNarratedCaptions": dark_narrated_captions.get(jname),
            "darkNarratedCues": dark_narrated_cues.get(jname, []),
            "darkNarratedInputs": dark_narrated_inputs.get(jname, []),
            "darkCaptionTracks": dark_caption_tracks.get(jname, {}),
            "coverImage": cover_image,
            "coverDarkImage": cover_dark_image,
            "findingCount": total_findings,
            "maxDiffPercent": round(max_diff, 3),
            "steps": enriched_steps,
        })

    present_domains = {j["domain"] for j in enriched_journeys}
    ordered_domains = [d for d in config.DOMAIN_ORDER if d in present_domains]
    for j in enriched_journeys:
        if j["domain"] not in ordered_domains:
            ordered_domains.append(j["domain"])

    domain_rank = {d: idx for idx, d in enumerate(ordered_domains)}

    def journey_sort_key(item):
        idx, j = item
        dom = j["domain"]
        sub_list = config.SUBCATEGORY_ORDER.get(dom, [])
        sub_rank = sub_list.index(j["subcategory"]) if j["subcategory"] in sub_list else len(sub_list)
        j_rank = config.JOURNEY_ORDER.get(j["name"], len(config.JOURNEY_ORDER))
        return (domain_rank.get(dom, len(ordered_domains)), sub_rank, j_rank, idx)

    enriched_journeys = [j for _, j in sorted(enumerate(enriched_journeys), key=journey_sort_key)]

    return {
        "theme": manifest.get("theme", "light"),
        "pixelScale": manifest.get("pixelScale", 1.0),
        "fps": manifest.get("fps", 30),
        "hasDark": bool(dark_steps or dark_videos),
        "hasBaseline": bool(baseline_steps),
        "domains": ordered_domains,
        "journeys": enriched_journeys,
    }



def _render_gallery_html(data: dict) -> str:
    shell = (TEMPLATES_DIR / "gallery.html").read_text(encoding="utf-8")
    css = (TEMPLATES_DIR / "gallery.css").read_text(encoding="utf-8").rstrip()
    js = (TEMPLATES_DIR / "gallery.js").read_text(encoding="utf-8").rstrip()
    payload = json.dumps(data, separators=(",", ":")).replace("</", "<\\/")
    title = html.escape(f"{config.APP_NAME} Visual Usability Gallery")
    heading = html.escape(f"{config.APP_NAME} Usability Gallery")
    return (
        shell.replace("__GALLERY_TITLE__", title)
             .replace("__GALLERY_HEADING__", heading)
             .replace("/*__GALLERY_CSS__*/", css)
             .replace("/*__GALLERY_JS__*/", js)
             .replace("__GALLERY_JSON__", payload)
    )


def write_gallery(
    capture_dir: Path,
    dark_dir: Path = None,
    baseline_dir: Path = None,
    *,
    include_widgets: bool = True,
    image_rewrite=None,
    only_journeys: set = None,
    out_html: Path = None,
) -> Path:
    manifest = config.load_json(capture_dir / "manifest.json")
    if manifest.get("kind") == "component-lab":
        return write_lab_gallery(capture_dir)
    data = build_gallery_data(
        capture_dir,
        dark_dir=dark_dir,
        baseline_dir=baseline_dir,
        include_widgets=include_widgets,
        image_rewrite=image_rewrite,
        only_journeys=only_journeys,
    )
    target_html = out_html if out_html is not None else (capture_dir / "index.html")
    target_html.parent.mkdir(parents=True, exist_ok=True)
    target_html.write_text(_render_gallery_html(data), encoding="utf-8")
    return target_html


def _lab_shot_figure(label: str, shot_1x, shot_2x) -> str:
    s1 = shot_1x.get("image", "") if shot_1x else ""
    s2 = shot_2x.get("image", s1) if shot_2x else s1
    d1 = f"{shot_1x['width']}x{shot_1x['height']}" if shot_1x else ""
    d2 = f"{shot_2x['width']}x{shot_2x['height']}" if shot_2x else d1
    return (
        f'<figure><figcaption><span>{html.escape(label)}</span>'
        f'<span class="dim">{html.escape(d1)}</span></figcaption>'
        f'<img src="{html.escape(s1)}" data-1x="{html.escape(s1)}" data-2x="{html.escape(s2)}" '
        f'data-dim1x="{html.escape(d1)}" data-dim2x="{html.escape(d2)}" '
        f'alt="{html.escape(label)} capture"></figure>'
    )


def write_lab_gallery(capture_dir: Path, manifest: dict = None) -> Path:
    if manifest is None:
        manifest_path = capture_dir / "manifest.json"
        if not manifest_path.is_file():
            raise FileNotFoundError(f"No manifest.json in {capture_dir}")
        manifest = config.load_json(manifest_path)
    stories = manifest.get("stories", [])
    width = manifest.get("logicalWidth", 1280)
    height = manifest.get("logicalHeight", 800)
    cards = []
    for story in stories:
        by_variant = {shot["variant"]: shot for shot in story.get("shots", [])}
        cards.append(
            f'<section class="story" data-group="{html.escape(story.get("group", ""))}">'
            f'<header class="story-head">'
            f'<div><span class="eyebrow">{html.escape(story.get("group", ""))}</span>'
            f'<h2>{html.escape(story.get("title", story.get("id", "")))}</h2>'
            f'<p>{html.escape(story.get("description", ""))}</p></div>'
            f'<code>{html.escape(story.get("id", ""))}</code>'
            f'</header>'
            f'<div class="pair">'
            f'{_lab_shot_figure("Light", by_variant.get("light-1x"), by_variant.get("light-2x"))}'
            f'{_lab_shot_figure("Dark", by_variant.get("dark-1x"), by_variant.get("dark-2x"))}'
            f'</div></section>'
        )
    meta = f"{len(stories)} stories &middot; {width}&times;{height} logical px &middot; Light &amp; Dark &middot; 1&times; &amp; 2&times;"
    lab_title = html.escape(f"{config.APP_NAME} Component Lab Golden Gallery")
    page = (
        (TEMPLATES_DIR / "lab.html")
        .read_text(encoding="utf-8")
        .replace("__LAB_TITLE__", lab_title)
        .replace("__META__", meta)
        .replace("__CARDS__", "\n".join(cards))
    )
    out = capture_dir / "index.html"
    out.write_text(page, encoding="utf-8")
    return out

