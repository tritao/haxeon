#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
sdk=${HAXEON_SDK:-$repo_dir/out/sdk}
workspace_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-shards.XXXXXX")
source_cache=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-shards-cache.XXXXXX")
trap 'rm -rf -- "$workspace_dir" "$source_cache"' EXIT

mkdir -p "$workspace_dir/suite/src"
printf 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "suite"\n' > "$workspace_dir/suite/haxeon.toml"
cat > "$workspace_dir/suite/src/Main.hx" <<'HX'
import std.test.Shards;
import std.test.Shards.TestGroup;

function main():Int {
	var groups:Array<TestGroup> = [
		{name: "alpha", run: () -> println("ran alpha"), weight: 5.0},
		{name: "beta", run: () -> println("ran beta"), weight: 1.0},
		{name: "gamma", run: () -> println("ran gamma"), weight: 3.0},
		{name: "delta", run: () -> println("ran delta"), weight: 1.0},
		{name: "epsilon", run: () -> println("ran epsilon"), weight: 2.0},
		{name: "zeta", run: () -> println("ran zeta"), weight: 1.0}
	];
	Shards.run(groups);
	return 0;
}
HX

write_workspace() {
	printf '%s\n' "{\"version\":1,\"buildDir\":\"build/workspace\",\"projects\":[{\"path\":\"suite/haxeon.toml\",\"name\":\"suite\",\"shards\":$1}]}" > "$workspace_dir/workspace.json"
}

run_cli() {
	HAXEON_SDK="$sdk" HAXEON_SOURCE_CACHE="$source_cache" HAXEON_COMPILER_SOURCE="$repo_dir/src" haxeon_source_cli "$@"
}

# A shard count that is not a whole number of at least 1 is rejected before anything runs.
for bad in 0 -2 1.5; do
	write_workspace "$bad"
	if output=$(run_cli workspace plan --workspace "$workspace_dir/workspace.json" 2>&1); then
		echo "shards $bad was accepted" >&2
		exit 1
	fi
	[[ "$output" == *'"shards" must be a whole number of at least 1'* ]]
done

# Three shards run as three actions sharing one compile, and every group runs in exactly one of them.
write_workspace 3
output=$(run_cli workspace test --workspace "$workspace_dir/workspace.json" --jobs 4 2>&1)
[[ "$output" == *"pass  suite#1of3"* && "$output" == *"pass  suite#2of3"* && "$output" == *"pass  suite#3of3"* ]]
[[ "$(grep -c 'compile-project' <<<"$output")" -le 2 ]]
logs="$workspace_dir/build/workspace/tests"
for group in alpha beta gamma delta epsilon zeta; do
	count=$(cat "$logs"/suite#*of3.log | grep -c "^ran $group$" || true)
	[[ "$count" == "1" ]] || { echo "group $group ran $count times" >&2; exit 1; }
done

# A rerun with nothing changed is served from the cache, shard by shard.
output=$(run_cli workspace test --workspace "$workspace_dir/workspace.json" --jobs 4 2>&1)
[[ "$output" == *"pass (cached)  suite#1of3"* && "$output" == *"pass (cached)  suite#3of3"* ]]

# The same workspace in *.workspace.toml works with --workspace and with default auto-discovery.
printf 'version = 1\nbuildDir = "build/workspace"\n\n[[projects]]\npath = "suite/haxeon.toml"\nname = "suite"\nshards = 3\n' \
	> "$workspace_dir/demo.workspace.toml"
output=$(run_cli workspace test --workspace "$workspace_dir/demo.workspace.toml" --jobs 4 2>&1)
[[ "$output" == *"pass (cached)  suite#1of3"* && "$output" == *"pass (cached)  suite#3of3"* ]]
output=$( (cd "$workspace_dir" && HAXEON_SDK="$sdk" HAXEON_SOURCE_CACHE="$source_cache" HAXEON_COMPILER_SOURCE="$repo_dir/src" "$repo_dir/scripts/haxeon" workspace plan) 2>&1 )
[[ "$output" == *"demo.workspace.toml: 1 projects"* ]]

echo "PASS: workspace test shards run every group once, in parallel actions"
