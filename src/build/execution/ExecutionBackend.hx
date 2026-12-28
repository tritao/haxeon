package build.execution;

import build.execution.ActionResult.ExecutionResult;
import compiler.core.InternalError;
import platform.ProcessRunner;

/** Replaceable execution boundary; build semantics stop at ExecutionPlan. */
interface ExecutionBackend {
	function execute(plan:ExecutionPlan):ExecutionResult;
	function name():String;
}

class ExecutionBackendFactory {
	public static function create(environment:build.BuildEnvironment, jobs:Int, ?print:(String) -> Void,
			?session:build.BuildSession, ?verbosity:compiler.driver.Verbosity,
			saveDigests:Bool = true):ExecutionBackend {
		var requested = ProcessRunner.environmentValue("HAXEON_EXECUTOR");
		if (requested == null || requested == "" || requested == "native")
			return new Executor(environment, jobs, print, session == null ? null : session.digests, verbosity,
				saveDigests);
		throw new InternalError('Unknown Haxeon executor backend "$requested"; available backends: native');
	}
}
