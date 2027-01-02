"""Curated documentation screenshot/clip exporter, integrity checker, and caption burner."""

import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

from . import config

_PUBLIC_PREFIX = "docs/site/public/"
_MANUAL_MEDIA_RE = re.compile(r"/(?:screens/manual-|clips/)[^\s\"')>]+")

def resolve_crop(crop_spec, meta: dict, img_size: tuple):
    """Computes a pixel crop box (left, top, right, bottom) from a declarative crop spec + step meta.json."""
    if not crop_spec or crop_spec == "full":
        return None
    scale = float(meta.get("pixelScale", 1.0))
    if isinstance(crop_spec, dict) and "rect" in crop_spec:
        rx, ry, rw, rh = [float(v) for v in crop_spec["rect"]]
        left = max(0, round(rx * scale))
        top = max(0, round(ry * scale))
        right = min(img_size[0], round((rx + rw) * scale))
        bottom = min(img_size[1], round((ry + rh) * scale))
        return (left, top, right, bottom) if right > left and bottom > top else None
    widgets = meta.get("widgets", [])
    pad = 0
    wanted_labels = []
    if crop_spec == "viewport":
        wanted_labels = ["Scene perspective GPU view", "2D floor plan"]
    elif isinstance(crop_spec, dict) and "widget" in crop_spec:
        wanted_labels = [crop_spec["widget"]]
        pad = int(crop_spec.get("padding", 0))
    else:
        return None

    matches = [w for w in widgets if w.get("label") in wanted_labels]
    if not matches:
        return None
    best = max(matches, key=lambda w: w["bounds"]["width"] * w["bounds"]["height"])
    b = best["bounds"]
    left = max(0, round((b["x"] - pad) * scale))
    top = max(0, round((b["y"] - pad) * scale))
    right = min(img_size[0], round((b["x"] + b["width"] + pad) * scale))
    bottom = min(img_size[1], round((b["y"] + b["height"] + pad) * scale))
    return (left, top, right, bottom) if right > left and bottom > top else None


def find_step(manifest: dict, journey_name: str, step_name: str):
    for j in manifest.get("journeys", []):
        if j["name"] != journey_name:
            continue
        for s in j.get("steps", []):
            if s["name"] == step_name:
                return j, s
    return None, None


def export_one_shot(entry: dict, capture_dir: Path, out_path: Path):
    from PIL import Image
    manifest = config.load_json(capture_dir / "manifest.json")
    _, step = find_step(manifest, entry["journey"], entry["step"])
    if step is None:
        raise RuntimeError(f"Step {entry['journey']}/{entry['step']} not found in {capture_dir}")
    meta = config.load_json(capture_dir / step["meta"])
    with Image.open(capture_dir / step["image"]) as im:
        img = im.convert("RGB")
        box = resolve_crop(entry.get("crop"), meta, img.size)
        if box is not None:
            img = img.crop(box)
        target_w = entry.get("width")
        if target_w and target_w < img.width:
            target_h = round(img.height * target_w / img.width)
            img = img.resize((target_w, target_h), Image.LANCZOS)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        if out_path.suffix.lower() == ".webp":
            img.save(out_path, format="WEBP", quality=int(entry.get("quality", 86)), method=6)
        else:
            img.save(out_path, optimize=True)


def burn_captions(src_mp4: Path, vtt_path: Path, dst_mp4: Path):
    """Burns a WebVTT caption track cleanly into a standalone MP4 (crisp dark bottom bar via libass)."""
    # Escape special characters for FFmpeg filtergraph filename parsing.
    escaped = str(vtt_path).replace("\\", "\\\\").replace(":", "\\:").replace("'", "\\'")
    style = (
        "FontName=DejaVu Sans,FontSize=15,PrimaryColour=&H00F4F6FA&,"
        "BackColour=&H9914171D&,OutlineColour=&H9914171D&,BorderStyle=4,"
        "Outline=6,Shadow=0,Alignment=2,MarginV=18"
    )
    vf = f"subtitles='{escaped}':force_style='{style}'"
    dst_mp4.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-i", str(src_mp4),
            "-vf", vf,
            "-c:v", "libx264", "-preset", "fast", "-crf", "22",
            "-pix_fmt", "yuv420p", "-movflags", "+faststart", "-an",
            str(dst_mp4),
        ],
        check=True,
    )


def burn_capture_videos(capture_dir: Path):
    """Generates `journey-captioned.mp4` beside each journey video that has a `journey.vtt` track."""
    manifest_path = capture_dir / "manifest.json"
    if not manifest_path.is_file():
        return
    manifest = config.load_json(manifest_path)
    changed = False
    for j in manifest.get("journeys", []):
        if not j.get("video") or not j.get("captions"):
            continue
        src_mp4 = capture_dir / j["video"]
        vtt_path = capture_dir / j["captions"]
        if not src_mp4.is_file() or not vtt_path.is_file():
            continue
        out_rel = f"{j['name']}/journey-captioned.mp4"
        burn_captions(src_mp4, vtt_path, capture_dir / out_rel)
        j["captionedVideo"] = out_rel
        changed = True
    if changed:
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")


def export_one_clip(entry: dict, capture_dir: Path, out_path: Path, is_dark: bool = False, output_root: Path = None):
    base_root = (output_root or config.ROOT).resolve()
    manifest = config.load_json(capture_dir / "manifest.json")
    journey, start_step = find_step(manifest, entry["journey"], entry["startStep"])
    if journey is None or start_step is None or not journey.get("video"):
        raise RuntimeError(f"Video/startStep {entry['journey']}/{entry['startStep']} not found in {capture_dir}")
    end_step = None
    if entry.get("endStep"):
        _, end_step = find_step(manifest, entry["journey"], entry["endStep"])
    src_video = capture_dir / (journey["captionedVideo"] if entry.get("burnCaptions") and journey.get("captionedVideo") else journey["video"])
    start_t = max(0.0, float(start_step.get("videoTimeSeconds", 0.0)) - float(entry.get("leadSeconds", 0.3)))
    args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-ss", f"{start_t:.3f}", "-i", str(src_video)]
    if end_step is not None:
        end_t = float(end_step.get("videoTimeSeconds", start_t + 4.0)) + float(entry.get("tailSeconds", 1.8))
        duration = max(0.5, end_t - start_t)
        args += ["-t", f"{duration:.3f}"]
    elif entry.get("durationSeconds"):
        args += ["-t", f"{float(entry['durationSeconds']):.3f}"]

    vf_parts = []
    if entry.get("width"):
        w = int(entry["width"])
        vf_parts.append(f"scale={w}:-2:flags=lanczos")
    if vf_parts:
        args += ["-vf", ",".join(vf_parts)]

    out_path.parent.mkdir(parents=True, exist_ok=True)
    written = [out_path]
    base_args = list(args)
    if out_path.suffix.lower() == ".webm":
        args = base_args + ["-c:v", "libvpx-vp9", "-b:v", "0", "-crf", str(int(entry.get("crf", 34))),
                            "-row-mt", "1", "-cpu-used", "4", "-pix_fmt", "yuv420p", "-an", str(out_path)]
    else:
        args = base_args + ["-c:v", "libx264", "-preset", "medium", "-crf", str(int(entry.get("crf", 23))),
                            "-pix_fmt", "yuv420p", "-movflags", "+faststart", "-an", str(out_path)]
    subprocess.run(args, check=True)

    # Optionally emit a sibling WebM for tiny browser playback alongside MP4.
    if entry.get("webm") and out_path.suffix.lower() != ".webm":
        webm_path = base_root / entry["webm"]
        if is_dark:
            webm_path = suffix_dark(webm_path)
        webm_path.parent.mkdir(parents=True, exist_ok=True)
        webm_args = base_args + ["-c:v", "libvpx-vp9", "-b:v", "0", "-crf", str(int(entry.get("webmCrf", 34))),
                                 "-row-mt", "1", "-cpu-used", "4", "-pix_fmt", "yuv420p", "-an", str(webm_path)]
        subprocess.run(webm_args, check=True)
        written.append(webm_path)

    # Also write a matching poster WebP beside the clip if requested.
    if entry.get("poster"):
        poster_path = base_root / entry["poster"]
        if is_dark:
            poster_path = suffix_dark(poster_path)
        export_one_shot({"journey": entry["journey"], "step": entry.get("posterStep", entry["startStep"]),
                         "crop": entry.get("crop"), "width": entry.get("width")}, capture_dir, poster_path)
        written.append(poster_path)
    return written


def suffix_dark(path: Path) -> Path:
    return path.with_name(f"{path.stem}-dark{path.suffix}")


def _sha256_and_size(path: Path) -> tuple:
    h = hashlib.sha256()
    size = 0
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            h.update(chunk)
            size += len(chunk)
    return h.hexdigest(), size


def _relative_posix(path: Path, root: Path) -> str:
    try:
        return path.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return path.as_posix()


def _public_url_of(rel_output: str):
    normalized = rel_output.replace("\\", "/").lstrip("./")
    if normalized.startswith(_PUBLIC_PREFIX):
        return "/" + normalized[len(_PUBLIC_PREFIX):]
    return None


def _iter_manifest_items(spec: dict, only_kind: str = "all") -> list:
    items = spec.get("items", [])
    if only_kind == "all":
        return list(items)
    return [entry for entry in items if entry.get("kind", "shot") == only_kind]


def _asset_record(file_path: Path, output_root: Path, kind: str, theme: str) -> dict:
    digest, size = _sha256_and_size(file_path)
    return {
        "path": _relative_posix(file_path, output_root),
        "sha256": digest,
        "bytes": size,
        "kind": kind,
        "theme": theme,
    }


def write_media_manifest(manifest_path: Path, assets: list, source_manifest: Path, only_kind: str = "all") -> Path:
    """Writes a deterministic SHA-256 media-manifest.json for incremental CDN/R2 syncing."""
    dedup = {}
    for asset in assets:
        dedup[asset["path"]] = asset
    payload = {
        "version": 1,
        "sourceManifest": _relative_posix(source_manifest, config.ROOT),
        "onlyKind": only_kind,
        "assets": [dedup[key] for key in sorted(dedup.keys())],
    }
    manifest_path = manifest_path.resolve()
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return manifest_path


def _check_step_and_crop(errors: list, label: str, entry: dict, capture_manifest: dict,
                         capture_dir: Path, step_name: str, check_crop: bool = True):
    journey, step = find_step(capture_manifest, entry["journey"], step_name)
    if step is None:
        errors.append(f"{label}: step {entry['journey']}/{step_name} not found in {capture_dir}")
        return None, None
    meta_rel = step.get("meta")
    img_rel = step.get("image")
    meta_path = (capture_dir / meta_rel) if meta_rel else None
    img_path = (capture_dir / img_rel) if img_rel else None
    if meta_path is None or not meta_path.is_file():
        errors.append(f"{label}: missing meta file {meta_rel!r} for {entry['journey']}/{step_name} in {capture_dir}")
        return journey, step
    if img_path is None or not img_path.is_file():
        errors.append(f"{label}: missing image file {img_rel!r} for {entry['journey']}/{step_name} in {capture_dir}")
        return journey, step
    crop_spec = entry.get("crop")
    if check_crop and crop_spec and crop_spec != "full":
        from PIL import Image
        meta = config.load_json(meta_path)
        with Image.open(img_path) as im:
            img_size = im.size
        box = resolve_crop(crop_spec, meta, img_size)
        if box is None:
            errors.append(
                f"{label}: crop {crop_spec!r} resolved invalid/empty for "
                f"{entry['journey']}/{step_name} in {capture_dir}"
            )
    return journey, step


def _check_clip_capture(errors: list, label: str, entry: dict, capture_manifest: dict, capture_dir: Path):
    journey, start_step = find_step(capture_manifest, entry["journey"], entry["startStep"])
    if journey is None or start_step is None:
        errors.append(f"{label}: startStep {entry['journey']}/{entry['startStep']} not found in {capture_dir}")
        return
    video_rel = journey.get("video")
    if not video_rel:
        errors.append(f"{label}: journey {entry['journey']} has no video in {capture_dir}")
    else:
        video_path = capture_dir / video_rel
        if not video_path.is_file() or video_path.stat().st_size == 0:
            errors.append(f"{label}: missing or empty video {video_rel!r} in {capture_dir}")
    if entry.get("endStep"):
        _, end_step = find_step(capture_manifest, entry["journey"], entry["endStep"])
        if end_step is None:
            errors.append(f"{label}: endStep {entry['journey']}/{entry['endStep']} not found in {capture_dir}")
    if entry.get("poster"):
        poster_step = entry.get("posterStep", entry["startStep"])
        _check_step_and_crop(errors, label, entry, capture_manifest, capture_dir, poster_step, check_crop=True)


def check_docs_manifest(manifest_path: Path, capture_dir: Path = None, dark_dir: Path = None,
                        output_root: Path = None, only_kind: str = "all", docs_dir: Path = None) -> dict:
    """Validates docs/shots.json entries against captures, output files, and docs/manual/*.md references."""
    if only_kind not in ("all", "shot", "clip"):
        raise ValueError(f"Unsupported only_kind {only_kind!r}; expected 'all', 'shot', or 'clip'")
    resolved_root = (output_root or config.ROOT).resolve()
    resolved_docs = (docs_dir or (config.ROOT / "docs")).resolve()
    spec = config.load_json(manifest_path)
    items = spec.get("items")
    errors = []
    if not isinstance(items, list):
        return {
            "errors": [f"{manifest_path}: 'items' must be a list"],
            "checkedItems": 0,
            "checkedFiles": 0,
            "checkedMarkdownRefs": 0,
            "assetSpecs": [],
        }

    capture_manifest = None
    if capture_dir is not None:
        capture_dir = capture_dir.resolve()
        cm_path = capture_dir / "manifest.json"
        if not cm_path.is_file():
            errors.append(f"capture manifest not found: {cm_path}")
        else:
            capture_manifest = config.load_json(cm_path)

    dark_manifest = None
    if dark_dir is not None:
        dark_dir = dark_dir.resolve()
        dm_path = dark_dir / "manifest.json"
        if not dm_path.is_file():
            errors.append(f"dark capture manifest not found: {dm_path}")
        else:
            dark_manifest = config.load_json(dm_path)

    backed_urls = set()
    asset_specs = []
    checked_items = 0
    checked_files = 0

    for entry in _iter_manifest_items(spec, only_kind):
        checked_items += 1
        item_id = entry.get("id", "<unnamed>")
        kind = entry.get("kind", "shot")
        if kind not in ("shot", "clip"):
            errors.append(f"{item_id}: unknown export kind {kind!r}")
            continue
        if not entry.get("journey"):
            errors.append(f"{item_id}: missing 'journey'")
            continue
        if not entry.get("output"):
            errors.append(f"{item_id}: missing 'output'")
            continue

        include_dark = bool(entry.get("dark", kind == "shot"))
        rel_outputs = [entry["output"]]
        if kind == "clip":
            if entry.get("webm"):
                rel_outputs.append(entry["webm"])
            if entry.get("poster"):
                rel_outputs.append(entry["poster"])

        expected_files = []
        for rel in rel_outputs:
            light_path = resolved_root / rel
            expected_files.append((light_path, "light"))
            url = _public_url_of(rel)
            if url:
                backed_urls.add(url)
            if include_dark:
                dark_path = suffix_dark(light_path)
                expected_files.append((dark_path, "dark"))
                if url:
                    p = Path(url)
                    backed_urls.add(p.with_name(f"{p.stem}-dark{p.suffix}").as_posix())

        if kind == "shot":
            if not entry.get("step"):
                errors.append(f"{item_id}: shot missing 'step'")
            else:
                if capture_manifest is not None:
                    _check_step_and_crop(errors, item_id, entry, capture_manifest, capture_dir, entry["step"], check_crop=True)
                if dark_manifest is not None and include_dark:
                    _check_step_and_crop(errors, f"{item_id} (dark)", entry, dark_manifest, dark_dir, entry["step"], check_crop=True)
        else:
            if not entry.get("startStep"):
                errors.append(f"{item_id}: clip missing 'startStep'")
            else:
                if capture_manifest is not None:
                    _check_clip_capture(errors, item_id, entry, capture_manifest, capture_dir)
                if dark_manifest is not None and include_dark:
                    _check_clip_capture(errors, f"{item_id} (dark)", entry, dark_manifest, dark_dir)

        for file_path, theme in expected_files:
            if not file_path.is_file():
                errors.append(f"{item_id} ({theme}): missing output file {_relative_posix(file_path, resolved_root)}")
            elif file_path.stat().st_size == 0:
                errors.append(f"{item_id} ({theme}): empty output file {_relative_posix(file_path, resolved_root)}")
            else:
                checked_files += 1
                asset_specs.append((file_path, kind, theme))

    checked_md_refs = 0
    manual_dir = resolved_docs / "manual"
    if manual_dir.is_dir():
        seen_refs = set()
        for md_path in sorted(manual_dir.glob("*.md")):
            text = md_path.read_text(encoding="utf-8")
            md_rel = _relative_posix(md_path, resolved_docs.parent)
            for ref in _MANUAL_MEDIA_RE.findall(text):
                if only_kind == "shot" and not ref.startswith("/screens/manual-"):
                    continue
                if only_kind == "clip" and not ref.startswith("/clips/"):
                    continue
                if ref in seen_refs:
                    continue
                seen_refs.add(ref)
                checked_md_refs += 1
                if ref not in backed_urls:
                    errors.append(f"{md_rel}: references {ref} which is not backed by {manifest_path.name}")

    return {
        "errors": errors,
        "checkedItems": checked_items,
        "checkedFiles": checked_files,
        "checkedMarkdownRefs": checked_md_refs,
        "assetSpecs": asset_specs,
    }


def cmd_export_docs(args) -> int:
    output_root = (getattr(args, "output_root", None) or config.ROOT).resolve()
    only_kind = getattr(args, "only_kind", "all") or "all"
    check_mode = bool(getattr(args, "check", False))
    write_manifest_path = getattr(args, "write_manifest", None)
    manifest_path = args.manifest.resolve()

    if check_mode:
        result = check_docs_manifest(
            manifest_path=manifest_path,
            capture_dir=args.capture_dir,
            dark_dir=args.dark_dir,
            output_root=output_root,
            only_kind=only_kind,
        )
        if result["errors"]:
            for err in result["errors"]:
                print(f"error: {err}", file=sys.stderr)
            print(f"Check failed with {len(result['errors'])} error(s).", file=sys.stderr)
            return 1
        if write_manifest_path:
            assets = [_asset_record(fp, output_root, kind, theme) for fp, kind, theme in result["assetSpecs"]]
            written_manifest = write_media_manifest(write_manifest_path, assets, manifest_path, only_kind=only_kind)
            print(f"Wrote media manifest: {written_manifest} ({len(assets)} assets)")
        print(
            f"Checked {result['checkedItems']} manifest items, "
            f"{result['checkedFiles']} output files, and "
            f"{result['checkedMarkdownRefs']} manual media references (ok)."
        )
        return 0

    if not args.capture_dir:
        print("error: --capture-dir is required unless --check is set", file=sys.stderr)
        return 2

    spec = config.load_json(manifest_path)
    exported = 0
    exported_assets = []
    for entry in _iter_manifest_items(spec, only_kind):
        kind = entry.get("kind", "shot")
        out_path = output_root / entry["output"]
        if kind == "shot":
            export_one_shot(entry, args.capture_dir, out_path)
            exported += 1
            exported_assets.append(_asset_record(out_path, output_root, kind, "light"))
            print(f"shot {entry['id']} -> {_relative_posix(out_path, output_root)}")
            if args.dark_dir and entry.get("dark", True):
                dark_out = suffix_dark(out_path)
                export_one_shot(entry, args.dark_dir, dark_out)
                exported += 1
                exported_assets.append(_asset_record(dark_out, output_root, kind, "dark"))
                print(f"shot {entry['id']} (dark) -> {_relative_posix(dark_out, output_root)}")
        elif kind == "clip":
            light_files = export_one_clip(entry, args.capture_dir, out_path, is_dark=False, output_root=output_root)
            exported += 1
            for fp in light_files:
                exported_assets.append(_asset_record(fp, output_root, kind, "light"))
            print(f"clip {entry['id']} -> {_relative_posix(out_path, output_root)}")
            if args.dark_dir and entry.get("dark", False):
                dark_out = suffix_dark(out_path)
                dark_files = export_one_clip(entry, args.dark_dir, dark_out, is_dark=True, output_root=output_root)
                exported += 1
                for fp in dark_files:
                    exported_assets.append(_asset_record(fp, output_root, kind, "dark"))
                print(f"clip {entry['id']} (dark) -> {_relative_posix(dark_out, output_root)}")
        else:
            raise ValueError(f"Unknown export kind {kind!r} in {entry['id']}")

    if write_manifest_path:
        written_manifest = write_media_manifest(write_manifest_path, exported_assets, manifest_path, only_kind=only_kind)
        print(f"Wrote media manifest: {written_manifest} ({len(exported_assets)} assets)")
    print(f"Exported {exported} documentation assets.")
    return 0

