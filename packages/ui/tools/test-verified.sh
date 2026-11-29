#!/usr/bin/env bash
# The UI suites that do not count builds, run with retention and layout verification: every frame that does work is
# built again from scratch and compared, and every retained layout solve is compared with a full one. Suites that count
# builds (the framework smoke's laziness checks) turn verification on where they mean to (docs/RETAINED_SUBTREES.md).
set -euo pipefail
module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export HAXEON_UI_VERIFY_RETENTION=1 HAXEON_UI_VERIFY_LAYOUT=1
for suite in combobox search-picker settings tree-selection showcase-builds; do
	echo "verified: $suite"
	"$module_dir/tools/test-$suite.sh"
done
echo "PASS: UI suites under retention and layout verification"
