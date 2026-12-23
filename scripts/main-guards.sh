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
	# The newest runs first, enough of them to reach a finished one behind a busy queue; the list's own --status filter can
	# leave out a run that just finished, so the status is read here.
	if ! runs=$(timeout 20 gh run list --workflow "$workflow" --branch main --limit 50 \
		--json databaseId,status,conclusion,headSha,url,workflowName \
		--jq '.[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure"))
			| "\(.databaseId) \(.conclusion) \(.headSha[0:9]) \(.url) \(.workflowName)"' \
		2>/dev/null); then
		echo "main-guards: could not read CI's $workflow runs on main (gh login or network), so they are not checked" >&2
		continue
	fi
	verdict=""
	while read -r id conclusion sha url name; do
		[ -n "$id" ] || continue
		jobs=""
		# A run also ends as failed when a job never got a machine, which says nothing about the commit: only a job that failed
		# makes it red, else the run before it answers. Jobs that cannot be read leave the run's own conclusion standing.
		if [ "$conclusion" = failure ] && jobs=$(timeout 20 gh run view "$id" --json jobs --jq \
			'[.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out") | .name] | join(", ")' \
			2>/dev/null </dev/null) && [ -z "$jobs" ]; then
			continue
		fi
		verdict=$conclusion
		break
	done <<<"$runs"
	if [ -z "$verdict" ]; then
		echo "main-guards: none of CI's newest $workflow runs on main ran to its end, so they are not checked" >&2
		continue
	fi
	if [ "$verdict" = success ]; then
		echo "PASS: CI's $name is green on main ($sha)"
		continue
	fi
	status=1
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
