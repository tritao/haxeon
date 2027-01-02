#!/usr/bin/env python3
"""Run headless GPU usability captures (screenshots + videos), build a static HTML review gallery,
narrate walkthroughs with offline Kokoro TTS, audit video pacing, serve with HTTP Range support,
and export curated visual documentation shots and clips.
"""

from pathlib import Path
import sys

_TOOLS_DIR = str(Path(__file__).resolve().parent)
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from visual_gallery.audit import audit_capture_dir, audit_journey, cmd_audit  # noqa: E402
from visual_gallery.cli import cmd_gallery, cmd_lab, cmd_narrate, main  # noqa: E402
from visual_gallery.export_video import cmd_export_video, export_burned_video  # noqa: E402
from visual_gallery.config import (  # noqa: E402
    DEFAULT_DOCS_MANIFEST,
    DEFAULT_OUT,
    DEFAULT_R2_BUCKET,
    DEFAULT_R2_PUBLIC_URL,
    DEFAULT_TTS_CACHE,
    DOMAIN_ORDER,
    FLAGSHIP_JOURNEYS,
    HAXEON,
    JOURNEY_CATALOG,
    JOURNEY_ORDER,
    NARRATION_BREATH_SECONDS,
    QA_JOURNEYS,
    ROOT,
    SUBCATEGORY_ORDER,
    USABILITY_PROJECT,
    classify_journey,
    configure,
    domain_of,
    find_hl_binary,
    get_haxeon_bin,
    humanize_journey_name,
    load_json,
    reset_defaults,
    resolve_flagship_journeys,
)
from visual_gallery.export_docs import (  # noqa: E402
    burn_captions,
    burn_capture_videos,
    check_docs_manifest,
    cmd_export_docs,
    export_one_clip,
    export_one_shot,
    find_step,
    resolve_crop,
    suffix_dark,
    write_media_manifest,
)
from visual_gallery.gallery import (  # noqa: E402
    build_gallery_data,
    compute_diff,
    write_gallery,
    write_lab_gallery,
)
from visual_gallery.narrate import (  # noqa: E402
    NarrationPlan,
    build_narration_plan,
    default_tts_voice,
    language_label,
    mux_narrated_video,
    narrate_capture_dir,
    narrate_capture_dirs,
    narrate_journey,
    parse_vtt,
    shift_input_events,
    synthesize_mock_wav,
    synthesize_tts_clip,
    tts_cache_wav,
)
from visual_gallery.publish_r2 import (  # noqa: E402
    build_object_records,
    cmd_publish_r2,
    default_cache_control,
    diff_manifests,
    guess_content_type,
    resolve_wrangler_cmd,
    serialize_r2_manifest,
    stage_docs_clips,
    stage_gallery,
    sync_to_r2,
)
from visual_gallery.runner import (  # noqa: E402
    cmd_run,
    list_journeys,
    merge_capture_dir,
    prepare_launch_plan,
    run_suite,
    run_suite_per_journey,
    should_run_per_journey,
)
from visual_gallery.server import RangeRequestHandler, cmd_serve, make_gallery_server  # noqa: E402

if __name__ == "__main__":
    sys.exit(main())
