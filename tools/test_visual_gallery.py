#!/usr/bin/env python3
"""Unit tests for tools/visual-gallery.py (gallery HTML generation, pixel diffing, narration, R2 sync, and doc export)."""

import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

from PIL import Image

TOOL = Path(__file__).with_name("visual-gallery.py")
_spec = importlib.util.spec_from_file_location("visual_gallery", TOOL)
vg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(vg)


def write_capture(root: Path, color: tuple, theme: str = "light", finding: bool = False):
    jdir = root / "basicSceneEditing"
    jdir.mkdir(parents=True, exist_ok=True)
    img_path = jdir / "00-launch.png"
    Image.new("RGB", (160, 100), color).save(img_path)
    meta = {
        "journey": "basicSceneEditing",
        "step": "launch",
        "index": 0,
        "logicalWidth": 160,
        "logicalHeight": 100,
        "framebufferWidth": 160,
        "framebufferHeight": 100,
        "pixelScale": 1.0,
        "theme": theme,
        "videoTimeSeconds": 0.0,
        "findings": [{
            "rule": "text-overflow",
            "subject": 'text "Too long"',
            "place": "toolbar",
            "detail": "overflows by 12px",
            "bounds": {"x": 10, "y": 10, "width": 40, "height": 20},
        }] if finding else [],
        "widgets": [{
            "label": "Scene perspective GPU view",
            "role": "image",
            "interactive": False,
            "bounds": {"x": 20, "y": 10, "width": 120, "height": 80},
        }],
    }
    (jdir / "00-launch.json").write_text(json.dumps(meta), encoding="utf-8")
    manifest = {
        "version": 1,
        "theme": theme,
        "pixelScale": 1.0,
        "recordVideo": False,
        "fps": 30,
        "journeys": [{
            "name": "basicSceneEditing",
            "passed": True,
            "error": None,
            "durationMs": 42,
            "video": None,
            "steps": [{
                "index": 0,
                "name": "launch",
                "slug": "launch",
                "image": "basicSceneEditing/00-launch.png",
                "meta": "basicSceneEditing/00-launch.json",
                "width": 160,
                "height": 100,
                "findings": 1 if finding else 0,
                "videoTimeSeconds": 0.0,
            }],
        }],
    }
    (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")


_TEST_CONFIG = {
    "appName": "DemoApp",
    "project": "tests/usability/haxeon.toml",
    "outDir": "build/usability-visual",
    "ttsCacheDir": "build/tts-cache",
    "docsManifest": "docs/shots.json",
    "defaultDomain": "Workspace",
    "acronyms": ["Cad", "Api"],
    "domainRules": [
        {"domain": "Modeling", "prefixes": ["cad"], "contains": ["sketch"]},
        {"domain": "Automation", "prefixes": ["auto"], "contains": ["sensor"]},
    ],
    "domainOrder": ["Workspace", "Modeling", "Automation"],
    "subcategoryOrder": {
        "Workspace": ["Onboarding", "Settings"],
        "Modeling": ["Parts", "Sketching"],
    },
    "journeyCatalog": {
        "startDiscovery": ["Workspace", "Onboarding", "Start Discovery"],
        "basicSceneEditing": ["Workspace", "Onboarding", "Basic Scene Editing"],
        "editorSettings": ["Workspace", "Settings", "Editor Settings"],
        "statusErrors": ["Workspace", "Settings", "Status Errors"],
        "firstPart": ["Modeling", "Parts", "First Part"],
        "partRecovery": ["Modeling", "Parts", "Part Recovery"],
        "sketchFlow": ["Modeling", "Sketching", "Sketch Flow"],
        "cadApiHelper": ["Modeling", "Sketching", "CAD API Helper"],
    },
    "flagships": ["basicSceneEditing"],
    "qaJourneys": ["statusErrors", "narrowShellQa"],
    "firstStepCovers": ["startDiscovery"],
    "r2": {"bucket": "demo-media", "publicUrl": "https://demo-docs.example.com"},
}


class VisualGalleryTests(unittest.TestCase):
    def setUp(self):
        from visual_gallery import config as config_mod
        self._cfg_tmp = tempfile.TemporaryDirectory()
        cfg_root = Path(self._cfg_tmp.name)
        cfg_file = cfg_root / "visual-gallery.json"
        cfg_file.write_text(json.dumps(_TEST_CONFIG), encoding="utf-8")
        config_mod.configure(root=cfg_root, config_path=cfg_file)

    def tearDown(self):
        from visual_gallery import config as config_mod
        config_mod.reset_defaults()
        self._cfg_tmp.cleanup()

    def test_configure_loads_custom_visual_gallery_json(self):
        from visual_gallery import config as config_mod
        # Verify generic built-in defaults have no app-specific bucket or journey catalog.
        config_mod.reset_defaults()
        self.assertEqual(config_mod.APP_NAME, "Haxeon")
        self.assertEqual(config_mod.JOURNEY_CATALOG, {})
        self.assertEqual(config_mod.FLAGSHIP_JOURNEYS, frozenset())
        self.assertEqual(config_mod.QA_JOURNEYS, frozenset())
        self.assertEqual(config_mod.DEFAULT_R2_BUCKET, "")
        self.assertEqual(config_mod.DEFAULT_R2_PUBLIC_URL, "")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_path = root / "visual-gallery.json"
            cfg_path.write_text(json.dumps({
                "appName": "CustomSuite",
                "project": "suite/haxeon.toml",
                "outDir": "out/vis",
                "ttsCacheDir": "out/tts",
                "docsManifest": "manual/shots.json",
                "domainOrder": ["Core"],
                "subcategoryOrder": {"Core": ["Smoke"]},
                "journeyCatalog": {"smokeTest": ["Core", "Smoke", "Smoke Test"]},
                "flagships": ["smokeTest"],
                "qaJourneys": ["smokeQa"],
                "r2": {"bucket": "custom-bucket", "publicUrl": "https://cdn.example.invalid"},
            }), encoding="utf-8")
            config_mod.configure(root=root, config_path=cfg_path)
            self.assertEqual(config_mod.ROOT, root.resolve())
            self.assertEqual(config_mod.APP_NAME, "CustomSuite")
            self.assertEqual(config_mod.USABILITY_PROJECT, root.resolve() / "suite/haxeon.toml")
            self.assertEqual(config_mod.DEFAULT_OUT, root.resolve() / "out/vis")
            self.assertEqual(config_mod.DEFAULT_TTS_CACHE, root.resolve() / "out/tts")
            self.assertEqual(config_mod.DEFAULT_DOCS_MANIFEST, root.resolve() / "manual/shots.json")
            self.assertEqual(config_mod.DOMAIN_ORDER, ["Core"])
            self.assertEqual(config_mod.SUBCATEGORY_ORDER, {"Core": ["Smoke"]})
            self.assertEqual(config_mod.JOURNEY_CATALOG["smokeTest"], ("Core", "Smoke", "Smoke Test"))
            self.assertEqual(config_mod.JOURNEY_ORDER, {"smokeTest": 0})
            self.assertEqual(config_mod.FLAGSHIP_JOURNEYS, frozenset({"smokeTest"}))
            self.assertEqual(config_mod.QA_JOURNEYS, frozenset({"smokeQa"}))
            self.assertEqual(config_mod.DEFAULT_R2_BUCKET, "custom-bucket")
            self.assertEqual(config_mod.DEFAULT_R2_PUBLIC_URL, "https://cdn.example.invalid")
            self.assertEqual(config_mod.classify_journey("smokeTest"), ("Core", "Smoke", "Smoke Test"))

    def test_gallery_with_dark_and_baseline_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            light = base / "light"
            dark = base / "dark"
            prev = base / "prev"
            write_capture(light, (240, 240, 240), theme="light", finding=True)
            write_capture(dark, (24, 26, 31), theme="dark")
            write_capture(prev, (200, 240, 240), theme="light")

            out_html = vg.write_gallery(light, dark_dir=dark, baseline_dir=prev)
            self.assertTrue(out_html.is_file())
            text = out_html.read_text(encoding="utf-8")
            self.assertIn("DemoApp Visual Usability Gallery", text)
            self.assertIn("basicSceneEditing", text)
            self.assertIn("Workspace", text)
            self.assertIn("Onboarding", text)
            self.assertIn("text-overflow", text)
            self.assertIn("Pause at steps", text)
            self.assertIn("Playback speed", text)
            self.assertIn("playbackRate", text)
            self.assertIn("nofullscreen", text)
            self.assertIn("stage-fs-btn", text)
            self.assertIn("toggleStageFullscreen", text)
            self.assertTrue((light / "_diffs/basicSceneEditing/00-launch.png").is_file())

    def test_classify_journey_hierarchy(self):
        self.assertEqual(
            vg.classify_journey("sketchFlow"),
            ("Modeling", "Sketching", "Sketch Flow"),
        )
        self.assertEqual(
            vg.classify_journey("cadCustomExtrude"),
            ("Modeling", "General", "CAD Custom Extrude"),
        )
        dom, sub, title = vg.classify_journey("sensorApiCheck")
        self.assertEqual((dom, sub, title), ("Automation", "General", "Sensor API Check"))

    def test_manifest_taxonomy_overrides_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["journeys"][0]["domain"] = "Custom Domain"
            manifest["journeys"][0]["subcategory"] = "Custom Group"
            manifest["journeys"][0]["title"] = "Custom Title"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            data = vg.build_gallery_data(cap)
            j = data["journeys"][0]
            self.assertEqual((j["domain"], j["subcategory"], j["title"]),
                             ("Custom Domain", "Custom Group", "Custom Title"))

    def test_gallery_orders_subcategories_and_journeys_by_progression(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            base_j = manifest["journeys"][0]
            # Put journeys in deliberately scrambled test-execution order
            scrambled = [
                ("sketchFlow", "Modeling", "Sketching", "Sketch Flow"),
                ("partRecovery", "Modeling", "Parts", "Part Recovery"),
                ("firstPart", "Modeling", "Parts", "First Part"),
                ("statusErrors", "Workspace", "Settings", "Status Errors"),
                ("editorSettings", "Workspace", "Settings", "Editor Settings"),
                ("startDiscovery", "Workspace", "Onboarding", "Start Discovery"),
            ]
            manifest["journeys"] = [
                {**base_j, "name": n, "domain": d, "subcategory": s, "title": t}
                for n, d, s, t in scrambled
            ]
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            data = vg.build_gallery_data(cap)
            ordered_names = [j["name"] for j in data["journeys"]]
            self.assertEqual(ordered_names, [
                "startDiscovery",
                "editorSettings",
                "statusErrors",
                "firstPart",
                "partRecovery",
                "sketchFlow",
            ])

    def test_export_viewport_crop_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cap = base / "cap"
            write_capture(cap, (100, 150, 200))
            out_webp = base / "exported/viewport.webp"
            vg.export_one_shot(
                {"journey": "basicSceneEditing", "step": "launch", "crop": "viewport", "quality": 85},
                cap,
                out_webp,
            )
            self.assertTrue(out_webp.is_file())
            with Image.open(out_webp) as im:
                self.assertEqual(im.size, (120, 80))

    def test_export_rect_crop_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cap = base / "cap"
            write_capture(cap, (100, 150, 200))
            out_webp = base / "exported/rect.webp"
            vg.export_one_shot(
                {"journey": "basicSceneEditing", "step": "launch", "crop": {"rect": [10, 20, 80, 50]}, "quality": 85},
                cap,
                out_webp,
            )
            self.assertTrue(out_webp.is_file())
            with Image.open(out_webp) as im:
                self.assertEqual(im.size, (80, 50))

    def test_component_lab_gallery_generation(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "lab"
            cap.mkdir(parents=True, exist_ok=True)
            for variant, size in [("light-1x", (160, 100)), ("dark-1x", (160, 100)),
                                  ("light-2x", (320, 200)), ("dark-2x", (320, 200))]:
                vdir = cap / variant
                vdir.mkdir(exist_ok=True)
                Image.new("RGB", size, (40, 60, 80)).save(vdir / "buttons.png")
            manifest = {
                "version": 1,
                "kind": "component-lab",
                "logicalWidth": 160,
                "logicalHeight": 100,
                "variants": [
                    {"id": "light-1x", "label": "Light 1x", "theme": "light", "scale": 1.0},
                    {"id": "dark-1x", "label": "Dark 1x", "theme": "dark", "scale": 1.0},
                    {"id": "light-2x", "label": "Light 2x", "theme": "light", "scale": 2.0},
                    {"id": "dark-2x", "label": "Dark 2x", "theme": "dark", "scale": 2.0},
                ],
                "stories": [{
                    "id": "buttons",
                    "title": "Buttons & Actions",
                    "group": "Controls",
                    "description": "Primary, secondary, and disabled <buttons>.",
                    "shots": [
                        {"variant": "light-1x", "image": "light-1x/buttons.png", "width": 160, "height": 100},
                        {"variant": "dark-1x", "image": "dark-1x/buttons.png", "width": 160, "height": 100},
                        {"variant": "light-2x", "image": "light-2x/buttons.png", "width": 320, "height": 200},
                        {"variant": "dark-2x", "image": "dark-2x/buttons.png", "width": 320, "height": 200},
                    ],
                }],
            }
            (cap / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            out_html = vg.write_gallery(cap)
            self.assertEqual(out_html, cap / "index.html")
            self.assertTrue(out_html.is_file())
            text = out_html.read_text(encoding="utf-8")
            self.assertIn("DemoApp Component Lab Golden Gallery", text)
            self.assertIn("Buttons &amp; Actions", text)
            self.assertIn("&lt;buttons&gt;", text)
            self.assertIn('data-1x="light-1x/buttons.png"', text)
            self.assertIn('data-2x="dark-2x/buttons.png"', text)
            self.assertIn("id=\"scale2\"", text)
            self.assertIn("id=\"lightbox\"", text)

            direct_html = vg.write_lab_gallery(cap)
            self.assertEqual(direct_html.read_text(encoding="utf-8"), text)

    def test_tier_filtering_and_qa_deeplink_markup(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            base_j = manifest["journeys"][0]
            manifest["journeys"] = [
                {**base_j, "name": "basicSceneEditing", "tier": "walkthrough"},
                {**base_j, "name": "statusErrors", "tier": "qa"},
                # Also verify fallback classification when tier is omitted in older manifests.
                {**base_j, "name": "narrowShellQa"},
            ]
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            data = vg.build_gallery_data(cap)
            tiers = {j["name"]: j["tier"] for j in data["journeys"]}
            self.assertEqual(tiers, {
                "basicSceneEditing": "walkthrough",
                "statusErrors": "qa",
                "narrowShellQa": "qa",
            })

            out_html = vg.write_gallery(cap)
            text = out_html.read_text(encoding="utf-8")
            self.assertIn("Show QA tests", text)
            self.assertIn("showQa: false", text)
            self.assertIn('j.tier === "qa" && !state.showQa', text)
            self.assertIn("video-narration", text)
            self.assertIn('track.track.mode = "hidden"', text)

    def test_narrate_pipeline_caching_freeze_pad_and_vtt_sync(self):
        import subprocess
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cap = base / "cap"
            cache = base / "tts-cache"
            write_capture(cap, (28, 32, 40), theme="dark")
            jdir = cap / "basicSceneEditing"
            src_mp4 = jdir / "journey.mp4"
            subprocess.run(
                [
                    "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                    "-f", "lavfi", "-i", "color=c=#202838:s=160x100:r=15:d=2.0",
                    "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                    str(src_mp4),
                ],
                check=True,
            )
            events = [
                {"startSeconds": 0.0, "endSeconds": 1.0, "kind": "step",
                 "text": "Add a rectangle to the scene and inspect its transform properties."},
                {"startSeconds": 1.0, "endSeconds": 2.0, "kind": "step",
                 "text": "Save the project cleanly after editing."},
            ]
            (jdir / "events.json").write_text(json.dumps(events), encoding="utf-8")
            (jdir / "journey.vtt").write_text(
                "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nAdd a rectangle.\n",
                encoding="utf-8",
            )
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["journeys"][0]["video"] = "basicSceneEditing/journey.mp4"
            manifest["journeys"][0]["captions"] = "basicSceneEditing/journey.vtt"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            # First run synthesizes both clips and extends video duration via freeze-padding.
            first = vg.narrate_journey(jdir, src_mp4, jdir / "events.json", "mock", "mock-v1", cache)
            self.assertFalse(first["skipped"])
            self.assertEqual(first["synthesized"], 2)
            self.assertEqual(first["cacheHits"], 0)
            self.assertGreater(first["padAdded"], 0.5)
            self.assertGreater(first["narratedDuration"], first["originalDuration"] + 0.5)

            out_mp4 = jdir / "journey-narrated.mp4"
            out_vtt = jdir / "journey-narrated.vtt"
            self.assertTrue(out_mp4.is_file())
            self.assertTrue(out_vtt.is_file())
            # Silent original remains intact.
            self.assertTrue(src_mp4.is_file())

            # Verify muxed audio stream + extended duration via ffprobe.
            probe = json.loads(subprocess.check_output(
                ["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(out_mp4)],
                text=True,
            ))
            codec_types = {s["codec_type"] for s in probe["streams"]}
            self.assertIn("video", codec_types)
            self.assertIn("audio", codec_types)
            actual_dur = float(probe["format"]["duration"])
            self.assertGreater(actual_dur, 2.5)

            # Verify VTT timestamps are monotonically shifted.
            vtt_text = out_vtt.read_text(encoding="utf-8")
            self.assertIn("WEBVTT", vtt_text)
            self.assertIn("Add a rectangle to the scene", vtt_text)
            self.assertIn("Save the project cleanly after editing.", vtt_text)
            self.assertNotIn("00:00:01.000 -->", vtt_text)

            # Second run hits SHA-256 WAV cache for both clips and updates manifest via narrate_capture_dir.
            res = vg.narrate_capture_dir(cap, engine="mock", voice="mock-v1", cache_dir=cache)
            self.assertEqual(res["narrated"], 1)
            second = vg.narrate_journey(jdir, src_mp4, jdir / "events.json", "mock", "mock-v1", cache)
            self.assertEqual(second["cacheHits"], 2)
            self.assertEqual(second["synthesized"], 0)

            updated = json.loads(manifest_path.read_text(encoding="utf-8"))
            j = updated["journeys"][0]
            self.assertEqual(j["video"], "basicSceneEditing/journey.mp4")
            self.assertEqual(j["narratedVideo"], "basicSceneEditing/journey-narrated.mp4")
            self.assertEqual(j["narratedCaptions"], "basicSceneEditing/journey-narrated.vtt")

            # Verify gallery picks up narratedVideo metadata, embedded cues, and shifted narrated chapter timestamps.
            gdata = vg.build_gallery_data(cap)
            gj = gdata["journeys"][0]
            self.assertEqual(gj["narratedVideo"], "basicSceneEditing/journey-narrated.mp4")
            self.assertEqual(len(gj["cues"]), 1)
            self.assertEqual(gj["cues"][0]["text"], "Add a rectangle.")
            self.assertEqual(len(gj["narratedCues"]), 2)
            self.assertIn("Add a rectangle to the scene", gj["narratedCues"][0]["text"])
            self.assertGreater(gj["narratedCues"][1]["start"], 1.5)
            self.assertAlmostEqual(gj["steps"][0]["narratedVideoTimeSeconds"], 0.0, places=2)

    def test_walkthrough_chapter_filtering_and_in_video_inference(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            jdir = cap / "basicSceneEditing"
            Image.new("RGB", (1600, 1000), (240, 240, 240)).save(jdir / "00-wide.png")
            Image.new("RGB", (900, 720), (240, 240, 240)).save(jdir / "01-narrow.png")
            (jdir / "00-wide.json").write_text(
                json.dumps({"logicalWidth": 1600, "logicalHeight": 1000, "findings": [], "widgets": []}),
                encoding="utf-8",
            )
            (jdir / "01-narrow.json").write_text(
                json.dumps({"logicalWidth": 900, "logicalHeight": 720, "findings": [], "widgets": []}),
                encoding="utf-8",
            )
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["journeys"][0]["tier"] = "walkthrough"
            manifest["journeys"][0]["steps"] = [
                {
                    "index": 0, "name": "new part sketch at 1600x1000", "slug": "wide",
                    "image": "basicSceneEditing/00-wide.png", "meta": "basicSceneEditing/00-wide.json",
                    "width": 1600, "height": 1000, "findings": 0, "videoTimeSeconds": 1.0,
                },
                {
                    "index": 1, "name": "new part sketch at 900x720", "slug": "narrow",
                    "image": "basicSceneEditing/01-narrow.png", "meta": "basicSceneEditing/01-narrow.json",
                    "width": 900, "height": 720, "findings": 0, "videoTimeSeconds": 3.0,
                },
                {
                    "index": 2, "name": "explicitly excluded", "slug": "excl",
                    "image": "basicSceneEditing/00-wide.png", "meta": "basicSceneEditing/00-wide.json",
                    "width": 1600, "height": 1000, "findings": 0, "videoTimeSeconds": 4.0, "inVideo": False,
                },
            ]
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            gdata = vg.build_gallery_data(cap)
            flags = [s["inVideo"] for s in gdata["journeys"][0]["steps"]]
            self.assertEqual(flags, [True, False, False])

    def test_range_http_server_supports_video_seeking(self):
        import threading
        import urllib.error
        import urllib.request

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            payload = bytes(range(64))
            (root / "clip.mp4").write_bytes(payload)
            server = vg.make_gallery_server(root, host="127.0.0.1", port=0)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                base = f"http://127.0.0.1:{port}/clip.mp4"
                head_req = urllib.request.Request(base, method="HEAD")
                with urllib.request.urlopen(head_req) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(resp.headers.get("Accept-Ranges"), "bytes")
                    self.assertEqual(resp.headers.get("Content-Length"), "64")

                r1 = urllib.request.Request(base, headers={"Range": "bytes=10-19"})
                with urllib.request.urlopen(r1) as resp:
                    self.assertEqual(resp.status, 206)
                    self.assertEqual(resp.headers.get("Content-Range"), "bytes 10-19/64")
                    self.assertEqual(resp.read(), payload[10:20])

                r2 = urllib.request.Request(base, headers={"Range": "bytes=50-"})
                with urllib.request.urlopen(r2) as resp:
                    self.assertEqual(resp.status, 206)
                    self.assertEqual(resp.headers.get("Content-Range"), "bytes 50-63/64")
                    self.assertEqual(resp.read(), payload[50:])

                r_bad = urllib.request.Request(base, headers={"Range": "bytes=200-300"})
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(r_bad)
                self.assertEqual(ctx.exception.code, 416)
            finally:
                server.shutdown()
                server.server_close()

    def test_narrate_hold_aware_after_vs_before_phases(self):
        import subprocess
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cap = base / "cap"
            cache = base / "tts-cache"
            write_capture(cap, (28, 32, 40), theme="dark")
            jdir = cap / "basicSceneEditing"
            src_mp4 = jdir / "journey.mp4"
            subprocess.run(
                [
                    "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                    "-f", "lavfi", "-i", "color=c=#202838:s=160x100:r=15:d=8.0",
                    "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                    str(src_mp4),
                ],
                check=True,
            )
            # Cue 1 ("after", hold=1.0s, gap=5.0s) must pad its 1.0s hold even though full gap is 5.0s.
            # Cue 2 ("before", gap=3.0s) uses the full 3.0s window across its actions before padding.
            events = [
                {"startSeconds": 0.0, "endSeconds": 5.0, "kind": "step", "phase": "after", "holdSeconds": 1.0,
                 "text": "Extrude the sketch twelve millimeters to create a solid rectangular block."},
                {"startSeconds": 5.0, "endSeconds": 8.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Save the file cleanly."},
            ]
            (jdir / "events.json").write_text(json.dumps(events), encoding="utf-8")
            stats = vg.narrate_journey(jdir, src_mp4, jdir / "events.json", "mock", "mock-v1", cache)
            self.assertFalse(stats["skipped"])
            # Cue 1's mock TTS duration is ~3.5s, so with holdSeconds=1.0 it MUST freeze-pad > 2.0s.
            self.assertGreater(stats["padAdded"], 2.0)
            self.assertEqual(len(stats["padPoints"]), 1)
            self.assertAlmostEqual(stats["padPoints"][0][0], 0.05, places=2)

    def test_audit_capture_dir_flags_terse_cues_long_bursts_and_clean_walkthroughs(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            jdir = cap / "basicSceneEditing"
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["journeys"][0]["video"] = "basicSceneEditing/journey.mp4"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            # Bad cues: boilerplate "Launch", terse cue, and a 25s un-narrated burst.
            bad_events = [
                {"startSeconds": 0.0, "endSeconds": 2.0, "kind": "step", "phase": "after", "holdSeconds": 1.8, "text": "Launch"},
                {"startSeconds": 2.0, "endSeconds": 27.0, "kind": "step", "phase": "before", "holdSeconds": 0.0, "text": "Edit part"},
            ]
            (jdir / "events.json").write_text(json.dumps(bad_events), encoding="utf-8")
            bad = vg.audit_capture_dir(cap)
            warns = bad["basicSceneEditing"]
            self.assertTrue(any("Launch" in w for w in warns), warns)
            self.assertTrue(any("terse" in w for w in warns), warns)
            self.assertTrue(any("long un-narrated burst" in w for w in warns), warns)

            # Clean pre-action narration cues produce zero warnings.
            good_events = [
                {"startSeconds": 0.4, "endSeconds": 6.5, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Add a rectangle to the scene and inspect its transform properties."},
                {"startSeconds": 6.5, "endSeconds": 12.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Rename the object to Table and verify Undo and Redo shortcuts."},
            ]
            (jdir / "events.json").write_text(json.dumps(good_events), encoding="utf-8")
            good = vg.audit_capture_dir(cap)
            self.assertEqual(good["basicSceneEditing"], [])

    def test_merge_capture_dir_preserves_existing_journeys_and_updates_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            dst = base / "dst"
            src = base / "src"
            write_capture(dst, (240, 240, 240), theme="light")
            # Add a second journey to dst that should be preserved untouched.
            dst_m = json.loads((dst / "manifest.json").read_text(encoding="utf-8"))
            other_j = dict(dst_m["journeys"][0], name="startDiscovery", durationMs=100)
            dst_m["journeys"].append(other_j)
            (dst / "manifest.json").write_text(json.dumps(dst_m), encoding="utf-8")

            # src updates only basicSceneEditing with new durationMs=999.
            write_capture(src, (10, 20, 30), theme="light")
            src_m = json.loads((src / "manifest.json").read_text(encoding="utf-8"))
            src_m["journeys"][0]["durationMs"] = 999
            (src / "manifest.json").write_text(json.dumps(src_m), encoding="utf-8")

            merged_names = vg.merge_capture_dir(src, dst)
            self.assertEqual(merged_names, ["basicSceneEditing"])
            after = json.loads((dst / "manifest.json").read_text(encoding="utf-8"))
            by_name = {j["name"]: j for j in after["journeys"]}
            self.assertEqual(set(by_name.keys()), {"basicSceneEditing", "startDiscovery"})
            self.assertEqual(by_name["basicSceneEditing"]["durationMs"], 999)
            self.assertEqual(by_name["startDiscovery"]["durationMs"], 100)

    def test_responsive_audit_drawer_markup_and_in_video_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            jdir = cap / "basicSceneEditing"
            Image.new("RGB", (90, 72), (220, 220, 220)).save(jdir / "01-narrow.png")
            meta1 = json.loads((jdir / "00-launch.json").read_text(encoding="utf-8"))
            meta1.update({"step": "launch at 900x720", "index": 1, "logicalWidth": 90, "logicalHeight": 72})
            (jdir / "01-narrow.json").write_text(json.dumps(meta1), encoding="utf-8")
            manifest_path = cap / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["journeys"][0]["steps"][0]["inVideo"] = True
            manifest["journeys"][0]["steps"].append({
                "index": 1,
                "name": "launch at 900x720",
                "slug": "narrow",
                "image": "basicSceneEditing/01-narrow.png",
                "meta": "basicSceneEditing/01-narrow.json",
                "width": 90,
                "height": 72,
                "findings": 0,
                "videoTimeSeconds": 0.0,
                "inVideo": False,
            })
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            data = vg.build_gallery_data(cap)
            steps = data["journeys"][0]["steps"]
            self.assertTrue(steps[0]["inVideo"])
            self.assertFalse(steps[1]["inVideo"])
            html = vg.write_gallery(cap).read_text(encoding="utf-8")
            self.assertIn("Responsive audit snapshots", html)
            self.assertIn("responsive-drawer", html)

    def _make_video_capture(self, root: Path, color: str, theme: str, duration: float,
                            events: list, steps: list = None):
        import subprocess
        write_capture(root, (240, 240, 240) if theme == "light" else (24, 26, 31), theme=theme)
        jdir = root / "basicSceneEditing"
        src_mp4 = jdir / "journey.mp4"
        subprocess.run(
            [
                "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i", f"color=c={color}:s=160x100:r=15:d={duration:.2f}",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                str(src_mp4),
            ],
            check=True,
        )
        (jdir / "events.json").write_text(json.dumps(events), encoding="utf-8")
        manifest_path = root / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["journeys"][0]["video"] = "basicSceneEditing/journey.mp4"
        if steps is not None:
            manifest["journeys"][0]["steps"] = steps
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        return jdir, manifest_path

    def test_narrate_capture_dirs_reuses_plan_for_matching_light_and_dark(self):
        from unittest import mock
        from visual_gallery import narrate as narrate_mod

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            light = base / "light"
            dark = base / "dark"
            cache = base / "tts-cache"
            events = [
                {"startSeconds": 0.0, "endSeconds": 1.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Open the scene and add a basic block."},
                {"startSeconds": 1.0, "endSeconds": 2.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Inspect the transform and save cleanly."},
            ]
            steps = [
                {
                    "index": 0, "name": "launch", "slug": "launch",
                    "image": "basicSceneEditing/00-launch.png", "meta": "basicSceneEditing/00-launch.json",
                    "width": 160, "height": 100, "findings": 0, "videoTimeSeconds": 0.0,
                },
                {
                    "index": 1, "name": "save", "slug": "save",
                    "image": "basicSceneEditing/00-launch.png", "meta": "basicSceneEditing/00-launch.json",
                    "width": 160, "height": 100, "findings": 0, "videoTimeSeconds": 1.0,
                },
            ]
            # Slight sub-tolerance drift on Dark timestamps (0.02s <= 0.05s) and duration (0.04s <= 0.10s).
            dark_events = [
                {**events[0], "startSeconds": 0.02},
                {**events[1], "startSeconds": 1.02},
            ]
            light_jdir, light_manifest = self._make_video_capture(light, "#e8edf2", "light", 2.0, events, steps)
            dark_jdir, dark_manifest = self._make_video_capture(dark, "#1c2028", "dark", 2.04, dark_events, steps)

            with mock.patch.object(
                narrate_mod, "synthesize_tts_clip", wraps=narrate_mod.synthesize_tts_clip
            ) as spy_synth, mock.patch.object(
                narrate_mod, "_build_master_narration_wav", wraps=narrate_mod._build_master_narration_wav
            ) as spy_mix:
                res = vg.narrate_capture_dirs(
                    light, dark_dir=dark, engine="mock", voice="mock-v1", cache_dir=cache, jobs=2
                )

            self.assertEqual(res["narrated"], 2)
            self.assertEqual(res["plansBuilt"], 1)
            self.assertEqual(res["reusedPlans"], 1)
            self.assertEqual(spy_synth.call_count, 2)  # 2 cues synthesized once (not 4!)
            self.assertEqual(spy_mix.call_count, 1)    # master WAV mixed once (not 2!)

            light_mp4 = light_jdir / "journey-narrated.mp4"
            dark_mp4 = dark_jdir / "journey-narrated.mp4"
            light_vtt = light_jdir / "journey-narrated.vtt"
            dark_vtt = dark_jdir / "journey-narrated.vtt"
            self.assertTrue(light_mp4.is_file() and dark_mp4.is_file())
            self.assertEqual(light_vtt.read_text(encoding="utf-8"), dark_vtt.read_text(encoding="utf-8"))

            lm = json.loads(light_manifest.read_text(encoding="utf-8"))["journeys"][0]
            dm = json.loads(dark_manifest.read_text(encoding="utf-8"))["journeys"][0]
            self.assertEqual(lm["narratedVideo"], "basicSceneEditing/journey-narrated.mp4")
            self.assertEqual(dm["narratedVideo"], "basicSceneEditing/journey-narrated.mp4")
            self.assertEqual(
                [s["narratedVideoTimeSeconds"] for s in lm["steps"]],
                [s["narratedVideoTimeSeconds"] for s in dm["steps"]],
            )
            self.assertGreater(lm["steps"][1]["narratedVideoTimeSeconds"], 1.0)

    def test_narrate_capture_dirs_falls_back_when_dark_diverges(self):
        from unittest import mock
        from visual_gallery import narrate as narrate_mod

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            light_t = base / "light-text"
            dark_t = base / "dark-text"
            light_d = base / "light-dur"
            dark_d = base / "dark-dur"
            cache = base / "tts-cache"

            base_events = [
                {"startSeconds": 0.0, "endSeconds": 1.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Preview waiting, light"},
            ]
            dark_text_events = [
                {"startSeconds": 0.0, "endSeconds": 1.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Preview waiting, dark"},
            ]
            self._make_video_capture(light_t, "#e8edf2", "light", 2.0, base_events)
            self._make_video_capture(dark_t, "#1c2028", "dark", 2.0, dark_text_events)

            with mock.patch.object(
                narrate_mod, "_build_master_narration_wav", wraps=narrate_mod._build_master_narration_wav
            ) as spy_mix:
                res_text = vg.narrate_capture_dirs(
                    light_t, dark_dir=dark_t, engine="mock", voice="mock-v1", cache_dir=cache, jobs=2
                )
            self.assertEqual(res_text["plansBuilt"], 2)
            self.assertEqual(res_text["reusedPlans"], 0)
            self.assertEqual(spy_mix.call_count, 2)
            self.assertIn("Preview waiting, light", (light_t / "basicSceneEditing/journey-narrated.vtt").read_text())
            self.assertIn("Preview waiting, dark", (dark_t / "basicSceneEditing/journey-narrated.vtt").read_text())

            # Same text, but Dark duration diverges beyond 0.10s tolerance.
            self._make_video_capture(light_d, "#e8edf2", "light", 2.0, base_events)
            self._make_video_capture(dark_d, "#1c2028", "dark", 2.5, base_events)
            with mock.patch.object(
                narrate_mod, "_build_master_narration_wav", wraps=narrate_mod._build_master_narration_wav
            ) as spy_mix_dur:
                res_dur = vg.narrate_capture_dirs(
                    light_d, dark_dir=dark_d, engine="mock", voice="mock-v1", cache_dir=cache, jobs=2
                )
            self.assertEqual(res_dur["plansBuilt"], 2)
            self.assertEqual(res_dur["reusedPlans"], 0)
            self.assertEqual(spy_mix_dur.call_count, 2)

    def _make_export_fixture(self, base: Path):
        light = base / "light"
        dark = base / "dark"
        events = [{"startSeconds": 0.0, "endSeconds": 1.0, "kind": "step", "text": "Launch scene."}]
        self._make_video_capture(light, "#e8edf2", "light", 1.5, events)
        self._make_video_capture(dark, "#1c2028", "dark", 1.5, events)
        docs_dir = base / "docs"
        (docs_dir / "manual").mkdir(parents=True, exist_ok=True)
        (docs_dir / "manual/workspace.md").write_text(
            '<img src="/screens/manual-launch.webp">\n'
            '<img src="/screens/manual-launch-dark.webp">\n'
            '<video poster="/clips/launch-demo.webp">\n'
            '<source src="/clips/launch-demo.webm" type="video/webm">\n'
            '<source src="/clips/launch-demo.mp4" type="video/mp4">\n'
            '</video>\n'
            '<video poster="/clips/launch-demo-dark.webp">\n'
            '<source src="/clips/launch-demo-dark.webm" type="video/webm">\n'
            '<source src="/clips/launch-demo-dark.mp4" type="video/mp4">\n'
            '</video>\n',
            encoding="utf-8",
        )
        manifest_path = docs_dir / "shots.json"
        spec = {
            "version": 1,
            "items": [
                {
                    "id": "manual/launch",
                    "kind": "shot",
                    "journey": "basicSceneEditing",
                    "step": "launch",
                    "crop": "viewport",
                    "output": "docs/site/public/screens/manual-launch.webp",
                },
                {
                    "id": "clips/launch-demo",
                    "kind": "clip",
                    "journey": "basicSceneEditing",
                    "startStep": "launch",
                    "posterStep": "launch",
                    "dark": True,
                    "output": "docs/site/public/clips/launch-demo.mp4",
                    "webm": "docs/site/public/clips/launch-demo.webm",
                    "poster": "docs/site/public/clips/launch-demo.webp",
                },
            ],
        }
        manifest_path.write_text(json.dumps(spec, indent=2), encoding="utf-8")
        return light, dark, docs_dir, manifest_path, spec

    def test_export_docs_output_root_only_kind_and_write_manifest(self):
        import argparse
        import hashlib

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            light, dark, _docs_dir, manifest_path, _spec = self._make_export_fixture(base)
            stage = base / "stage"
            media_manifest_path = stage / "media-manifest.json"

            # Export only shots into staging dir.
            rc_shot = vg.cmd_export_docs(argparse.Namespace(
                manifest=manifest_path,
                capture_dir=light,
                dark_dir=dark,
                output_root=stage,
                only_kind="shot",
                check=False,
                write_manifest=media_manifest_path,
            ))
            self.assertEqual(rc_shot, 0)
            light_shot = stage / "docs/site/public/screens/manual-launch.webp"
            dark_shot = stage / "docs/site/public/screens/manual-launch-dark.webp"
            self.assertTrue(light_shot.is_file())
            self.assertTrue(dark_shot.is_file())
            self.assertFalse((stage / "docs/site/public/clips/launch-demo.mp4").exists())

            shot_meta = json.loads(media_manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(shot_meta["version"], 1)
            self.assertEqual(shot_meta["onlyKind"], "shot")
            self.assertEqual([a["path"] for a in shot_meta["assets"]], [
                "docs/site/public/screens/manual-launch-dark.webp",
                "docs/site/public/screens/manual-launch.webp",
            ])
            for asset in shot_meta["assets"]:
                fp = stage / asset["path"]
                raw = fp.read_bytes()
                self.assertEqual(asset["bytes"], len(raw))
                self.assertEqual(asset["sha256"], hashlib.sha256(raw).hexdigest())
                self.assertEqual(asset["kind"], "shot")
            self.assertEqual(
                {a["path"]: a["theme"] for a in shot_meta["assets"]},
                {
                    "docs/site/public/screens/manual-launch.webp": "light",
                    "docs/site/public/screens/manual-launch-dark.webp": "dark",
                },
            )

            # Export only clips into a separate staging dir (mp4 + webm + poster, light + dark).
            clip_stage = base / "clip-stage"
            clip_manifest_path = clip_stage / "media-manifest.json"
            rc_clip = vg.cmd_export_docs(argparse.Namespace(
                manifest=manifest_path,
                capture_dir=light,
                dark_dir=dark,
                output_root=clip_stage,
                only_kind="clip",
                check=False,
                write_manifest=clip_manifest_path,
            ))
            self.assertEqual(rc_clip, 0)
            self.assertFalse((clip_stage / "docs/site/public/screens/manual-launch.webp").exists())
            clip_meta = json.loads(clip_manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(clip_meta["onlyKind"], "clip")
            expected_clip_paths = sorted([
                "docs/site/public/clips/launch-demo.mp4",
                "docs/site/public/clips/launch-demo.webm",
                "docs/site/public/clips/launch-demo.webp",
                "docs/site/public/clips/launch-demo-dark.mp4",
                "docs/site/public/clips/launch-demo-dark.webm",
                "docs/site/public/clips/launch-demo-dark.webp",
            ])
            self.assertEqual([a["path"] for a in clip_meta["assets"]], expected_clip_paths)
            self.assertTrue(all(a["kind"] == "clip" for a in clip_meta["assets"]))
            self.assertTrue(all(a["bytes"] > 0 and len(a["sha256"]) == 64 for a in clip_meta["assets"]))

    def test_check_docs_manifest_passing_and_failure_modes(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            light, dark, docs_dir, manifest_path, spec = self._make_export_fixture(base)
            stage = base / "stage"

            # Create all expected non-empty outputs.
            for rel in (
                "docs/site/public/screens/manual-launch.webp",
                "docs/site/public/screens/manual-launch-dark.webp",
                "docs/site/public/clips/launch-demo.mp4",
                "docs/site/public/clips/launch-demo.webm",
                "docs/site/public/clips/launch-demo.webp",
                "docs/site/public/clips/launch-demo-dark.mp4",
                "docs/site/public/clips/launch-demo-dark.webm",
                "docs/site/public/clips/launch-demo-dark.webp",
            ):
                p = stage / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"ok")

            # Clean pass with captures + dark dir + markdown check.
            ok = vg.check_docs_manifest(
                manifest_path, capture_dir=light, dark_dir=dark, output_root=stage, docs_dir=docs_dir
            )
            self.assertEqual(ok["errors"], [])
            self.assertEqual(ok["checkedItems"], 2)
            self.assertEqual(ok["checkedFiles"], 8)
            self.assertEqual(ok["checkedMarkdownRefs"], 8)

            # only_kind='shot' passes without checking clips.
            (stage / "docs/site/public/clips/launch-demo.mp4").unlink()
            shot_only = vg.check_docs_manifest(
                manifest_path, capture_dir=light, dark_dir=dark, output_root=stage,
                only_kind="shot", docs_dir=docs_dir,
            )
            self.assertEqual(shot_only["errors"], [])
            self.assertEqual(shot_only["checkedItems"], 1)
            self.assertEqual(shot_only["checkedFiles"], 2)

            # Missing output file caught under 'all'.
            missing_out = vg.check_docs_manifest(
                manifest_path, capture_dir=light, dark_dir=dark, output_root=stage, docs_dir=docs_dir
            )
            self.assertTrue(any("missing output file" in e and "launch-demo.mp4" in e for e in missing_out["errors"]),
                            missing_out["errors"])

            # Empty output file caught.
            (stage / "docs/site/public/clips/launch-demo.mp4").write_bytes(b"")
            empty_out = vg.check_docs_manifest(
                manifest_path, capture_dir=light, dark_dir=dark, output_root=stage, docs_dir=docs_dir
            )
            self.assertTrue(any("empty output file" in e and "launch-demo.mp4" in e for e in empty_out["errors"]),
                            empty_out["errors"])
            (stage / "docs/site/public/clips/launch-demo.mp4").write_bytes(b"ok")

            # Missing step and invalid crop caught.
            bad_spec = json.loads(json.dumps(spec))
            bad_spec["items"][0]["step"] = "does-not-exist"
            bad_spec["items"][1]["posterStep"] = "missing-poster"
            bad_manifest = docs_dir / "shots-bad.json"
            bad_manifest.write_text(json.dumps(bad_spec), encoding="utf-8")
            bad_step_res = vg.check_docs_manifest(
                bad_manifest, capture_dir=light, dark_dir=dark, output_root=stage, docs_dir=docs_dir
            )
            self.assertTrue(any("does-not-exist" in e for e in bad_step_res["errors"]), bad_step_res["errors"])
            self.assertTrue(any("missing-poster" in e for e in bad_step_res["errors"]), bad_step_res["errors"])

            bad_crop_spec = json.loads(json.dumps(spec))
            bad_crop_spec["items"][0]["crop"] = {"rect": [500, 500, 100, 100]}
            bad_crop_manifest = docs_dir / "shots-bad-crop.json"
            bad_crop_manifest.write_text(json.dumps(bad_crop_spec), encoding="utf-8")
            bad_crop_res = vg.check_docs_manifest(
                bad_crop_manifest, capture_dir=light, dark_dir=dark, output_root=stage, docs_dir=docs_dir
            )
            self.assertTrue(any("crop" in e for e in bad_crop_res["errors"]), bad_crop_res["errors"])

            # Orphan markdown references caught for both /screens/manual-* and /clips/*.
            (docs_dir / "manual/workspace.md").write_text(
                (docs_dir / "manual/workspace.md").read_text(encoding="utf-8")
                + '\n<img src="/screens/manual-orphan.webp">\n'
                + '<source src="/clips/orphan-clip.mp4" type="video/mp4">\n',
                encoding="utf-8",
            )
            orphan_res = vg.check_docs_manifest(
                manifest_path, capture_dir=light, dark_dir=dark, output_root=stage, docs_dir=docs_dir
            )
            self.assertTrue(any("manual-orphan.webp" in e for e in orphan_res["errors"]), orphan_res["errors"])
            self.assertTrue(any("orphan-clip.mp4" in e for e in orphan_res["errors"]), orphan_res["errors"])

    def test_haxeon_bin_env_override_and_find_hl(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            sdk_bin = Path(tmp) / "sdk/bin"
            sdk_bin.mkdir(parents=True)
            fake_hx = sdk_bin / "haxeon"
            fake_hl = sdk_bin / "hl"
            fake_hx.write_text("#!/bin/sh\n", encoding="utf-8")
            fake_hl.write_text("#!/bin/sh\n", encoding="utf-8")
            fake_hx.chmod(0o755)
            fake_hl.chmod(0o755)

            with mock.patch.dict(os.environ, {"HAXEON_BIN": str(fake_hx)}):
                self.assertEqual(vg.get_haxeon_bin(), fake_hx.resolve())
                self.assertEqual(vg.find_hl_binary(), fake_hl.resolve())
                self.assertTrue(vg.should_run_per_journey(None, video=True, journeys=["a", "b"]))
                self.assertTrue(vg.should_run_per_journey(None, video=True, journeys=[]))
                self.assertFalse(vg.should_run_per_journey(None, video=True, journeys=["a"]))
                self.assertFalse(vg.should_run_per_journey(None, video=False, journeys=["a", "b"]))
                self.assertTrue(vg.should_run_per_journey(True, video=False, journeys=["a"]))
                self.assertFalse(vg.should_run_per_journey(False, video=True, journeys=["a", "b"]))

            # Without a sibling `hl`, find_hl_binary checks fallback or returns None.
            fake_hl.unlink()
            self.assertIsNone(vg.find_hl_binary(fake_hx))

    def test_per_journey_orchestration_builds_once_and_merges(self):
        import argparse
        from unittest import mock
        from visual_gallery import runner as runner_mod

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            out_dir = base / "out"
            plan = {
                "command": "/fake/bin/hl",
                "arguments": ["/fake/build/main.hl"],
                "cwd": str(base),
                "environment": {"LD_LIBRARY_PATH": "/fake/native"},
            }
            seen_cmds = []

            def fake_run_rss(cmd, cwd, env):
                seen_cmds.append((cmd, cwd, env.get("LD_LIBRARY_PATH")))
                # Extract --video=TMPDIR and journey name from argv.
                video_arg = next(a for a in cmd if a.startswith("--video="))
                jdir_root = Path(video_arg.split("=", 1)[1])
                jname = cmd[-1]
                write_capture(jdir_root, (100, 120, 140), theme="light")
                src_jdir = jdir_root / "basicSceneEditing"
                dst_jdir = jdir_root / jname
                if dst_jdir != src_jdir:
                    src_jdir.rename(dst_jdir)
                m = json.loads((jdir_root / "manifest.json").read_text(encoding="utf-8"))
                m["journeys"][0]["name"] = jname
                m["journeys"][0]["flagship"] = (jname == "basicSceneEditing")
                m["journeys"][0]["steps"][0]["image"] = f"{jname}/00-launch.png"
                m["journeys"][0]["steps"][0]["meta"] = f"{jname}/00-launch.json"
                (jdir_root / "manifest.json").write_text(json.dumps(m), encoding="utf-8")
                return 0, 512.0 if jname == "basicSceneEditing" else 640.0

            with mock.patch.object(runner_mod, "prepare_launch_plan", return_value=plan) as mock_plan, \
                 mock.patch.object(runner_mod, "list_journeys", return_value=["basicSceneEditing", "firstPart"]) as mock_list, \
                 mock.patch.object(runner_mod, "_run_with_peak_rss", side_effect=fake_run_rss):
                args = argparse.Namespace(
                    out=out_dir,
                    video=True,
                    dark=False,
                    both_themes=False,
                    scale=1.0,
                    fps=30,
                    pace=1.0,
                    strict=True,
                    only=None,
                    merge=False,
                    per_journey=True,
                    narrate=False,
                    tts_engine="none",
                    tts_voice=None,
                    tts_cache=base / "tts-cache",
                    jobs=1,
                    burn_captions=False,
                    baseline=None,
                    export_docs=None,
                )
                rc = vg.cmd_run(args)

            self.assertEqual(rc, 0)
            self.assertEqual(mock_plan.call_count, 1)
            self.assertEqual(mock_list.call_count, 1)
            self.assertEqual(len(seen_cmds), 2)
            self.assertEqual(seen_cmds[0][0][:2], ["/fake/bin/hl", "/fake/build/main.hl"])
            self.assertEqual(seen_cmds[0][2], "/fake/native")
            self.assertIn("--strict", seen_cmds[0][0])

            merged = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(
                [j["name"] for j in merged["journeys"]],
                ["basicSceneEditing", "firstPart"],
            )
            self.assertEqual(
                {j["name"]: j["flagship"] for j in merged["journeys"]},
                {"basicSceneEditing": True, "firstPart": False},
            )

    def test_flagships_resolution_in_audit_and_narrate(self):
        import argparse
        from unittest import mock
        from visual_gallery import cli as cli_mod

        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap"
            write_capture(cap, (240, 240, 240), theme="light")
            manifest_path = cap / "manifest.json"
            good_events = [
                {"startSeconds": 0.0, "endSeconds": 6.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Open the editor workspace and inspect the new empty scene."},
            ]
            bad_events = [
                {"startSeconds": 0.0, "endSeconds": 2.0, "kind": "step", "phase": "after", "holdSeconds": 1.0,
                 "text": "Launch"},
            ]
            for jname, ev in [("basicSceneEditing", good_events), ("customFlagship", good_events), ("otherWalkthrough", bad_events)]:
                jdir = cap / jname
                jdir.mkdir(parents=True, exist_ok=True)
                (jdir / "events.json").write_text(json.dumps(ev), encoding="utf-8")

            # 1) When manifest.json omits `flagship`, fallback uses FLAGSHIP_JOURNEYS (basicSceneEditing only).
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            base_j = manifest["journeys"][0]
            manifest["journeys"] = [
                {**base_j, "name": "basicSceneEditing", "video": "basicSceneEditing/journey.mp4"},
                {**base_j, "name": "customFlagship", "video": "customFlagship/journey.mp4"},
                {**base_j, "name": "otherWalkthrough", "video": "otherWalkthrough/journey.mp4"},
            ]
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            from visual_gallery import config as config_mod
            self.assertEqual(vg.resolve_flagship_journeys(manifest), set(config_mod.FLAGSHIP_JOURNEYS))
            fallback_audit = vg.audit_capture_dir(cap, flagships=True)
            self.assertEqual(list(fallback_audit.keys()), ["basicSceneEditing"])
            self.assertEqual(fallback_audit["basicSceneEditing"], [])

            # 2) When manifest.json provides `flagship`, manifest is the single source of truth.
            manifest["journeys"][0]["flagship"] = False
            manifest["journeys"][1]["flagship"] = True
            manifest["journeys"][2]["flagship"] = False
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(vg.resolve_flagship_journeys(manifest), {"customFlagship"})
            manifest_audit = vg.audit_capture_dir(cap, flagships=True)
            self.assertEqual(list(manifest_audit.keys()), ["customFlagship"])
            self.assertEqual(manifest_audit["customFlagship"], [])

            # 3) cmd_narrate --flagships forwards resolved flagship set to narrate_capture_dirs.
            with mock.patch.object(cli_mod, "narrate_capture_dirs") as mock_narrate, \
                 mock.patch.object(cli_mod, "_maybe_reexec_tts_venv"):
                cli_mod.cmd_narrate(argparse.Namespace(
                    capture_dir=cap,
                    dark_dir=None,
                    tts_engine="mock",
                    tts_voice=None,
                    cache_dir=Path(tmp) / "cache",
                    jobs=1,
                    only=None,
                    flagships=True,
                    no_gallery=True,
                ))
            mock_narrate.assert_called_once()
            self.assertEqual(mock_narrate.call_args.kwargs["only"], {"customFlagship"})

    def test_shift_input_events_across_freeze_pads(self):
        inputs = [
            {"startSeconds": 0.5, "endSeconds": 1.65, "kind": "key", "keys": ["Ctrl", "Z"], "text": "", "label": "Ctrl+Z"},
            {"startSeconds": 2.0, "endSeconds": 3.2, "kind": "type", "keys": [], "text": "Table", "label": "Table"},
            {"startSeconds": 5.0, "endSeconds": 6.15, "kind": "key", "keys": ["Ctrl", "Shift", "Z"], "text": "", "label": "Ctrl+Shift+Z"},
        ]
        # Pad of +2.5s at t=1.2s (splits first event), and +1.0s at t=4.0s (shifts third event).
        shifted = vg.shift_input_events(inputs, [(1.2, 2.5), (4.0, 1.0)])
        self.assertEqual(len(shifted), 3)
        self.assertAlmostEqual(shifted[0]["startSeconds"], 0.5, places=3)
        self.assertAlmostEqual(shifted[0]["endSeconds"], 4.15, places=3)
        self.assertEqual(shifted[0]["keys"], ["Ctrl", "Z"])
        self.assertAlmostEqual(shifted[1]["startSeconds"], 4.5, places=3)
        self.assertAlmostEqual(shifted[1]["endSeconds"], 5.7, places=3)
        self.assertEqual(shifted[1]["text"], "Table")
        self.assertAlmostEqual(shifted[2]["startSeconds"], 8.5, places=3)
        self.assertAlmostEqual(shifted[2]["endSeconds"], 9.65, places=3)

    def test_narrate_emits_captions_json_inputs_narrated_and_audio_only_multilang(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cap = base / "cap"
            cache = base / "tts-cache"
            events = [
                {"startSeconds": 0.0, "endSeconds": 1.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Rename the object to Table and confirm."},
                {"startSeconds": 1.0, "endSeconds": 2.0, "kind": "step", "phase": "before", "holdSeconds": 0.0,
                 "text": "Undo and redo using keyboard shortcuts."},
            ]
            jdir, manifest_path = self._make_video_capture(cap, "#1e2430", "dark", 2.0, events)
            inputs = [
                {"startSeconds": 0.4, "endSeconds": 1.55, "kind": "type", "keys": [], "text": "Table", "label": "Table"},
                {"startSeconds": 1.6, "endSeconds": 1.95, "kind": "key", "keys": ["Ctrl", "Z"], "text": "", "label": "Ctrl+Z"},
            ]
            (jdir / "inputs.json").write_text(json.dumps(inputs), encoding="utf-8")
            m = json.loads(manifest_path.read_text(encoding="utf-8"))
            m["journeys"][0]["inputs"] = "basicSceneEditing/inputs.json"
            manifest_path.write_text(json.dumps(m), encoding="utf-8")

            res = vg.narrate_capture_dir(cap, engine="mock", voice="mock-v1", cache_dir=cache, lang="en")
            self.assertEqual(res["narrated"], 1)
            self.assertTrue((jdir / "captions.en.json").is_file())
            self.assertTrue((jdir / "inputs-narrated.json").is_file())

            en_caps = json.loads((jdir / "captions.en.json").read_text(encoding="utf-8"))
            self.assertEqual(en_caps["lang"], "en")
            self.assertEqual(en_caps["label"], "English")
            self.assertEqual(len(en_caps["cues"]), 2)

            shifted_inputs = json.loads((jdir / "inputs-narrated.json").read_text(encoding="utf-8"))
            self.assertEqual(len(shifted_inputs), 2)
            self.assertGreater(shifted_inputs[1]["startSeconds"], inputs[1]["startSeconds"])

            # Add Portuguese audio-only track without re-encoding MP4.
            res_pt = vg.narrate_capture_dir(
                cap, engine="mock", voice="mock-v1", cache_dir=cache, lang="pt", audio_only=True
            )
            self.assertEqual(res_pt["narrated"], 1)
            self.assertTrue((jdir / "captions.pt.json").is_file())
            self.assertTrue((jdir / "audio.pt.m4a").is_file())

            updated = json.loads(manifest_path.read_text(encoding="utf-8"))
            uj = updated["journeys"][0]
            self.assertEqual(uj["narratedInputs"], "basicSceneEditing/inputs-narrated.json")
            self.assertEqual(uj["captionTracks"]["en"], "basicSceneEditing/captions.en.json")
            self.assertEqual(uj["captionTracks"]["pt"], "basicSceneEditing/captions.pt.json")
            self.assertEqual(uj["audioTracks"]["pt"], "basicSceneEditing/audio.pt.m4a")

            # Verify gallery embeds both languages, audio link, and inputs.
            gdata = vg.build_gallery_data(cap)
            gj = gdata["journeys"][0]
            self.assertEqual(list(gj["captionTracks"].keys()), ["en", "pt"])
            self.assertEqual(gj["captionTracks"]["pt"]["label"], "Português")
            self.assertEqual(gj["captionTracks"]["pt"]["audio"], "basicSceneEditing/audio.pt.m4a")
            self.assertEqual(len(gj["inputs"]), 2)
            self.assertEqual(len(gj["narratedInputs"]), 2)

            html_text = vg.write_gallery(cap).read_text(encoding="utf-8")
            self.assertIn("video-stage", html_text)
            self.assertIn("overlay-keys", html_text)
            self.assertIn("overlay-subtitles", html_text)
            self.assertIn("requestVideoFrameCallback", html_text)
            self.assertIn("requestFullscreen", html_text)
            self.assertIn("lang-select", html_text)

    def test_export_burned_video_renders_keycaps_and_subtitle_card(self):
        import subprocess
        from PIL import ImageChops

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cap = base / "cap"
            write_capture(cap, (30, 36, 48), theme="dark")
            jdir = cap / "basicSceneEditing"
            src_mp4 = jdir / "journey.mp4"
            w, h = 800, 500
            subprocess.run(
                [
                    "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                    "-f", "lavfi", "-i", f"color=c=#222834:s={w}x{h}:r=15:d=3.0",
                    "-f", "lavfi", "-i", "anullsrc=r=24000:cl=mono",
                    "-t", "3.0",
                    "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                    "-c:a", "aac",
                    str(src_mp4),
                ],
                check=True,
            )
            (jdir / "captions.en.json").write_text(
                json.dumps({
                    "lang": "en",
                    "label": "English",
                    "cues": [
                        {"start": 0.0, "end": 3.0, "text": "Use Ctrl+Shift+Z to redo the rename cleanly."}
                    ],
                }),
                encoding="utf-8",
            )
            (jdir / "inputs.json").write_text(
                json.dumps([
                    {"startSeconds": 0.5, "endSeconds": 2.5, "kind": "key",
                     "keys": ["Ctrl", "Shift", "Z"], "text": "", "label": "Ctrl+Shift+Z"}
                ]),
                encoding="utf-8",
            )
            manifest_path = cap / "manifest.json"
            m = json.loads(manifest_path.read_text(encoding="utf-8"))
            m["journeys"][0]["video"] = "basicSceneEditing/journey.mp4"
            m["journeys"][0]["inputs"] = "basicSceneEditing/inputs.json"
            m["journeys"][0]["captionTracks"] = {"en": "basicSceneEditing/captions.en.json"}
            manifest_path.write_text(json.dumps(m), encoding="utf-8")

            out_mp4 = base / "burned-en.mp4"
            stats = vg.export_burned_video(cap, "basicSceneEditing", out_mp4, lang="en", narrated=False)
            self.assertTrue(out_mp4.is_file())
            self.assertEqual(stats["size"], (w, h))
            self.assertGreaterEqual(stats["intervals"], 2)
            self.assertGreaterEqual(stats["uniqueOverlays"], 2)

            # Compare plain frame vs burned frame at t=1.5s (both keycap and subtitle card visible).
            plain_png = base / "plain.png"
            burned_png = base / "burned.png"
            for inp_vid, out_img in [(src_mp4, plain_png), (out_mp4, burned_png)]:
                subprocess.run(
                    ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                     "-ss", "1.5", "-i", str(inp_vid), "-frames:v", "1", str(out_img)],
                    check=True,
                )
            with Image.open(plain_png) as p_img, Image.open(burned_png) as b_img:
                plain_rgb = p_img.convert("RGB")
                burned_rgb = b_img.convert("RGB")
                # Subtitle zone near bottom (y: 410..480)
                sub_diff = ImageChops.difference(
                    plain_rgb.crop((120, 410, 680, 480)),
                    burned_rgb.crop((120, 410, 680, 480)),
                ).convert("L")
                sub_changed = sum(1 for v in sub_diff.getdata() if v > 10)
                self.assertGreater(sub_changed, 500, "subtitle card should visibly render")

                # Keycap zone above subtitle (y: 350..420)
                key_diff = ImageChops.difference(
                    plain_rgb.crop((200, 350, 600, 420)),
                    burned_rgb.crop((200, 350, 600, 420)),
                ).convert("L")
                key_changed = sum(1 for v in key_diff.getdata() if v > 10)
                self.assertGreater(key_changed, 300, "keycap badge should visibly render")

            # Verify audio stream preserved via ffprobe.
            probe = json.loads(subprocess.check_output(
                ["ffprobe", "-v", "error", "-show_streams", "-of", "json", str(out_mp4)],
                text=True,
            ))
            self.assertIn("audio", {s["codec_type"] for s in probe["streams"]})

    def test_r2_diff_and_sync_incremental_and_prune(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            a = root / "clip.mp4"
            b = root / "index.html"
            a.write_bytes(b"mp4-v1")
            b.write_text("<html>v1</html>", encoding="utf-8")

            self.assertEqual(vg.guess_content_type(a), "video/mp4")
            self.assertEqual(vg.guess_content_type(b), "text/html; charset=utf-8")
            self.assertEqual(vg.default_cache_control("clips/clip.mp4"), "public, max-age=86400")
            self.assertEqual(vg.default_cache_control("gallery/index.html"), "no-cache")
            self.assertEqual(vg.default_cache_control("clips/r2-manifest.json"), "no-cache")

            uploaded = []
            deleted = []
            remote_state = {}

            def fake_put(rec):
                uploaded.append(rec["key"])
                if rec["key"] == "clips/r2-manifest.json":
                    remote_state.clear()
                    remote_state.update(json.loads(rec["file"].read_text(encoding="utf-8")))

            def fake_del(key):
                deleted.append(key)

            # First sync uploads both files + manifest.
            res1 = vg.sync_to_r2(
                "demo-media", "docs-clips", "clips/r2-manifest.json",
                {"clips/clip.mp4": a, "gallery/index.html": b},
                remote_manifest_override={},
                put_fn=fake_put,
                delete_fn=fake_del,
            )
            self.assertEqual(res1["uploaded"], 2)
            self.assertEqual(res1["skipped"], 0)
            self.assertEqual(set(uploaded), {"clips/clip.mp4", "gallery/index.html", "clips/r2-manifest.json"})

            # Second sync with unchanged files skips everything and makes zero PUTs.
            uploaded.clear()
            res2 = vg.sync_to_r2(
                "demo-media", "docs-clips", "clips/r2-manifest.json",
                {"clips/clip.mp4": a, "gallery/index.html": b},
                remote_manifest_override=dict(remote_state),
                put_fn=fake_put,
                delete_fn=fake_del,
            )
            self.assertEqual(res2["uploaded"], 0)
            self.assertEqual(res2["skipped"], 2)
            self.assertEqual(uploaded, [])

            # Mutating one file + dropping the other with prune=True uploads only changed + prunes removed.
            a.write_bytes(b"mp4-v2")
            res3 = vg.sync_to_r2(
                "demo-media", "docs-clips", "clips/r2-manifest.json",
                {"clips/clip.mp4": a},
                remote_manifest_override=dict(remote_state),
                prune=True,
                put_fn=fake_put,
                delete_fn=fake_del,
            )
            self.assertEqual(res3["uploaded"], 1)
            self.assertEqual(res3["deleted"], 1)
            self.assertEqual(deleted, ["gallery/index.html"])
            self.assertEqual(uploaded, ["clips/clip.mp4", "clips/r2-manifest.json"])

            # Dry run never invokes put/delete.
            uploaded.clear()
            deleted.clear()
            res4 = vg.sync_to_r2(
                "demo-media", "docs-clips", "clips/r2-manifest.json",
                {"clips/clip.mp4": a},
                remote_manifest_override={},
                dry_run=True,
                put_fn=fake_put,
                delete_fn=fake_del,
            )
            self.assertTrue(res4["dryRun"])
            self.assertEqual(uploaded, [])
            self.assertEqual(deleted, [])

    def test_stage_gallery_slim_and_webp_covers(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            light = base / "usability-visual"
            dark = base / "usability-visual-dark"
            staging = base / "stage"
            write_capture(light, (240, 240, 240), theme="light")
            write_capture(dark, (20, 22, 28), theme="dark")

            # Add a second step so covers vs all can be distinguished.
            for root, color in [(light, (240, 240, 240)), (dark, (20, 22, 28))]:
                jdir = root / "basicSceneEditing"
                Image.new("RGB", (160, 100), color).save(jdir / "01-second.png")
                (jdir / "01-second.json").write_text((jdir / "00-launch.json").read_text(encoding="utf-8"), encoding="utf-8")
                m = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
                m["journeys"][0]["steps"].append({
                    "index": 1,
                    "name": "second",
                    "slug": "second",
                    "image": "basicSceneEditing/01-second.png",
                    "meta": "basicSceneEditing/01-second.json",
                    "width": 160,
                    "height": 100,
                    "findings": 0,
                    "videoTimeSeconds": 1.5,
                })
                (root / "manifest.json").write_text(json.dumps(m), encoding="utf-8")

            keys = vg.stage_gallery(staging, light, dark_dir=dark, gallery_steps="covers", use_webp=True)
            self.assertIn("gallery/index.html", keys)
            self.assertIn("gallery/usability-visual/index.html", keys)
            self.assertIn("gallery/usability-visual/basicSceneEditing/00-launch.webp", keys)
            self.assertIn("gallery/usability-visual-dark/basicSceneEditing/00-launch.webp", keys)
            # Non-cover step omitted in covers mode and widgets stripped from slim HTML.
            self.assertNotIn("gallery/usability-visual/basicSceneEditing/01-second.webp", keys)
            html_text = keys["gallery/usability-visual/index.html"].read_text(encoding="utf-8")
            self.assertNotIn("Scene perspective GPU view", html_text)
            self.assertIn("00-launch.webp", html_text)


if __name__ == "__main__":
    unittest.main()
