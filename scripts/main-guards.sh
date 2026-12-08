#!/usr/bin/env bash
# Reports whether CI workflows are red on main, from the latest of their runs there that finished, and exits 1 when one is:
# by default the compiler guards (.github/workflows/compiler-guards.yml: the performance guard and the edit replay), else each
# workflow file named as an argument, such as nativekit-packages.yml. A red workflow stops guarding: the next regression lands
# behind the ones already there, and a run that fails for a known reason looks like every other. The push hook calls it for a
# push that changes what a workflow tests, so whoever pushes next sees the failure.
#
# Without gh, without its login or without the network it prints why and exits 0: the check is a notice, CI stays the gate.
set -u
if ! command -v gh >/dev/null 2>&1; then
	echo "main-guards: gh is not installed, so whether CI is red on main is not checked" >&2
	exit 0
fi
[ $# -gt 0 ] || set -- compiler-guards.yml
status=0
for workflow in "$@"; do
	# The newest runs first; the list's own --status filter can leave out a run that just finished, so the status is read here.
	run=$(timeout 20 gh run list --workflow "$workflow" --branch main --limit 10 \
		--json databaseId,status,conclusion,headSha,url,workflowName \
		--jq '[.[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure"))][0]
			| "\(.databaseId) \(.conclusion) \(.headSha[0:9]) \(.url) \(.workflowName)"' \
		2>/dev/null) || run=""
	if [ -z "$run" ] || [ "$run" = "null" ]; then
		echo "main-guards: could not read CI's $workflow runs on main (gh login or network), so they are not checked" >&2
		continue
	fi
	read -r id conclusion sha url name <<<"$run"
	if [ "$conclusion" = success ]; then
		echo "PASS: CI's $name is green on main ($sha)"
		continue
	fi
	status=1
	jobs=$(timeout 20 gh run view "$id" --json jobs --jq '[.jobs[] | select(.conclusion == "failure") | .name] | join(", ")' \
		2>/dev/null) || jobs=""
	echo "main-guards: CI's $name is red on main at $sha${jobs:+ ($jobs)}: $url" >&2
	# The failing steps' own verdicts: a metric beyond its tolerance, a failed case, or what stopped a part.
	timeout 60 gh run view "$id" --log-failed 2>/dev/null | cut -f3- | sed 's/^[0-9T:.-]*Z //' \
		| grep -E 'REGRESSION|FAILED|FAIL:| failed' | grep -v 'not failed' | head -n 12 | sed 's/^/  /' >&2
done
if [ "$status" != 0 ]; then
	echo "main-guards: fix it or find its owner before adding to it. A push that fixes it, or one the failure cannot concern, goes" \
		"with SKIP_MAIN_GUARDS=1" >&2
fi
exit "$status"
