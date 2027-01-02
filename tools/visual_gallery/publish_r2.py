"""Incremental Cloudflare R2 publisher for docs clips and live visual gallery mirrors via Wrangler."""

from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import mimetypes
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from . import config
from .export_docs import cmd_export_docs
from .gallery import build_gallery_data, write_gallery

_MIME_OVERRIDES = {
    ".mp4": "video/mp4",
    ".webm": "video/webm",
    ".m4a": "audio/mp4",
    ".webp": "image/webp",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".svg": "image/svg+xml",
    ".vtt": "text/vtt; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
}

_GALLERY_REDIRECT_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta http-equiv="refresh" content="0;url=__TARGET__">
  <title>__TITLE__</title>
</head>
<body>
  <p>Redirecting to <a href="__TARGET__">__TITLE__</a>...</p>
</body>
</html>
"""


def guess_content_type(path: Path) -> str:
    ext = path.suffix.lower()
    if ext in _MIME_OVERRIDES:
        return _MIME_OVERRIDES[ext]
    guessed, _ = mimetypes.guess_type(str(path))
    return guessed or "application/octet-stream"


def default_cache_control(r2_key: str) -> str:
    name = r2_key.rsplit("/", 1)[-1]
    if name.endswith(".html") or name.endswith("-manifest.json") or name == "manifest.json":
        return "no-cache"
    return "public, max-age=86400"


def sha256_and_size(path: Path) -> tuple:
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


def resolve_wrangler_cmd(override: str = None) -> list:
    if override:
        return [override]
    local_bin = config.ROOT / "docs/site/node_modules/.bin/wrangler"
    if local_bin.is_file() and os.access(local_bin, os.X_OK):
        return [str(local_bin)]
    system_bin = shutil.which("wrangler")
    if system_bin:
        return [system_bin]
    npx_bin = shutil.which("npx")
    if npx_bin:
        return [npx_bin, "--no-install", "wrangler"]
    raise RuntimeError("Could not find wrangler (checked docs/site/node_modules/.bin/wrangler, PATH, and npx)")


def _wrangler_env() -> dict:
    env = os.environ.copy()
    env.setdefault("WRANGLER_HIDE_BANNER", "true")
    return env


def build_object_records(key_to_file: dict) -> dict:
    records = {}
    for key in sorted(key_to_file.keys()):
        path = Path(key_to_file[key])
        digest, size = sha256_and_size(path)
        records[key] = {
            "key": key,
            "file": path,
            "sha256": digest,
            "bytes": size,
            "contentType": guess_content_type(path),
            "cacheControl": default_cache_control(key),
        }
    return records


def diff_manifests(local_records: dict, remote_manifest: dict) -> tuple:
    """Computes (to_upload, skipped, to_delete) from local records and remote r2-manifest.json."""
    remote_map = {}
    if isinstance(remote_manifest, dict):
        for entry in remote_manifest.get("objects", []):
            key = entry.get("key")
            if key:
                remote_map[key] = entry

    to_upload = []
    skipped = []
    for key in sorted(local_records.keys()):
        loc = local_records[key]
        rem = remote_map.get(key)
        if (
            rem is not None
            and rem.get("sha256") == loc["sha256"]
            and rem.get("contentType") == loc["contentType"]
            and rem.get("cacheControl") == loc["cacheControl"]
        ):
            skipped.append(loc)
        else:
            to_upload.append(loc)

    to_delete = sorted(k for k in remote_map.keys() if k not in local_records)
    return to_upload, skipped, to_delete


def serialize_r2_manifest(local_records: dict, bucket: str, target: str) -> dict:
    return {
        "version": 1,
        "bucket": bucket,
        "target": target,
        "objects": [
            {
                "key": rec["key"],
                "sha256": rec["sha256"],
                "bytes": rec["bytes"],
                "contentType": rec["contentType"],
                "cacheControl": rec["cacheControl"],
            }
            for rec in (local_records[k] for k in sorted(local_records.keys()))
        ],
    }


def fetch_remote_manifest(bucket: str, manifest_key: str, public_url: str = None,
                          wrangler_cmd: list = None) -> dict:
    if public_url:
        url = f"{public_url.rstrip('/')}/{manifest_key.lstrip('/')}"
        req = Request(url, headers={"Cache-Control": "no-cache", "User-Agent": f"{config.APP_SLUG}-publish-r2/1"})
        try:
            with urlopen(req, timeout=15) as resp:
                if resp.status == 200:
                    return json.loads(resp.read().decode("utf-8"))
        except (HTTPError, URLError, OSError, json.JSONDecodeError):
            pass

    if wrangler_cmd:
        with tempfile.TemporaryDirectory(prefix="visual-gallery-r2-get-") as tmp:
            dst = Path(tmp) / "manifest.json"
            proc = subprocess.run(
                wrangler_cmd + ["r2", "object", "get", f"{bucket}/{manifest_key}", "--remote", "--file", str(dst)],
                env=_wrangler_env(),
                capture_output=True,
                text=True,
            )
            if proc.returncode == 0 and dst.is_file():
                try:
                    return json.loads(dst.read_text(encoding="utf-8"))
                except json.JSONDecodeError:
                    return {}
    return {}


def _put_one_object(wrangler_cmd: list, bucket: str, record: dict, retries: int = 3) -> None:
    cmd = wrangler_cmd + [
        "r2", "object", "put", f"{bucket}/{record['key']}",
        "--file", str(record["file"]),
        "--remote",
        "--content-type", record["contentType"],
        "--cache-control", record["cacheControl"],
    ]
    last_err = ""
    for attempt in range(1, retries + 1):
        proc = subprocess.run(cmd, env=_wrangler_env(), capture_output=True, text=True)
        if proc.returncode == 0:
            return
        last_err = (proc.stderr or proc.stdout or "").strip()
        if attempt < retries:
            time.sleep(1.5 * attempt)
    raise RuntimeError(f"wrangler r2 object put failed for {bucket}/{record['key']}: {last_err}")


def _delete_one_object(wrangler_cmd: list, bucket: str, key: str, retries: int = 3) -> None:
    cmd = wrangler_cmd + ["r2", "object", "delete", f"{bucket}/{key}", "--remote"]
    last_err = ""
    for attempt in range(1, retries + 1):
        proc = subprocess.run(cmd, env=_wrangler_env(), capture_output=True, text=True)
        if proc.returncode == 0:
            return
        last_err = (proc.stderr or proc.stdout or "").strip()
        if attempt < retries:
            time.sleep(1.5 * attempt)
    raise RuntimeError(f"wrangler r2 object delete failed for {bucket}/{key}: {last_err}")


def sync_to_r2(
    bucket: str,
    target: str,
    manifest_key: str,
    key_to_file: dict,
    *,
    public_url: str = None,
    wrangler_cmd: list = None,
    jobs: int = 8,
    prune: bool = False,
    dry_run: bool = False,
    remote_manifest_override: dict = None,
    put_fn=None,
    delete_fn=None,
) -> dict:
    """Syncs local key->file map to R2 incrementally using SHA-256 manifest diffing."""
    local_records = build_object_records(key_to_file)
    if remote_manifest_override is not None:
        remote_manifest = remote_manifest_override
    else:
        remote_manifest = fetch_remote_manifest(
            bucket, manifest_key, public_url=public_url, wrangler_cmd=None if dry_run else wrangler_cmd
        )
    to_upload, skipped, to_delete = diff_manifests(local_records, remote_manifest)
    upload_bytes = sum(r["bytes"] for r in to_upload)
    skip_bytes = sum(r["bytes"] for r in skipped)

    print(
        f"[r2:{target}] {len(local_records)} total "
        f"({len(to_upload)} to upload [{upload_bytes / 1048576:.2f} MiB], "
        f"{len(skipped)} unchanged [{skip_bytes / 1048576:.2f} MiB]"
        f"{f', {len(to_delete)} to prune' if prune else ''})"
    )

    if dry_run:
        for rec in to_upload[:20]:
            print(f"  + PUT {rec['key']} ({rec['bytes']} B, {rec['contentType']})")
        if len(to_upload) > 20:
            print(f"  ... and {len(to_upload) - 20} more")
        if prune:
            for key in to_delete[:20]:
                print(f"  - DEL {key}")
        return {
            "target": target,
            "total": len(local_records),
            "uploaded": len(to_upload),
            "skipped": len(skipped),
            "deleted": len(to_delete) if prune else 0,
            "dryRun": True,
        }

    uploader = put_fn or (lambda rec: _put_one_object(wrangler_cmd, bucket, rec))
    deleter = delete_fn or (lambda key: _delete_one_object(wrangler_cmd, bucket, key))

    done = 0
    total_up = len(to_upload)
    if total_up > 0:
        workers = max(1, min(int(jobs), total_up))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futs = {pool.submit(uploader, rec): rec for rec in to_upload}
            for fut in as_completed(futs):
                rec = futs[fut]
                fut.result()
                done += 1
                if done == total_up or done % 20 == 0 or total_up <= 20:
                    print(f"  [{done}/{total_up}] PUT {rec['key']} ({rec['bytes'] / 1024:.1f} KiB)")

    deleted = 0
    if prune and to_delete:
        workers = max(1, min(int(jobs), len(to_delete)))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futs = {pool.submit(deleter, key): key for key in to_delete}
            for fut in as_completed(futs):
                key = futs[fut]
                fut.result()
                deleted += 1
                print(f"  [prune {deleted}/{len(to_delete)}] DEL {key}")

    if total_up > 0 or deleted > 0 or not remote_manifest:
        payload = serialize_r2_manifest(local_records, bucket=bucket, target=target)
        with tempfile.TemporaryDirectory(prefix="visual-gallery-r2-manifest-") as tmp:
            mpath = Path(tmp) / "r2-manifest.json"
            mpath.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
            mrec = build_object_records({manifest_key: mpath})[manifest_key]
            uploader(mrec)
            print(f"  [manifest] PUT {manifest_key}")

    return {
        "target": target,
        "total": len(local_records),
        "uploaded": total_up,
        "skipped": len(skipped),
        "deleted": deleted,
        "dryRun": False,
    }


def stage_docs_clips(
    staging_dir: Path,
    *,
    manifest_path: Path,
    capture_dir: Path = None,
    dark_dir: Path = None,
    no_export: bool = False,
) -> dict:
    """Stages docs/shots.json clip outputs and maps them to `clips/...` R2 keys."""
    clips_root = staging_dir / "docs-clips"
    clips_root.mkdir(parents=True, exist_ok=True)
    media_manifest = clips_root / "media-manifest.json"

    if no_export:
        src_clips = config.ROOT / "docs/site/public/clips"
        if not src_clips.is_dir():
            raise FileNotFoundError(f"No clips directory at {src_clips}")
        key_to_file = {}
        for p in sorted(src_clips.rglob("*")):
            if p.is_file():
                rel = p.relative_to(src_clips).as_posix()
                key_to_file[f"clips/{rel}"] = p
        return key_to_file

    class _ExportArgs:
        manifest = manifest_path
        output_root = clips_root
        only_kind = "clip"
        check = False
        write_manifest = media_manifest

    _ExportArgs.capture_dir = capture_dir
    _ExportArgs.dark_dir = dark_dir
    rc = cmd_export_docs(_ExportArgs)
    if rc != 0:
        raise RuntimeError(f"export-docs failed with exit code {rc}")

    key_to_file = {}
    exported_clips = clips_root / "docs/site/public/clips"
    if not exported_clips.is_dir():
        raise FileNotFoundError(f"export-docs did not write clips under {exported_clips}")
    for p in sorted(exported_clips.rglob("*")):
        if p.is_file():
            rel = p.relative_to(exported_clips).as_posix()
            key_to_file[f"clips/{rel}"] = p
    if media_manifest.is_file():
        key_to_file["clips/media-manifest.json"] = media_manifest
    return key_to_file


def _convert_png_to_webp(src: Path, dst: Path, quality: int = 84) -> Path:
    from PIL import Image
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_file() and dst.stat().st_mtime >= src.stat().st_mtime:
        return dst
    with Image.open(src) as im:
        im.convert("RGB").save(dst, format="WEBP", quality=quality, method=4)
    return dst


def _resolve_capture_file(capture_dir: Path, rel_path: str) -> Path:
    return (capture_dir / rel_path).resolve()


def _r2_key_for_capture_rel(rel_path: str, light_name: str, dark_name: str = None) -> str:
    norm = rel_path.replace("\\", "/")
    if dark_name and norm.startswith(f"../{dark_name}/"):
        return f"gallery/{dark_name}/{norm[len(f'../{dark_name}/'):]}"
    return f"gallery/{light_name}/{norm.lstrip('./')}"


def stage_gallery(
    staging_dir: Path,
    capture_dir: Path,
    *,
    dark_dir: Path = None,
    gallery_steps: str = "covers",
    use_webp: bool = True,
    only_journeys: set = None,
) -> dict:
    """Stages a slim, web-optimized R2 gallery mirror (`gallery/...`) with zero broken asset links."""
    capture_dir = capture_dir.resolve()
    dark_dir = dark_dir.resolve() if dark_dir and dark_dir.is_dir() else None
    light_name = capture_dir.name
    dark_name = dark_dir.name if dark_dir else None

    gallery_stage = staging_dir / "gallery"
    gallery_stage.mkdir(parents=True, exist_ok=True)

    # First build metadata to identify covers and referenced media.
    raw_data = build_gallery_data(capture_dir, dark_dir=dark_dir, include_widgets=False)
    journeys = raw_data.get("journeys", [])
    if only_journeys:
        journeys = [j for j in journeys if j["name"] in only_journeys]

    cover_rels = set()
    for j in journeys:
        if j.get("coverImage"):
            cover_rels.add(j["coverImage"])
        if j.get("coverDarkImage"):
            cover_rels.add(j["coverDarkImage"])

    can_webp = False
    if use_webp:
        try:
            from PIL import Image  # noqa: F401
            can_webp = True
        except ImportError:
            can_webp = False

    def _rewrite_image(rel_path: str, is_cover: bool = False):
        if not rel_path:
            return None
        if gallery_steps == "covers" and not is_cover and rel_path not in cover_rels:
            return None
        if can_webp and rel_path.lower().endswith(".png"):
            return rel_path[:-4] + ".webp"
        return rel_path

    # Render slim index.html (without multi-MB widget bounding box dump) with rewritten image paths.
    out_index = gallery_stage / light_name / "index.html"
    out_index.parent.mkdir(parents=True, exist_ok=True)
    write_gallery(
        capture_dir,
        dark_dir=dark_dir,
        include_widgets=False,
        image_rewrite=_rewrite_image,
        only_journeys=only_journeys,
        out_html=out_index,
    )

    redirect_html = gallery_stage / "index.html"
    redirect_title = f"{config.APP_NAME} Visual Gallery"
    redirect_html.write_text(
        _GALLERY_REDIRECT_HTML
        .replace("__TARGET__", f"{light_name}/index.html")
        .replace("__TITLE__", redirect_title),
        encoding="utf-8",
    )

    key_to_file = {
        "gallery/index.html": redirect_html,
        f"gallery/{light_name}/index.html": out_index,
    }

    def _add_media_rel(rel_path: str):
        if not rel_path:
            return
        src = _resolve_capture_file(capture_dir, rel_path)
        if not src.is_file():
            return
        key = _r2_key_for_capture_rel(rel_path, light_name, dark_name)
        key_to_file[key] = src

    image_jobs = []

    def _queue_image(orig_rel: str, is_cover: bool):
        if not orig_rel:
            return
        rewritten = _rewrite_image(orig_rel, is_cover=is_cover)
        if not rewritten:
            return
        src = _resolve_capture_file(capture_dir, orig_rel)
        if not src.is_file():
            return
        key = _r2_key_for_capture_rel(rewritten, light_name, dark_name)
        if key in key_to_file:
            return
        if rewritten != orig_rel and can_webp:
            dst = gallery_stage / key[len("gallery/"):]
            image_jobs.append((src, dst, key))
        else:
            key_to_file[key] = src

    for j in journeys:
        for field in (
            "video", "captions", "narratedVideo", "narratedCaptions",
            "darkVideo", "darkCaptions", "darkNarratedVideo", "darkNarratedCaptions",
        ):
            _add_media_rel(j.get(field))

        for tracks_key in ("captionTracks", "darkCaptionTracks"):
            tracks = j.get(tracks_key) or {}
            if isinstance(tracks, dict):
                for track in tracks.values():
                    if isinstance(track, dict) and track.get("audio"):
                        _add_media_rel(track["audio"])

        _queue_image(j.get("coverImage"), is_cover=True)
        _queue_image(j.get("coverDarkImage"), is_cover=True)

        if gallery_steps == "all":
            for s in j.get("steps", []):
                _queue_image(s.get("image"), is_cover=False)
                _queue_image(s.get("darkImage"), is_cover=False)

    if image_jobs:
        with ThreadPoolExecutor(max_workers=min(8, len(image_jobs))) as pool:
            futs = {pool.submit(_convert_png_to_webp, src, dst): key for src, dst, key in image_jobs}
            for fut in as_completed(futs):
                key = futs[fut]
                key_to_file[key] = fut.result()

    return key_to_file


def cmd_publish_r2(args) -> int:
    wrangler_cmd = resolve_wrangler_cmd(getattr(args, "wrangler", None))
    bucket = args.bucket or config.DEFAULT_R2_BUCKET
    if not bucket:
        raise RuntimeError("R2 bucket not specified; pass --bucket or set r2.bucket in visual-gallery.json")
    public_url = (args.public_url if args.public_url is not None else config.DEFAULT_R2_PUBLIC_URL).rstrip("/") or None
    staging_root = (
        args.staging_dir.resolve()
        if args.staging_dir
        else Path(tempfile.gettempdir()) / f"{config.APP_SLUG}-r2-staging"
    )
    staging_root.mkdir(parents=True, exist_ok=True)

    capture_dir = args.capture_dir.resolve() if args.capture_dir else config.DEFAULT_OUT.resolve()
    dark_dir = args.dark_dir.resolve() if args.dark_dir else (capture_dir.parent / f"{capture_dir.name}-dark")
    if not dark_dir.is_dir():
        dark_dir = None

    only_journeys = {
        name.strip() for item in (args.gallery_only or []) for name in item.split(",") if name.strip()
    } or None
    if getattr(args, "flagships", False):
        manifest_path = capture_dir / "manifest.json"
        if not manifest_path.is_file():
            raise FileNotFoundError(f"No manifest.json in {capture_dir}")
        flagships = config.resolve_flagship_journeys(config.load_json(manifest_path))
        only_journeys = flagships if only_journeys is None else (only_journeys & flagships)

    targets = ["docs-clips", "gallery"] if args.target == "all" else [args.target]
    for target in targets:
        if target == "docs-clips":
            key_to_file = stage_docs_clips(
                staging_root,
                manifest_path=args.manifest.resolve(),
                capture_dir=capture_dir if capture_dir.is_dir() else None,
                dark_dir=dark_dir,
                no_export=args.no_export,
            )
            sync_to_r2(
                bucket,
                target="docs-clips",
                manifest_key="clips/r2-manifest.json",
                key_to_file=key_to_file,
                public_url=public_url,
                wrangler_cmd=wrangler_cmd,
                jobs=args.jobs,
                prune=args.prune,
                dry_run=args.dry_run,
            )
            if public_url:
                print(f"Docs clips base URL: DOCS_CLIPS_BASE_URL={public_url}")
        elif target == "gallery":
            key_to_file = stage_gallery(
                staging_root,
                capture_dir,
                dark_dir=dark_dir,
                gallery_steps=args.gallery_steps,
                use_webp=not args.no_webp,
                only_journeys=only_journeys,
            )
            sync_to_r2(
                bucket,
                target="gallery",
                manifest_key="gallery/r2-manifest.json",
                key_to_file=key_to_file,
                public_url=public_url,
                wrangler_cmd=wrangler_cmd,
                jobs=args.jobs,
                prune=args.prune,
                dry_run=args.dry_run,
            )
            if public_url:
                print(f"Live R2 gallery: {public_url}/gallery/{capture_dir.name}/index.html")
    return 0
