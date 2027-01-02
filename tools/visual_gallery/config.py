"""Shared paths, configurable journey taxonomy, and JSON helpers for visual-gallery."""

import json
import os
from pathlib import Path
import re

_HAXEON_REPO_ROOT = Path(__file__).resolve().parents[2]


def _resolve_path(value, base: Path) -> Path:
    p = Path(value).expanduser()
    return p if p.is_absolute() else (base / p)


def _slugify(text: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", (text or "").strip().lower()).strip("-")
    return slug or "visual-gallery"


# Public module-level configuration attributes. Always access these via `config.<ATTR>`
# (never `from .config import <ATTR>`) so `configure()` updates take effect everywhere.
ROOT: Path = _HAXEON_REPO_ROOT
APP_NAME: str = "Haxeon"
APP_SLUG: str = "haxeon"
HAXEON: Path = _HAXEON_REPO_ROOT / "scripts/haxeon"
USABILITY_PROJECT: Path = _HAXEON_REPO_ROOT / "app/tests/usability/haxeon.toml"
DEFAULT_OUT: Path = _HAXEON_REPO_ROOT / "app/build/usability-visual"
DEFAULT_TTS_CACHE: Path = _HAXEON_REPO_ROOT / "app/build/tts-cache"
DEFAULT_DOCS_MANIFEST: Path = _HAXEON_REPO_ROOT / "docs/shots.json"
TTS_VENV: Path = Path.home() / ".local/share/haxeon/tts-venv/bin/python"
TTS_MODEL_DIRS: list = [
    Path.home() / ".local/share/haxeon/tts-models",
    _HAXEON_REPO_ROOT / "app/build/tts-models",
    Path.cwd(),
]
NARRATION_BREATH_SECONDS: float = 0.45

FLAGSHIP_JOURNEYS: frozenset = frozenset()
QA_JOURNEYS: frozenset = frozenset()
FIRST_STEP_COVERS: frozenset = frozenset()
DOMAIN_ORDER: list = []
SUBCATEGORY_ORDER: dict = {}
JOURNEY_CATALOG: dict = {}
JOURNEY_ORDER: dict = {}
DOMAIN_RULES: list = []
DEFAULT_DOMAIN: str = "General"
JOURNEY_ACRONYMS: tuple = ()

DEFAULT_R2_BUCKET: str = ""
DEFAULT_R2_PUBLIC_URL: str = ""


def get_haxeon_bin() -> Path:
    """Returns the configured `haxeon` executable, honoring `HAXEON_BIN`, `<ROOT>/haxeon/scripts/haxeon`,
    and this package's own `<haxeon>/scripts/haxeon`."""
    env_bin = os.environ.get("HAXEON_BIN", "").strip()
    if env_bin:
        return Path(env_bin).expanduser().resolve()
    submodule_bin = ROOT / "haxeon/scripts/haxeon"
    if submodule_bin.is_file():
        return submodule_bin
    return _HAXEON_REPO_ROOT / "scripts/haxeon"


def find_hl_binary(haxeon_bin: Path = None):
    """Resolves a sibling `hl` VM next to `haxeon_bin` (or under `haxeon/out/sdk/bin/hl`), or returns None."""
    hx = haxeon_bin if haxeon_bin is not None else get_haxeon_bin()
    candidates = [
        hx.parent / "hl",
        ROOT / "haxeon/out/sdk/bin/hl",
        _HAXEON_REPO_ROOT / "out/sdk/bin/hl",
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand.resolve()
    return None


def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def configure(root: Path = None, config_path: Path = None) -> dict:
    """Configures module-level paths, taxonomy, and R2 defaults from an optional `visual-gallery.json` file.

    Returns the loaded JSON dictionary (or `{}` if no config file was given).
    """
    global ROOT, APP_NAME, APP_SLUG, HAXEON
    global USABILITY_PROJECT, DEFAULT_OUT, DEFAULT_TTS_CACHE, DEFAULT_DOCS_MANIFEST
    global TTS_VENV, TTS_MODEL_DIRS, NARRATION_BREATH_SECONDS
    global FLAGSHIP_JOURNEYS, QA_JOURNEYS, FIRST_STEP_COVERS
    global DOMAIN_ORDER, SUBCATEGORY_ORDER, JOURNEY_CATALOG, JOURNEY_ORDER
    global DOMAIN_RULES, DEFAULT_DOMAIN, JOURNEY_ACRONYMS
    global DEFAULT_R2_BUCKET, DEFAULT_R2_PUBLIC_URL

    cfg = {}
    if config_path is not None:
        cfg_file = Path(config_path).expanduser().resolve()
        cfg = load_json(cfg_file)
        if not isinstance(cfg, dict):
            raise ValueError(f"Config file {cfg_file} must contain a JSON object")

    if root is not None:
        ROOT = Path(root).expanduser().resolve()
    elif cfg.get("root"):
        base = Path(config_path).expanduser().resolve().parent if config_path is not None else ROOT
        ROOT = _resolve_path(cfg["root"], base).resolve()

    APP_NAME = str(cfg.get("appName", "Haxeon"))
    APP_SLUG = str(cfg.get("appSlug") or _slugify(APP_NAME))
    USABILITY_PROJECT = _resolve_path(cfg.get("project", "app/tests/usability/haxeon.toml"), ROOT)
    DEFAULT_OUT = _resolve_path(cfg.get("outDir", "app/build/usability-visual"), ROOT)
    DEFAULT_TTS_CACHE = _resolve_path(cfg.get("ttsCacheDir", "app/build/tts-cache"), ROOT)
    DEFAULT_DOCS_MANIFEST = _resolve_path(cfg.get("docsManifest", "docs/shots.json"), ROOT)

    if cfg.get("ttsVenv"):
        TTS_VENV = Path(str(cfg["ttsVenv"])).expanduser()
    else:
        TTS_VENV = Path.home() / f".local/share/{APP_SLUG}/tts-venv/bin/python"

    if cfg.get("ttsModelDirs") is not None:
        TTS_MODEL_DIRS = [_resolve_path(d, ROOT) for d in cfg["ttsModelDirs"]]
    else:
        TTS_MODEL_DIRS = [
            Path.home() / f".local/share/{APP_SLUG}/tts-models",
            ROOT / "app/build/tts-models",
            Path.cwd(),
        ]

    NARRATION_BREATH_SECONDS = float(cfg.get("narrationBreathSeconds", 0.45))

    DOMAIN_ORDER = [str(d) for d in cfg.get("domainOrder", [])]
    SUBCATEGORY_ORDER = {
        str(k): [str(s) for s in v]
        for k, v in (cfg.get("subcategoryOrder") or {}).items()
    }
    raw_catalog = cfg.get("journeyCatalog") or {}
    JOURNEY_CATALOG = {
        str(name): (str(entry[0]), str(entry[1]), str(entry[2]))
        for name, entry in raw_catalog.items()
    }
    JOURNEY_ORDER = {name: idx for idx, name in enumerate(JOURNEY_CATALOG.keys())}

    FLAGSHIP_JOURNEYS = frozenset(str(x) for x in cfg.get("flagships", []))
    QA_JOURNEYS = frozenset(str(x) for x in cfg.get("qaJourneys", []))
    FIRST_STEP_COVERS = frozenset(str(x) for x in cfg.get("firstStepCovers", []))
    DOMAIN_RULES = list(cfg.get("domainRules") or [])
    DEFAULT_DOMAIN = str(cfg.get("defaultDomain", "General"))
    JOURNEY_ACRONYMS = tuple(str(a) for a in cfg.get("acronyms", []))

    r2 = cfg.get("r2") or {}
    DEFAULT_R2_BUCKET = str(r2.get("bucket", ""))
    DEFAULT_R2_PUBLIC_URL = str(r2.get("publicUrl", ""))

    HAXEON = get_haxeon_bin()
    return cfg


def reset_defaults() -> None:
    """Restores generic built-in Haxeon defaults."""
    configure(root=_HAXEON_REPO_ROOT, config_path=None)


def resolve_flagship_journeys(manifest: dict) -> set:
    """Returns flagship journey names from `manifest.json` (`flagship: true`), falling back to
    `FLAGSHIP_JOURNEYS` for pre-existing manifests that omit the `flagship` field."""
    journeys = manifest.get("journeys", [])
    if any("flagship" in j for j in journeys):
        return {j["name"] for j in journeys if j.get("flagship") is True}
    return set(FLAGSHIP_JOURNEYS)


def humanize_journey_name(journey_name: str) -> str:
    spaced = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", journey_name)
    if JOURNEY_ACRONYMS:
        pat = r"\b(" + "|".join(re.escape(a) for a in JOURNEY_ACRONYMS) + r")\b"
        spaced = re.sub(pat, lambda m: m.group(1).upper(), spaced, flags=re.IGNORECASE)
    return spaced[:1].upper() + spaced[1:] if spaced else journey_name


def classify_journey(journey_name: str):
    if journey_name in JOURNEY_CATALOG:
        return JOURNEY_CATALOG[journey_name]
    lower = journey_name.lower()
    domain = DEFAULT_DOMAIN
    for rule in DOMAIN_RULES:
        prefixes = [str(p).lower() for p in rule.get("prefixes", [])]
        contains = [str(c).lower() for c in rule.get("contains", [])]
        if any(lower.startswith(p) for p in prefixes) or any(c in lower for c in contains):
            domain = str(rule["domain"])
            break
    return (domain, "General", humanize_journey_name(journey_name))


def domain_of(journey_name: str) -> str:
    return classify_journey(journey_name)[0]


HAXEON = get_haxeon_bin()
