#!/usr/bin/env bash
# HLD3, the checkout-built HashLink's debugger protocol: the handshake, and the patch-JIT mappings a live patch refreshes
# (tests/integration/hld3-harness.py drives tests/hxml/dap-hot-reload-probe.hxml under `hl --debug`).
set -euo pipefail

source "$(cd "$(dirname "$0")/../.." && pwd)/scripts/lib/env.sh"
haxeon_require_hashlink
haxeon_export_library_path
out="$haxeon_suite_out/hld3"
mkdir -p "$out"
(cd "$haxeon_root" && scripts/haxeon tests/hxml/dap-hot-reload-probe.hxml --hl "$out/dap-hot-reload-probe.hl")
cd "$out"
# The timeout only catches a hang. The probe runs the whole compiler three times under -debug and waits on nothing but the
# debugger's acknowledgements, about 2 s here; the rest is headroom for a slow runner under the suite's parallel load.
python3 "$haxeon_root/tests/integration/hld3-harness.py" dap-hot-reload-probe.hl \
	--hl "$("$haxeon_root/scripts/hashlink-path.sh")/hl" --stdlib "$haxeon_root/stdlib" \
	--value "$haxeon_root/tests/dap/Value.hx" --timeout 60
