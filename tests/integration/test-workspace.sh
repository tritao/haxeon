#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
sdk=${HAXEON_SDK:-$repo_dir/out/sdk}
project_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-workspace.XXXXXX")
source_cache=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-workspace-cache.XXXXXX")
trap 'rm -rf -- "$project_dir" "$source_cache"' EXIT

mkdir -p "$project_dir/src" "$project_dir/packages/foo/src"
printf 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "foo"\n' > "$project_dir/packages/foo/haxeon.toml"
printf '%s\n' 'package foo;' '' 'class Foo {' '    public static function answer():Int' '        return 42;' '}' > "$project_dir/packages/foo/src/Foo.hx"
printf 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nworkspace = ["packages/foo"]\n\n[package]\nname = "app"\n\n[dependencies]\nfoo = { git = "file:///does/not/exist/foo.git", rev = "main" }\n' > "$project_dir/haxeon.toml"
printf '%s\n' 'package app;' '' 'import foo.Foo;' '' 'function main():Int' '    return Foo.answer();' > "$project_dir/src/Main.hx"

run_cli() {
	HAXEON_SDK="$sdk" HAXEON_SOURCE_CACHE="$source_cache" HAXEON_COMPILER_SOURCE="$repo_dir/src" haxeon_source_cli "$@"
}

run_cli install --project "$project_dir/haxeon.toml"
test -s "$project_dir/haxeon.lock"
grep -q '"workspace": "packages/foo"' "$project_dir/haxeon.lock"
test ! -d "$source_cache/git"
run_cli install --locked --project "$project_dir/haxeon.toml"
tree_output=$(run_cli tree --project "$project_dir/haxeon.toml")
[[ "$tree_output" == *"app [path:.]"* ]]
[[ "$tree_output" == *"foo [workspace:packages/foo]"* ]]
why_output=$(run_cli why foo --project "$project_dir/haxeon.toml")
[[ "$why_output" == "app -> foo" ]]
run_cli build --project "$project_dir/haxeon.toml"
test -s "$project_dir/build/host/main.hl"

echo "PASS: workspace members override external sources and share package semantics"
