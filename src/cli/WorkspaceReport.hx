package cli;

import build.WorkspaceBuild.LoweredWorkspaceProject;
import build.execution.ActionResult;

/** One member's outcome in a workspace run (`WorkspaceReport.of`). */
typedef WorkspaceOutcome = {
	final name:String;

	/** `pass`, `pass (cached)` when nothing of it had to run again, `FAIL`, or `not run` when the run stopped before it ended. */
	final status:String;

	/** How long its own actions ran, its compile and its tests: not those it shares with other members, nor any wait. */
	final elapsedMs:Float;

	/** The failed action, or what kept the member from running; null for a member that passed. */
	final reason:Null<String>;
}

/** What `haxeon workspace test` and `haxeon workspace check` say of each member once the run ends. */
class WorkspaceReport {
	/** The outcome of each of `members`, in their order, by the results of the run's actions; `checkOnly` ran no tests. */
	public static function of(members:Array<LoweredWorkspaceProject>, results:Array<ActionResult>,
			requestedBy:Map<String, Array<String>>, checkOnly:Bool = false):Array<WorkspaceOutcome> {
		var byId:Map<String, ActionResult> = [for (result in results) result.id.key() => result];
		return [for (member in members) outcome(member, byId, requestedBy, checkOnly)];
	}

	static function outcome(member:LoweredWorkspaceProject, byId:Map<String, ActionResult>,
			requestedBy:Map<String, Array<String>>, checkOnly:Bool):WorkspaceOutcome {
		var tests = checkOnly ? [] : testKeys(member),
			keys = [for (id in member.actions) id.key()].concat(tests),
			failed:Null<String> = null,
			blocked:Null<String> = null,
			ran = false,
			elapsed = 0.0;
		for (key in keys) {
			var result = byId.get(key);
			if (result == null)
				continue;
			var shared = (requestedBy.get(key) ?? []).length > 1,
				compiles = StringTools.startsWith(key, "compile-project:");
			if (!shared)
				elapsed += result.elapsedMs;
			if (result.blocked) {
				if (blocked == null)
					blocked = result.message ?? "not run";
			} else if (!result.succeeded()) {
				if (failed == null)
					failed = tests.indexOf(key) >= 0 ? "tests failed: " + key.substr("test:".length)
						: compiles ? "does not compile" : key + " failed";
			} else if (!result.skipped && (checkOnly ? compiles : tests.indexOf(key) >= 0))
				ran = true;
		}
		return {
			name: member.name,
			status: failed != null ? "FAIL" : blocked != null ? "not run" : ran ? "pass" : "pass (cached)",
			elapsedMs: elapsed,
			reason: failed ?? blocked
		};
	}

	/** The keys of the member's test actions (`WorkspaceBuild.withTests`): one, or one for each shard. */
	static function testKeys(member:LoweredWorkspaceProject):Array<String>
		return member.shards > 1 ? [
			for (shard in 1...member.shards + 1)
				"test:" + member.name + "#" + shard + "of" + member.shards
		] : ["test:" + member.name];

	/** `1.4s`, or `2m 05s` from a minute up. */
	public static function duration(elapsedMs:Float):String {
		var tenths = Math.round(elapsedMs / 100);
		if (tenths < 600)
			return Std.int(tenths / 10) + "." + tenths % 10 + "s";
		var seconds = Math.round(elapsedMs / 1000), rest = seconds % 60;
		return Std.int(seconds / 60) + "m " + (rest < 10 ? "0" : "") + rest + "s";
	}

	/** The lines the command prints: each member, then how many passed, failed and did not run. */
	public static function lines(outcomes:Array<WorkspaceOutcome>):Array<String> {
		var passed = 0, failed = 0, notRun = 0, result = ["Projects:"];
		for (outcome in outcomes) {
			switch outcome.status {
				case "FAIL": failed++;
				case "not run": notRun++;
				default: passed++;
			}
			result.push('  ${outcome.status}  ${outcome.name}  ${duration(outcome.elapsedMs)}'
				+ (outcome.reason == null ? "" : '  (${outcome.reason})'));
		}
		result.push('$passed passed, $failed failed' + (notRun == 0 ? "" : ', $notRun not run'));
		return result;
	}
}
