#!/usr/bin/env bash
# Fails when Haxe source under src/ uses a compatibility API that has been moved off: each has a std or built-in
# equivalent that does the same. A comment, or a name in a string, is a mention, not a use.
#
#   haxe.Exception                 Exception
#   haxe.Int64                     Int64 (std.Int64 for its functions)
#   haxe.io.Bytes, BytesBuffer     std.bytes.Bytes, std.bytes.BytesBuffer
#   haxe.ds.ReadOnlyArray          std.collections.ReadonlyArray
#   haxe.ds.ObjectMap              runtime.ObjectMap
#   haxe.crypto.Sha256, Base64     std.crypto.Sha256, std.encoding.Base64
#   StringBuf                      std.text.StringBuilder
#   Lambda                         Array's and Iterator's any, all, find, count and fold
#   StringTools.startsWith,        String's startsWith, endsWith, contains, replace, trim, trimStart and trimEnd
#   endsWith, contains, replace,
#   trim, ltrim and rtrim
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
retired='haxe\.(Exception|Int64|io\.Bytes|io\.BytesBuffer|ds\.ReadOnlyArray|ds\.ObjectMap|crypto\.(Sha256|Base64))\b'
retired+='|StringBuf\b|Lambda\.[a-z]|using +Lambda\b|using +StringTools\b'
retired+='|StringTools\.(startsWith|endsWith|contains|replace|trim|ltrim|rtrim)\b'
# Exempt: DigestOutput overrides haxe.io.BytesOutput, which takes haxe.io's Encoding. ProcessMemory and DemandedBodies
# still call StringTools: move them, then drop them from this list.
exempt='^src/(compiler/ir/codec/DigestOutput|compiler/driver/ProcessMemory|compiler/semantic/DemandedBodies)\.hx$'
# Prints each line of the files with its comments and string literals removed, as path:line:code. A quoted string with
# an interpolation keeps its text, which may be code.
code_of() {
	awk '
		FNR == 1 { comment = 0 }
		{
			out = ""; rest = $0
			while (rest != "") {
				if (comment) {
					end = index(rest, "*/")
					if (end == 0) rest = ""
					else { rest = substr(rest, end + 2); comment = 0 }
				} else if (match(rest, /\/\*|\/\/|"([^"\\]|\\.)*"|\047([^\047\\$]|\\.)*\047/)) {
					token = substr(rest, RSTART, RLENGTH)
					out = out substr(rest, 1, RSTART - 1)
					rest = substr(rest, RSTART + RLENGTH)
					if (token == "/*") comment = 1
					else if (token == "//") rest = ""
					else out = out "\"\""
				} else {
					out = out rest; rest = ""
				}
			}
			print FILENAME ":" FNR ":" out
		}
	' "$@"
}

cd "$root"
# Only the files that name one at all, comments included, are read line by line.
mapfile -t files < <(grep -rlE "$retired" src --include='*.hx' | grep -vE "$exempt" || true)
hits=""
if ((${#files[@]})); then
	hits=$(code_of "${files[@]}" | grep -E ":(.*[^A-Za-z0-9_.])?($retired)" || true)
fi
if [[ -n $hits ]]; then
	printf '%s\n' "$hits" >&2
	echo "FAIL: src/ uses a retired compatibility API; see tests/integration/test-no-retired-compat.sh for its replacement." >&2
	exit 1
fi
