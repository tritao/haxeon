#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cli="$repo_dir/scripts/haxeon"
project_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-formatter.XXXXXX")
trap 'rm -rf -- "$project_dir"' EXIT

# The project's haxeon.toml sets the style: two spaces and 40 columns here, so the wrapping below is visible.
printf 'version = 1\n\n[format]\nindent = "spaces"\nindentWidth = 2\nlineWidth = 40\n' > "$project_dir/haxeon.toml"
cd "$project_dir"

source='function main():Int { var value=compute(firstArgument,secondArgument,thirdArgument); return value; }'
formatted=$(printf '%s\n' "$source" | "$cli" fmt --stdin)
# An over-long argument list is filled: wrapped as late as it fits, one continuation level in.
[[ "$formatted" == *$'compute(firstArgument,\n'* ]]
[[ "$formatted" == *$'    secondArgument, thirdArgument);'* ]]

printf '%s\n' "$formatted" | "$cli" fmt --stdin --check

set +e
printf '%s\n' "$source" | "$cli" fmt --stdin --check >/dev/null
check_status=$?
set -e
if [[ $check_status -ne 1 ]]; then
	echo "expected fmt --check to reject unformatted stdin, got $check_status" >&2
	exit 1
fi

# A constructor's first assignment starts a statement. An initializer follows a type name.
constructor=$(printf '%s\n' 'class A { function new() { x = 1; y = 2; } }' | "$cli" fmt --stdin)
[[ "$constructor" == *$'function new() {\n    x = 1;\n    y = 2;'* ]]
# So does the first assignment of a function whose return type is a type name.
returning=$(printf '%s\n' 'class A { function with<T>(v:T):A { x = 1; return this; } }' | "$cli" fmt --stdin)
[[ "$returning" == *$'function with<T>(v:T):A {\n    x = 1;\n    return this;'* ]]
initializer=$(printf '%s\n' 'function f() { return new A(1) { x = 1 }; }' | "$cli" fmt --stdin)
[[ "$initializer" == *'new A(1) {x = 1};'* ]]

source_path="$project_dir/Main.hx"
printf '%s\n' "$source" > "$source_path"
set +e
"$cli" fmt --check "$source_path" >/dev/null
file_check_status=$?
set -e
if [[ $file_check_status -ne 1 ]]; then
	echo "expected fmt --check to reject an unformatted file, got $file_check_status" >&2
	exit 1
fi
"$cli" fmt "$source_path"
"$cli" fmt --check "$source_path"

struct_path="$project_dir/Struct.hx"
printf 'struct Vec2 { public var x:Int; }\n' > "$struct_path"
"$cli" fmt "$struct_path"
grep -q '^struct Vec2 {' "$struct_path"
"$cli" fmt --check "$struct_path"

# A property path keeps its backslash: formatting once dropped it, which turned the path into a different name.
path_source=$(printf 'function main():Int { return Diff.bit(\\Style.width) | Diff.bit( \\Style.mode ); }')
path_formatted=$(printf '%s\n' "$path_source" | "$cli" fmt --stdin)
[[ "$path_formatted" == *'Diff.bit(\Style.width)'* && "$path_formatted" == *'Diff.bit(\Style.mode)'* ]]

# A directory stands for the .hx files under it; reading one as a file used to crash HashLink.
tree_dir="$project_dir/tree"
mkdir -p "$tree_dir/nested"
printf '%s\n' "$source" > "$tree_dir/nested/Deep.hx"
printf 'not haxe\n' > "$tree_dir/notes.txt"
set +e
"$cli" fmt --check "$tree_dir" >/dev/null
directory_check_status=$?
set -e
if [[ $directory_check_status -ne 1 ]]; then
	echo "expected fmt --check to reject an unformatted file under a directory, got $directory_check_status" >&2
	exit 1
fi
"$cli" fmt "$tree_dir"
"$cli" fmt --check "$tree_dir"
"$cli" lint "$tree_dir" >/dev/null
set +e
"$cli" lint --manifest "$tree_dir" "$source_path" >/dev/null 2>&1
manifest_status=$?
set -e
if [[ $manifest_status -ne 1 ]]; then
	echo "expected lint to refuse a directory as a manifest, got $manifest_status" >&2
	exit 1
fi

# A nested haxeon.toml without a "format" section (a package's tests) takes the enclosing project's setting.
mkdir -p "$project_dir/tests"
printf 'version = 1\n' > "$project_dir/tests/haxeon.toml"
printf '%s\n' "$source" > "$project_dir/tests/Nested.hx"
"$cli" fmt "$project_dir/tests/Nested.hx"
cmp -s "$project_dir/tests/Nested.hx" "$source_path"

# With no setting above a file, the standard style applies: tabs and 120 columns.
plain_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-formatter-plain.XXXXXX")
trap 'rm -rf -- "$project_dir" "$plain_dir"' EXIT
printf 'class Plain {\nfunction f():Int {\nreturn 1;\n}\n}\n' > "$plain_dir/Plain.hx"
"$cli" fmt "$plain_dir/Plain.hx"
grep -q $'^\t\treturn 1;$' "$plain_dir/Plain.hx"

# In a workspace, a file no manifest with a "format" section encloses takes the workspace file's; a manifest's section is nearer
# and wins, and a manifest without one leaves the workspace's in force.
workspace_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-formatter-workspace.XXXXXX")
trap 'rm -rf -- "$project_dir" "$plain_dir" "$workspace_dir"' EXIT
mkdir -p "$workspace_dir/tools/scripts" "$workspace_dir/kit/src" "$workspace_dir/styled/src"
printf '{"version": 1, "projects": [{"path": "kit/haxeon.toml"}], "format": {"indent": "spaces", "indentWidth": 2}}\n' \
	> "$workspace_dir/demo.workspace.json"
printf 'version = 1\n' > "$workspace_dir/kit/haxeon.toml"
printf 'version = 1\n\n[format]\nindent = "spaces"\nindentWidth = 3\n' > "$workspace_dir/styled/haxeon.toml"
for file in tools/scripts/Loose.hx kit/src/Kit.hx styled/src/Styled.hx; do
	printf 'class Plain {\nfunction f():Int {\nreturn 1;\n}\n}\n' > "$workspace_dir/$file"
done
"$cli" fmt "$workspace_dir/tools/scripts/Loose.hx" "$workspace_dir/kit/src/Kit.hx" "$workspace_dir/styled/src/Styled.hx"
grep -q '^    return 1;$' "$workspace_dir/tools/scripts/Loose.hx"
grep -q '^    return 1;$' "$workspace_dir/kit/src/Kit.hx"
grep -q '^      return 1;$' "$workspace_dir/styled/src/Styled.hx"
(cd "$workspace_dir/tools" && printf 'class Plain {\nfunction f():Int {\nreturn 1;\n}\n}\n' | "$cli" fmt --stdin) \
	| grep -q '^    return 1;$'
# Two workspace files of one directory that disagree are an error, not a choice by listing order.
printf '{"version": 1, "projects": [{"path": "kit/haxeon.toml"}], "format": {"indent": "tabs"}}\n' \
	> "$workspace_dir/other.workspace.json"
if "$cli" fmt --check "$workspace_dir/tools/scripts/Loose.hx" >/dev/null 2>"$workspace_dir/error.txt" \
	|| ! grep -q 'differs' "$workspace_dir/error.txt"; then
	echo "expected two workspace files with different format settings to be an error" >&2
	exit 1
fi

# A *.workspace.toml file is preferred over legacy *.workspace.json files in the same directory.
printf 'version = 1\n\n[format]\nindent = "spaces"\nindentWidth = 4\n\n[[projects]]\npath = "kit/haxeon.toml"\n' \
	> "$workspace_dir/demo.workspace.toml"
printf 'class Plain {\nfunction f():Int {\nreturn 1;\n}\n}\n' > "$workspace_dir/tools/scripts/TomlLoose.hx"
"$cli" fmt "$workspace_dir/tools/scripts/TomlLoose.hx"
grep -q '^        return 1;$' "$workspace_dir/tools/scripts/TomlLoose.hx"
# Two *.workspace.toml files in the same directory that disagree are an error.
printf 'version = 1\n\n[format]\nindent = "tabs"\n\n[[projects]]\npath = "kit/haxeon.toml"\n' \
	> "$workspace_dir/other.workspace.toml"
if "$cli" fmt --check "$workspace_dir/tools/scripts/TomlLoose.hx" >/dev/null 2>"$workspace_dir/error-toml.txt" \
	|| ! grep -q 'differs' "$workspace_dir/error-toml.txt"; then
	echo "expected two *.workspace.toml files with different format settings to be an error" >&2
	exit 1
fi

# A malformed setting is an error naming the manifest, never ignored, and the old flags are gone.
printf 'version = 1\n\n[format]\nindent = "wide"\n' > "$plain_dir/haxeon.toml"
if "$cli" fmt --check "$plain_dir/Plain.hx" >/dev/null 2>"$plain_dir/error.txt" || ! grep -q 'format.indent' "$plain_dir/error.txt"; then
	echo "expected a malformed format setting to fail with its key" >&2
	exit 1
fi
if "$cli" fmt --line-width 40 "$source_path" >/dev/null 2>&1; then
	echo "expected --line-width to be refused: the project setting decides" >&2
	exit 1
fi

echo "PASS: built-in formatter CLI stdin, check, file, directory, struct and project-setting modes"
