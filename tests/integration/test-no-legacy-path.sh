#!/usr/bin/env bash
# Fails when Haxe source under src/ uses haxe.io.Path. std.fs.Path walks directories (its parent() never turns `D:/a` into
# `D:`, which names the drive's working directory and Windows cannot stat) and compiler.core.Paths takes paths apart as text.
# A quoted "haxe.io.Path" is a mention, not a use.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
if hits=$(cd "$root" && grep -rnE '(^|[^"A-Za-z0-9_.])haxe\.io\.Path\b' src --include='*.hx'); then
	printf '%s\n' "$hits" >&2
	echo "FAIL: use std.fs.Path or compiler.core.Paths instead of haxe.io.Path in src/." >&2
	exit 1
fi
