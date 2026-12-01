#!/usr/bin/env bash
# Captures showcase pages in the light and dark themes as PNGs, for a visual pass over the whole catalog or a before and
# after comparison of a change. Each page runs on a private virtual X server (Xvfb), so nothing opens on the desktop.
#
# Usage: tools/capture-pages.sh OUT_DIR [PAGE...]
#   With no pages, every page in the catalog (examples/ui_showcase/ExplorerCatalog.hx) is captured.
#   Writes OUT_DIR/<page>-<theme>.png, and the run's output beside it as <page>-<theme>.log.
#   CAPTURE_DISPLAY picks the X display number (default 91); CAPTURE_SETTLE the seconds a page gets to render (default 4).
# Needs Xvfb, xdotool and ImageMagick's import.
set -uo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out=${1:?usage: capture-pages.sh OUT_DIR [PAGE...]}
shift
pages=("$@")
if [[ ${#pages[@]} -eq 0 ]]; then
	mapfile -t pages < <(grep -o 'new ExplorerPage("[^"]*"' "$module_dir/examples/ui_showcase/ExplorerCatalog.hx" | cut -d'"' -f2)
fi
for tool in Xvfb xdotool import; do
	command -v "$tool" >/dev/null || { echo "capture-pages: $tool is required" >&2; exit 1; }
done
display=":${CAPTURE_DISPLAY:-91}"
settle=${CAPTURE_SETTLE:-4}
mkdir -p "$out"

# Build once up front, so no page's wait for its window includes a build.
"$module_dir/tools/showcase.sh" --build-only >"$out/build.log" 2>&1 || { echo "capture-pages: build failed, see $out/build.log" >&2; exit 1; }

Xvfb "$display" -screen 0 1400x1000x24 >/dev/null 2>&1 &
xvfb=$!
trap 'kill "$xvfb" 2>/dev/null' EXIT
sleep 2
export DISPLAY=$display

missing=0
for theme in light dark; do
	for page in "${pages[@]}"; do
		pattern="nativekit_ui_showcase\.hl --page=$page --theme=$theme\$"
		"$module_dir/tools/showcase.sh" "--page=$page" "--theme=$theme" >"$out/$page-$theme.log" 2>&1 &
		launcher=$!
		window=
		for _ in $(seq 1 60); do
			pid=$(pgrep -f "$pattern" | head -1)
			[[ -n $pid ]] && window=$(xdotool search --pid "$pid" --onlyvisible 2>/dev/null | head -1)
			[[ -n $window ]] && break
			sleep 1
		done
		sleep "$settle"
		if [[ -n $window ]]; then
			import -window "$window" "$out/$page-$theme.png"
		else
			echo "capture-pages: no window for $page ($theme), see $out/$page-$theme.log" >&2
			missing=$((missing + 1))
		fi
		pkill -TERM -f "$pattern"
		wait "$launcher" 2>/dev/null
	done
done
echo "capture-pages: $(find "$out" -maxdepth 1 -name '*.png' | wc -l) images in $out"
[[ $missing -eq 0 ]]
