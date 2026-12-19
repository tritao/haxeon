#!/usr/bin/env python3
"""Compile tracked example projects in place, without writing into the checkout.

Each project builds from its own sources, as its users build it, with its build directory (`--build-dir`), its output
and the build caches in a temporary directory."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib

root = Path(__file__).resolve().parents[2]


def projects():
    # Package examples are tracked projects, the Showcase among them.
    paths = subprocess.check_output(["git", "ls-files", "-z", "--", "packages/**/haxeon.toml"], cwd=root)
    manifests = sorted(root / os.fsdecode(path) for path in paths.split(b"\0")
                       if path and "examples" in Path(os.fsdecode(path)).parts)
    if not manifests:
        raise RuntimeError("No example project manifests found")
    return manifests


def main():
    manifests = projects()
    with tempfile.TemporaryDirectory(prefix="haxeon-example-builds-") as tmp:
        work = Path(tmp)
        env = os.environ.copy()
        env["HAXEON_COMPILER_SOURCE"] = str(root / "src")
        env["XDG_CACHE_HOME"] = str(work / "cache")
        env["HAXEON_SOURCE_CACHE"] = str(work / "source-cache")
        env["HAXEON_ARTIFACT_CACHE"] = str(work / "artifact-cache")
        env["HAXEON_NATIVE_CACHE"] = "off"
        env["TMPDIR"] = str(work / "tmp")
        (work / "tmp").mkdir()
        for index, source in enumerate(manifests):
            project = source.parent.relative_to(root)
            manifest = tomllib.loads(source.read_text())
            declared = manifest.get("target")
            if declared is None:
                platforms = manifest.get("app", {}).get("platforms", [])
                targets = ["wasm32"] if platforms == ["web"] else ["host"]
            else:
                targets = ["host"] if declared == "host" else ["host", declared]
            for target in targets:
                output = work / f"example-{index}-{target}.module"
                command = [str(root / "scripts/haxeon"), "build", "--compiler-only",
                           "--project", str(source), "--target", target,
                           "--build-dir", str(work / f"example-{index}-{target}"),
                           "--output", str(output)]
                result = subprocess.run(command, cwd=root, env=env, text=True,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                if result.returncode:
                    print(result.stdout, end="", file=sys.stderr)
                    raise RuntimeError(f"{project} target {target}: exit {result.returncode}")
                if not output.is_file() or not output.stat().st_size:
                    raise RuntimeError(f"{project} target {target}: empty output")
                print(f"PASS: {project} compiles for {target}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"example builds: {error}", file=sys.stderr)
        sys.exit(1)
