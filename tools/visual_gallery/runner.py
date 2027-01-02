"""Headless UsabilitySuite runner and incremental capture directory merger."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from . import config
from .export_docs import burn_capture_videos, cmd_export_docs
from .gallery import write_gallery
from .narrate import _maybe_reexec_tts_venv, narrate_capture_dirs


def _suite_flags(out_dir: Path, video: bool, dark: bool, scale: float, fps: int, strict: bool,
                 pace: float = 1.0) -> list:
    flag = f"--video={out_dir}" if video else f"--visual={out_dir}"
    flags = [flag, f"--scale={scale}", f"--fps={fps}", f"--pace={pace}"]
    if dark:
        flags.append("--dark")
    if strict:
        flags.append("--strict")
    return flags


def run_suite(out_dir: Path, video: bool, dark: bool, scale: float, fps: int, strict: bool, journeys: list,
              pace: float = 1.0) -> int:
    hx = config.get_haxeon_bin()
    cmd = [
        str(hx), "run", "--project", str(config.USABILITY_PROJECT), "--",
        *_suite_flags(out_dir, video, dark, scale, fps, strict, pace=pace),
    ]
    cmd.extend(journeys)
    print("+", " ".join(cmd), flush=True)
    result = subprocess.run(cmd, cwd=config.ROOT)
    return result.returncode


def prepare_launch_plan(haxeon_bin: Path = None) -> dict:
    """Builds the configured usability project once via `haxeon run --launch-plan` and returns the launch details JSON
    (exact `hl` binary, `main.hl` path, `cwd`, and native library `environment`)."""
    hx = haxeon_bin if haxeon_bin is not None else config.get_haxeon_bin()
    with tempfile.NamedTemporaryFile(prefix="visual-gallery-launch-plan-", suffix=".json", delete=False) as tf:
        plan_path = Path(tf.name)
    try:
        cmd = [str(hx), "run", "--project", str(config.USABILITY_PROJECT), "--launch-plan", str(plan_path)]
        print("+", " ".join(cmd), flush=True)
        result = subprocess.run(cmd, cwd=config.ROOT)
        if result.returncode != 0:
            raise RuntimeError(f"Failed to build usability launch plan (exit {result.returncode})")
        return config.load_json(plan_path)
    finally:
        plan_path.unlink(missing_ok=True)


def _plan_env(plan: dict) -> dict:
    env = dict(os.environ)
    env.update({str(k): str(v) for k, v in plan.get("environment", {}).items()})
    return env


def list_journeys(plan: dict) -> list:
    """Enumerates all registered journeys directly from the compiled `main.hl` binary."""
    cmd = [plan["command"], *plan.get("arguments", []), "--list-journeys"]
    out = subprocess.check_output(cmd, cwd=plan.get("cwd") or config.ROOT, env=_plan_env(plan), text=True)
    return [line.strip() for line in out.splitlines() if line.strip()]


def _run_with_peak_rss(cmd: list, cwd, env: dict):
    """Runs `cmd` and returns `(returncode, peak_rss_mb)` using `os.wait4` on POSIX."""
    if not hasattr(os, "wait4") or not hasattr(os, "waitstatus_to_exitcode"):
        return subprocess.run(cmd, cwd=cwd, env=env).returncode, None
    proc = subprocess.Popen(cmd, cwd=cwd, env=env)
    try:
        _, status, rusage = os.wait4(proc.pid, 0)
        rc = os.waitstatus_to_exitcode(status)
        proc.returncode = rc
        return rc, rusage.ru_maxrss / 1024.0
    except KeyboardInterrupt:
        proc.terminate()
        proc.wait()
        raise


def run_suite_per_journey(out_dir: Path, video: bool, dark: bool, scale: float, fps: int, strict: bool,
                          journeys: list, pace: float = 1.0, plan: dict = None) -> int:
    """Builds `app/tests/usability` once, then runs each journey in its own fresh `hl` subprocess and merges
    results into `out_dir` so peak RSS stays bounded to a single journey."""
    active_plan = plan if plan is not None else prepare_launch_plan()
    target_journeys = list(journeys) if journeys else list_journeys(active_plan)
    env = _plan_env(active_plan)
    cwd = active_plan.get("cwd") or config.ROOT
    base_cmd = [active_plan["command"], *active_plan.get("arguments", [])]

    exit_code = 0
    max_rss_mb = 0.0
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="visual-gallery-per-journey-") as tmp_root:
        for idx, name in enumerate(target_journeys, start=1):
            tmp_jdir = Path(tmp_root) / name
            cmd = [*base_cmd, *_suite_flags(tmp_jdir, video, dark, scale, fps, strict, pace=pace), name]
            print(f"[{idx}/{len(target_journeys)}] + {name}", flush=True)
            rc, rss_mb = _run_with_peak_rss(cmd, cwd=cwd, env=env)
            if rss_mb is not None:
                max_rss_mb = max(max_rss_mb, rss_mb)
                print(f"  -> exit={rc} peak_rss={rss_mb:.1f} MiB", flush=True)
            if rc != 0:
                exit_code = rc
            merge_capture_dir(tmp_jdir, out_dir)
    if max_rss_mb > 0.0:
        print(f"Per-journey max subprocess peak RSS: {max_rss_mb:.1f} MiB", flush=True)
    return exit_code


def should_run_per_journey(per_journey_flag, video: bool, journeys: list) -> bool:
    """Resolves whether to run journeys in isolated `hl` subprocesses."""
    if per_journey_flag is True:
        return True
    if per_journey_flag is False:
        return False
    # Auto: isolate whenever recording video for multiple (or all) journeys and `hl` is available.
    multi = len(journeys) != 1
    return bool(video and multi and config.find_hl_binary(config.get_haxeon_bin()) is not None)


def merge_capture_dir(src_dir: Path, dst_dir: Path) -> list:
    """Merges journeys captured in `src_dir` into an existing `dst_dir` without discarding unrelated journeys."""
    src_manifest_path = src_dir / "manifest.json"
    if not src_manifest_path.is_file():
        return []
    src_manifest = config.load_json(src_manifest_path)
    dst_dir.mkdir(parents=True, exist_ok=True)
    dst_manifest_path = dst_dir / "manifest.json"
    updated = {j["name"]: j for j in src_manifest.get("journeys", [])}

    for name in updated:
        src_jdir = src_dir / name
        dst_jdir = dst_dir / name
        if dst_jdir.exists():
            shutil.rmtree(dst_jdir)
        if src_jdir.is_dir():
            shutil.copytree(src_jdir, dst_jdir)

    if dst_manifest_path.is_file():
        dst_manifest = config.load_json(dst_manifest_path)
        merged = []
        seen = set()
        for existing in dst_manifest.get("journeys", []):
            name = existing["name"]
            if name in updated:
                merged.append(updated[name])
                seen.add(name)
            else:
                merged.append(existing)
        for name, entry in updated.items():
            if name not in seen:
                merged.append(entry)
        dst_manifest["journeys"] = merged
    else:
        dst_manifest = src_manifest

    dst_manifest_path.write_text(json.dumps(dst_manifest, indent=2) + "\n", encoding="utf-8")
    return list(updated.keys())


def cmd_run(args) -> int:
    if args.narrate and args.video and args.tts_engine != "none":
        _maybe_reexec_tts_venv(args.tts_engine)
    journeys = [name.strip() for item in (args.only or []) for name in item.split(",") if name.strip()]
    out_dir = args.out.resolve()
    dark_dir = out_dir.with_name(out_dir.name + "-dark") if args.both_themes else None
    use_merge = bool(args.merge and journeys and (out_dir / "manifest.json").is_file())
    per_journey = should_run_per_journey(getattr(args, "per_journey", None), args.video, journeys)

    def _run_one(target_dir: Path, is_dark: bool, active_plan):
        if per_journey:
            return run_suite_per_journey(
                target_dir, args.video, is_dark, args.scale, args.fps, args.strict,
                journeys, pace=args.pace, plan=active_plan,
            )
        return run_suite(
            target_dir, args.video, is_dark, args.scale, args.fps, args.strict,
            journeys, pace=args.pace,
        )

    shared_plan = prepare_launch_plan() if per_journey else None
    if use_merge:
        with tempfile.TemporaryDirectory(prefix="visual-gallery-merge-") as tmp:
            tmp_light = Path(tmp) / "light"
            tmp_dark = Path(tmp) / "dark"
            code = _run_one(tmp_light, args.dark and not args.both_themes, shared_plan)
            merged_names = set(merge_capture_dir(tmp_light, out_dir))
            if dark_dir is not None:
                dark_code = _run_one(tmp_dark, True, shared_plan)
                code = code or dark_code
                merged_names.update(merge_capture_dir(tmp_dark, dark_dir))
        narrate_only = merged_names or set(journeys)
    else:
        code = _run_one(out_dir, args.dark and not args.both_themes, shared_plan)
        if dark_dir is not None:
            dark_code = _run_one(dark_dir, True, shared_plan)
            code = code or dark_code
        narrate_only = set(journeys) if journeys else None

    if (out_dir / "manifest.json").is_file():
        if args.narrate and args.video and args.tts_engine != "none":
            narrate_capture_dirs(
                out_dir,
                dark_dir=dark_dir,
                engine=args.tts_engine,
                voice=args.tts_voice,
                cache_dir=args.tts_cache.resolve(),
                only=narrate_only,
                jobs=args.jobs,
            )
        if args.burn_captions and args.video:
            burn_capture_videos(out_dir)
            if dark_dir is not None and (dark_dir / "manifest.json").is_file():
                burn_capture_videos(dark_dir)
        gallery = write_gallery(out_dir, dark_dir=dark_dir, baseline_dir=args.baseline)
        print(f"Gallery: file://{gallery}")
        if args.export_docs:
            export_args = argparse.Namespace(
                manifest=args.export_docs,
                capture_dir=out_dir,
                dark_dir=dark_dir,
                output_root=config.ROOT,
                only_kind="all",
                check=False,
                write_manifest=None,
            )
            export_code = cmd_export_docs(export_args)
            code = code or export_code
    return code
