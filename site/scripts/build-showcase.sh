#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
nativekit="$root/vendor/nativekit"
app="$root/packages/ui/examples/ui_showcase_web"
# Into the git-ignored public/, before the site build, which copies it to dist/ and shows the start button for it.
destination="$root/site/public/ui/showcase"

# haxeon build finds the vendored emsdk, which builds the showcase's native host.
if [[ ! -f "$nativekit/.tools/emsdk/emsdk_env.sh" ]]; then
    "$nativekit/tools/setup-web.sh"
fi
"$root/scripts/haxeon" build --project "$app" --target wasm32 --build-mode=release

rm -rf "$destination"
mkdir -p "$(dirname "$destination")"
cp -R "$app/build/web/wasm32" "$destination"
