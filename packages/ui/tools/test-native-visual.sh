#!/usr/bin/env bash
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$module_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
build_dir=${NATIVEKIT_BUILD_DIR:-"$haxeon_dir/out/packages/ui/native"}

for dependency in xvfb-run xdotool import python3; do
    command -v "$dependency" >/dev/null || { echo "Missing $dependency" >&2; exit 1; }
done
python3 -c 'import PIL' || { echo "Missing Python Pillow" >&2; exit 1; }

"$module_dir/tools/showcase.sh" --build-only >/dev/null
inspector=$(mktemp --suffix=.png)
lists=$(mktemp --suffix=.png)
inspector_unbatched=$(mktemp --suffix=.png)
lists_unbatched=$(mktemp --suffix=.png)
styled=$(mktemp --suffix=.png)
trap 'rm -f "$inspector" "$lists" "$inspector_unbatched" "$lists_unbatched" "$styled"' EXIT
export NKUI_TEST_FONT_PATH=${NKUI_TEST_FONT_PATH:-"$nativekit_dir/modules/canvas/vendor/skribidi/example/data/IBMPlexSans-Regular.ttf"}
export NKUI_COLOR_FONT_PATH=${NKUI_COLOR_FONT_PATH:-"$nativekit_dir/modules/canvas/vendor/skribidi/example/data/NotoColorEmoji-Regular.ttf"}
export NKUI_SHOWCASE_IMAGE_PATH=${NKUI_SHOWCASE_IMAGE_PATH:-"$nativekit_dir/vendor/sokol/assets/logo_s_large.png"}
export LD_LIBRARY_PATH="$build_dir:$build_dir/nativekit/modules/canvas:$build_dir/nativekit/modules/gpu:$build_dir/nativekit:$haxeon_dir/out:$("$haxeon_dir/scripts/hashlink-path.sh"):${LD_LIBRARY_PATH:-}"
export VISUAL_ARTIFACT="$build_dir/nativekit_ui_showcase.hl"
export VISUAL_HAXEON_DIR="$haxeon_dir"

# Captures the showcase window in visual case $1 into $2.
capture() {
    VISUAL_CASE=$1 VISUAL_CAPTURE=$2 xvfb-run -a bash -c '
        cd "$VISUAL_HAXEON_DIR/out"
        "$("$VISUAL_HAXEON_DIR/scripts/hashlink-path.sh")/hl" "$VISUAL_ARTIFACT" \
            --ui-visual-case="$VISUAL_CASE" --ui-visual-frames=1000 >/dev/null 2>&1 &
        app_pid=$!
        trap '\''kill "$app_pid" 2>/dev/null || true; wait "$app_pid" 2>/dev/null || true'\'' EXIT
        for attempt in {1..50}; do
            window_id=$(xdotool search --name "Haxeon UI Explorer" | head -n 1 || true)
            [[ -z "$window_id" ]] || break
            sleep 0.1
        done
        [[ -n "$window_id" ]] || { echo "Showcase window did not open" >&2; exit 1; }
        sleep 1
        import -display "$DISPLAY" -window "$window_id" "$VISUAL_CAPTURE"
    '
}

capture 34 "$inspector"
capture 6 "$lists"
capture 35 "$styled"
# Batched draws (ADR 0010, section 6) must paint exactly what one draw per mesh paints.
NKCANVAS_RENDER_BATCHING=0 capture 34 "$inspector_unbatched"
NKCANVAS_RENDER_BATCHING=0 capture 6 "$lists_unbatched"
python3 - "$inspector" "$inspector_unbatched" "$lists" "$lists_unbatched" <<'PY'
import sys
from PIL import Image, ImageChops
for batched, unbatched in ((sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4])):
    first, second = Image.open(batched).convert("RGB"), Image.open(unbatched).convert("RGB")
    if first.size != second.size:
        raise SystemExit(f"Batched and unbatched captures differ in size: {first.size} {second.size}")
    box = ImageChops.difference(first, second).getbbox()
    if box is not None:
        raise SystemExit(f"Batched draws paint differently from one draw per mesh, within {box}")
PY

python3 - "$inspector" <<'PY'
import sys
from PIL import Image

image = Image.open(sys.argv[1]).convert("RGB")
if image.size != (1280, 900):
    raise SystemExit(f"Unexpected showcase size: {image.size}")

def luminance(pixel):
    channels = [value / 255 for value in pixel]
    linear = [value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4 for value in channels]
    return sum(weight * value for weight, value in zip((0.2126, 0.7152, 0.0722), linear))

background = luminance(image.getpixel((450, 267)))
# Theme.light() uses a lightly tinted input surface; readability is checked below at 4.5:1.
if background < 0.8:
    raise SystemExit("Property input background is not a light surface")

for label, y in (("1.5", 267), ("Blue box", 309), ("#458AFF", 351), ("disabled 0.1", 423)):
    pixels = [image.getpixel((x, row)) for row in range(y - 10, y + 10) for x in range(265, 355)]
    dark = [pixel for pixel in pixels if luminance(pixel) < 0.25]
    if len(dark) < (10 if label.startswith("disabled") else 20):
        raise SystemExit(f"{label} has too few visible text pixels: {len(dark)}")
    darkest = min(map(luminance, pixels))
    contrast = (background + 0.05) / (darkest + 0.05)
    if contrast < 4.5:
        raise SystemExit(f"{label} contrast is only {contrast:.2f}:1")

print("PASS: enabled and disabled Inspector values are readable in the light theme")
PY

# The list jumped to row 415: every row it shows carries its label, though the rows sit far down their content, where
# only the scroll's translation brings them into the window.
python3 - "$lists" <<'PY'
import sys
from PIL import Image

image = Image.open(sys.argv[1]).convert("RGB")
if image.size != (1280, 900):
    raise SystemExit(f"Unexpected showcase size: {image.size}")

def bright(y):
    pixels = [image.getpixel((x, line)) for line in range(y - 8, y + 8) for x in range(250, 420)]
    return len([pixel for pixel in pixels if min(pixel) > 150])

# The page's controls above the list move it; the first of 11 labelled rows, 32 apart, is where the list starts.
first = next((y for y in range(200, image.size[1] - 10 * 32 - 8)
    if all(bright(y + row * 32) >= 20 for row in range(11))), None)
if first is None:
    raise SystemExit("No 11 consecutive list rows show their labels")
print("PASS: the rows of a list jumped far down its content show their labels")
PY

# The Styled Text page: every link underline sits under its own link's text, on whatever line the page's layout puts
# it, and the application's strikethrough crosses the old price. The probes find the decorations by color rather than
# by position, so a change to the page's layout does not move them off their target.
python3 - "$styled" <<'PY'
import sys
from PIL import Image

image = Image.open(sys.argv[1]).convert("RGB")
if image.size != (1280, 900):
    raise SystemExit(f"Unexpected showcase size: {image.size}")
width, height = image.size
pixels = image.load()

def link(pixel):
    red, green, blue = pixel
    return blue > 180 and blue - red > 120

def strike(pixel):
    red, green, blue = pixel
    return red > 180 and green < 120 and blue < 120

def ink(pixel):
    return min(pixel) > 150 or link(pixel)

# The page's column, between the sidebar and the Inspector, whose selected tab is underlined in the accent color.
column_left, column_right = width * 18 // 100, width * 82 // 100

def runs(test, minimum):
    """Horizontal runs in the page's column of at least `minimum` pixels passing `test`, as (y, left, right)."""
    found = []
    for y in range(height):
        start = None
        for x in range(column_left, column_right + 1):
            inside = x < column_right and test(pixels[x, y])
            if inside and start is None:
                start = x
            elif not inside and start is not None:
                if x - start >= minimum:
                    found.append((y, start, x))
                start = None
    return found

def count(test, left, top, right, bottom):
    return sum(1 for y in range(max(top, 0), min(bottom, height)) for x in range(left, right) if test(pixels[x, y]))

# Underlines are the long runs of link color. An underline may be several rows thick: keep the top row of each.
long_runs = runs(link, 20)
underlines = [run for run in long_runs
    if not any(other[0] == run[0] - 1 and other[1] < run[2] and run[1] < other[2] for other in long_runs)]
if len(underlines) < 2:
    raise SystemExit(f"Too few link underlines: {len(underlines)}")
for y, left, right in underlines:
    glyphs = count(link, left, y - 14, right, y - 1)
    if glyphs < (right - left) // 2:
        raise SystemExit(f"The link underline at {left},{y} has no link text above it ({glyphs} pixels)")

strikes = runs(strike, 12)
if not strikes:
    raise SystemExit("The old price is not struck through")
y, left, right = max(strikes, key=lambda run: run[2] - run[1])
above, below = count(ink, left, y - 6, right, y - 1), count(ink, left, y + 2, right, y + 7)
if above < 5 or below < 5:
    raise SystemExit(f"The strikethrough at {left},{y} does not cross its text ({above} above, {below} below)")
print("PASS: styled paragraphs decorate their own lines")
PY
