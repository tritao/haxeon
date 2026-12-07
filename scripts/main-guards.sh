#!/usr/bin/env bash
# Reports whether CI's compiler guards (.github/workflows/compiler-guards.yml: the performance guard and the edit replay) are
# red on main, from the latest of their runs there that finished, and exits 1 when they are. A red guard stops guarding: the
# next regression lands behind the ones already there, and a run that fails for a known reason looks like every other.
# The push hook calls it for a push that changes the compiler or its runtime, so whoever pushes next sees the failure.
#
# Without gh, without its login or without the network it prints why and exits 0: the check is a notice, CI stays the gate.
set -u
if ! command -v gh >/dev/null 2>&1; then
	echo "main-guards: gh is not installed, so whether CI's compiler guards are red on main is not checked" >&2
	exit 0
fi
# The newest runs first; the list's own --status filter can leave out a run that just finished, so the status is read here.
run=$(timeout 20 gh run list --workflow compiler-guards.yml --branch main --limit 10 \
	--json databaseId,status,conclusion,headSha,url \
	--jq '[.[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure"))][0]
		| "\(.databaseId) \(.conclusion) \(.headSha[0:9]) \(.url)"' \
	2>/dev/null) || run=""
if [ -z "$run" ] || [ "$run" = "null" ]; then
	echo "main-guards: could not read CI's compiler-guards runs on main (gh login or network), so they are not checked" >&2
	exit 0
fi
read -r id conclusion sha url <<<"$run"
if [ "$conclusion" = success ]; then
	echo "PASS: CI's compiler guards are green on main ($sha)"
	exit 0
fi
jobs=$(timeout 20 gh run view "$id" --json jobs --jq '[.jobs[] | select(.conclusion == "failure") | .name] | join(", ")' \
	2>/dev/null) || jobs=""
echo "main-guards: CI's compiler guards are red on main at $sha${jobs:+ ($jobs)}: $url" >&2
# The failing steps' own verdicts: a metric beyond its tolerance, or what stopped a part.
timeout 60 gh run view "$id" --log-failed 2>/dev/null | cut -f3- | sed 's/^[0-9T:.-]*Z //' \
	| grep -E 'REGRESSION|FAILED|FAIL:| failed' | head -n 12 | sed 's/^/  /' >&2
echo "main-guards: fix it or find its owner before adding to it. A push that fixes it, or one the failure cannot concern, goes" \
	"with SKIP_MAIN_GUARDS=1" >&2
exit 1
