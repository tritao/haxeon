package build.execution;

import build.BuildEnvironment;
import build.execution.ActionResult.ExecutionResult;
import build.execution.ExecutionAction.ActionKind;
import compiler.core.InternalError;
import compiler.core.TextDigest;
import compiler.driver.Verbosity;
import haxe.io.Path;
import platform.BuildOutput;
import platform.ProcessRunner;
import std.fs.Files;
import sys.FileSystem;
#if (target.threaded && !eval)
import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;
#end

/** Dependency-aware executor with a deterministic wavefront scheduler. */
class Executor implements ExecutionBackend {
	final environment:BuildEnvironment;
	final workerCount:Int;
	final print:(String) -> Void;
	final artifactCache:ArtifactCache;
	var digests = new ContentDigestCache();
	final sharedDigests:Null<ContentDigestCache>;

	/** Whether `execute` writes the digest store when it ends; a watch's edit build leaves that to the watch's idle time. */
	final saveDigests:Bool;

	/** Actions whose fingerprint another action consumes; see `fingerprintFor`. */
	var dependedOn:Map<String, Bool> = [];

	/** Every output of the plan being executed, normalized; see `ActionFingerprint.computeProduced`. */
	var planOutputs:Map<String, Bool> = [];

	/**
	 * When this execution began, in milliseconds since the epoch, for the actions that run under a shared tree's lock
	 * (`ExecutionAction.sharedLock`): a step another build ran after this moment needs no second run.
	 */
	var startedMs = "";

	/** Which lines it prints: each action from `normal` up; below, only a failure the compiler's diagnostics do not explain. */
	final verbosity:Verbosity;

	public function new(environment:BuildEnvironment, workerCount:Int = 1, ?print:(String) -> Void,
			?sharedDigests:ContentDigestCache, ?verbosity:Verbosity, saveDigests:Bool = true) {
		this.saveDigests = saveDigests;
		this.verbosity = verbosity == null ? Verbosity.Normal : verbosity;
		this.sharedDigests = sharedDigests;
		this.environment = environment;
		this.workerCount = workerCount < 1 ? 1 : workerCount;
		this.print = print == null ? BuildOutput.line : print;
		this.artifactCache = new ArtifactCache();
	}

	public function execute(plan:ExecutionPlan):ExecutionResult {
		digests = sharedDigests == null ? new ContentDigestCache() : sharedDigests;
		dependedOn = [];
		planOutputs = [];
		for (action in plan.actions) {
			for (dependency in action.dependencies)
				dependedOn.set(dependency.key(), true);
			for (output in action.outputs)
				planOutputs.set(haxe.io.Path.normalize(output), true);
		}
		startedMs = millisecondsNow();
		#if (target.threaded && !eval)
		var result = executeQueued(plan);
		#else
		var result = executeWaves(plan);
		#end
		// Kept now, not when the process ends: a watch session or the program `haxeon run` starts may run for hours.
		if (saveDigests)
			digests.save();
		return result;
	}

	/** Single-threaded targets run ready actions in barrier-separated waves. */
	function executeWaves(plan:ExecutionPlan):ExecutionResult {
		var started = Sys.time() * 1000.0;
		var pending = new Map<String, ExecutionAction>(),
			completed = new Map<String, ActionResult>(),
			fingerprints = new Map<String, String>(),
			results:Array<ActionResult> = [];
		for (action in plan.actions)
			pending.set(action.id.key(), action);

		while (pending.iterator().hasNext()) {
			stopAfterFailure(pending, completed, results);
			var propagated = true;
			while (propagated) {
				var newlyBlocked:Array<{action:ExecutionAction, failure:ActionResult}> = [];
				for (action in pending) {
					var failure = failedDependency(action, completed);
					if (failure != null)
						newlyBlocked.push({action: action, failure: failure});
				}
				newlyBlocked.sort((left, right) -> Reflect.compare(left.action.id.key(), right.action.id.key()));
				propagated = newlyBlocked.length > 0;
				for (blocked in newlyBlocked) {
					var result = new ActionResult(blocked.action.id, blocked.failure.exitCode, false, true, null,
						'Blocked by failed dependency ${blocked.failure.id}');
					completed.set(blocked.action.id.key(), result);
					results.push(result);
					pending.remove(blocked.action.id.key());
				}
			}
			var ready = [for (action in pending) if (dependenciesSucceeded(action, completed)) action];
			ready.sort((left, right) -> Reflect.compare(left.id.key(), right.id.key()));
			if (ready.length == 0 && pending.iterator().hasNext())
				throw new InternalError("Execution plan has unresolved dependencies");
			if (ready.length == 0)
				break;
			var wave = ready.slice(0, workerCount),
				waveResults = new Map<String, ActionResult>();
			for (action in wave)
				announce(action);
			var processActions:Array<{action:ExecutionAction, fingerprint:Null<String>}> = [],
				processTasks:Array<{
					command:String,
					arguments:Array<String>,
					cwd:String,
					environment:Map<String, String>
				}> = [];
			for (action in wave) {
				var dependencyFingerprints =
					[for (dependency in action.dependencies) fingerprints.get(dependency.key())];
				var fingerprint = fingerprintFor(action, dependencyFingerprints);
				if (fingerprint != null && isUpToDate(action, fingerprint, dependencyFingerprints)) {
					waveResults.set(action.id.key(), new ActionResult(action.id, 0, true, false, fingerprint));
					continue;
				}
				switch action.action {
					case Process(command, arguments, cwd, variables):
						try {
							ensureOutputDirectories(action);
							processTasks.push({
								command: command,
								arguments: arguments,
								cwd: cwd,
								environment: withBuildStart(action, variables)
							});
							processActions.push({action: action, fingerprint: fingerprint});
						} catch (error:haxe.Exception) {
							waveResults.set(action.id.key(),
								new ActionResult(action.id, 1, false, false, null, Std.string(error)));
						}
					case Compiler(_, _, _, _, _) | InProcess(_, _):
						waveResults.set(action.id.key(),
							executeAction(action, dependencyFingerprints, fingerprint, true));
				}
			}
			if (processTasks.length > 0) {
				var statuses:Array<Int>;
				try {
					statuses = ProcessRunner.runConcurrent(processTasks, workerCount, environment.buildRoot);
				} catch (error:haxe.Exception) {
					statuses = [for (_ in processTasks) 1];
					for (item in processActions)
						waveResults.set(item.action.id.key(),
							new ActionResult(item.action.id, 1, false, false, null, Std.string(error)));
				}
				for (index in 0...processActions.length) {
					var item = processActions[index];
					if (waveResults.exists(item.action.id.key()))
						continue;
					var status = statuses[index];
					try {
						if (status == 0)
							requireOutputs(item.action);
						if (status == 0)
							item.fingerprint = producedFingerprint(item.action,
								[for (dependency in item.action.dependencies) fingerprints.get(dependency.key())],
								item.fingerprint);
						if (status == 0 && isCacheable(item.action)) {
							var savedFingerprint = item.fingerprint;
							if (savedFingerprint != null)
								ActionFingerprint.save(environment.buildRoot, item.action, savedFingerprint);
							if (ArtifactCache.isShareable(item.action))
								artifactCache.publish(item.action,
									ActionFingerprint.globalKey(item.action, environment.target.toString(),
									[for (dependency in item.action.dependencies) fingerprints.get(dependency.key())],
									digests));
						}
						waveResults.set(item.action.id.key(),
							new ActionResult(item.action.id, status, false, false, item.fingerprint,
							status == 0 ? null : 'Action exited with status $status'));
					} catch (error:haxe.Exception) {
						waveResults.set(item.action.id.key(),
							new ActionResult(item.action.id, 1, false, false, null, Std.string(error)));
					}
				}
			}
			for (action in wave) {
				var result = waveResults.get(action.id.key());
				if (result == null)
					throw new InternalError('Action ${action.id} finished its wave without a result');
				completed.set(action.id.key(), result);
				results.push(result);
				pending.remove(action.id.key());
				var actionFingerprint = result.fingerprint;
				if (actionFingerprint != null)
					fingerprints.set(action.id.key(), actionFingerprint);
				finishedLine(action, result);
			}
		}
		return new ExecutionResult(results, Sys.time() * 1000.0 - started);
	}

	function announce(action:ExecutionAction):Void
		if (verbosity.atLeast(Verbosity.Normal))
			print('[${action.id}] ${action.description}');

	function finishedLine(action:ExecutionAction, result:ActionResult):Void {
		if (verbosity.atLeast(Verbosity.Normal)) {
			if (result.skipped)
				print('[${result.id}] clean (fingerprint match)');
			else if (!result.succeeded() && !result.blocked)
				print('[${result.id}] failed: ${result.message}');
		} else if (!result.succeeded() && !result.blocked && !isCompiler(action))
			print('${action.description} failed: ${result.message}');
	}

	/**
	 * Whether the actions that do not depend on a failed one still run. Off, nothing starts after a failure: what already runs
	 * finishes, and the rest is blocked.
	 */
	public var keepGoing = true;

	/** Blocks every pending action once one failed, when the execution does not go on past a failure (`keepGoing`). */
	function stopAfterFailure(pending:Map<String, ExecutionAction>, completed:Map<String, ActionResult>,
			results:Array<ActionResult>):Void {
		if (keepGoing)
			return;
		var failure:Null<ActionResult> = null;
		for (result in results)
			if (!result.succeeded() && !result.blocked) {
				failure = result;
				break;
			}
		if (failure == null)
			return;
		var keys = [for (key in pending.keys()) key];
		keys.sort(Reflect.compare);
		for (key in keys) {
			var action = pending.get(key);
			if (action == null)
				continue;
			var result = new ActionResult(action.id, failure.exitCode, false, true, null,
				'Not started: ${failure.id} failed');
			completed.set(key, result);
			results.push(result);
			pending.remove(key);
		}
	}

	/** Upper bound on simultaneous compiler actions, each of which holds a compiler heap. 0 means no limit. */
	public var maxConcurrentCompilers = 0;

	/**
	 * Shared token pool. When set, each action holds a token while it runs and Ninja builds draw further
	 * tokens from the same pool, so the machine sees one job limit however many tools run at once.
	 */
	public var jobServer:Null<JobServer>;

	#if (target.threaded && !eval)
	/**
	 * Work-queue scheduler. Whenever a worker is free, the ready action on the longest remaining chain
	 * starts, so a slow action never idles the other workers behind a wave barrier.
	 */
	function executeQueued(plan:ExecutionPlan):ExecutionResult {
		var started = Sys.time() * 1000.0,
			pending = new Map<String, ExecutionAction>(),
			completed = new Map<String, ActionResult>(),
			fingerprints = new Map<String, String>(),
			results:Array<ActionResult> = [],
			depth = chainDepths(plan),
			finished:Array<{
				action:ExecutionAction,
				result:ActionResult
			}> = [],
			mutex = new Mutex(),
			signal = new Lock(),
			running = 0,
			runningCompilers = 0,
			// Running actions that hold one of the `workerCount` slots: all of them but those waiting for a shared tree's lock
			// (`runProcess`). Threads give a slot back for such a wait, so it is read and changed under `mutex`.
			slotted = 0,
			// Threads whose wait for a lock ended, each waiting to be granted a slot again; they come before new actions.
			slotRequests:Array<Lock> = [];
		for (action in plan.actions)
			pending.set(action.id.key(), action);

		while (pending.iterator().hasNext() || running > 0) {
			stopAfterFailure(pending, completed, results);
			var propagated = true;
			while (propagated) {
				var newlyBlocked:Array<{action:ExecutionAction, failure:ActionResult}> = [];
				for (action in pending) {
					var failure = failedDependency(action, completed);
					if (failure != null)
						newlyBlocked.push({action: action, failure: failure});
				}
				newlyBlocked.sort((left, right) -> Reflect.compare(left.action.id.key(), right.action.id.key()));
				propagated = newlyBlocked.length > 0;
				for (blocked in newlyBlocked) {
					var result = new ActionResult(blocked.action.id, blocked.failure.exitCode, false, true, null,
						'Blocked by failed dependency ${blocked.failure.id}');
					completed.set(blocked.action.id.key(), result);
					results.push(result);
					pending.remove(blocked.action.id.key());
				}
			}
			var ready = [for (action in pending) if (dependenciesSucceeded(action, completed)) action];
			// Compiles first: each is one long action at the end of its chain (a project's Haxe compile takes many seconds and
			// waits for nothing but its FFI imports), so it starts the moment it is ready instead of behind the short steps of
			// longer chains. The rest by the length of the chain below them.
			ready.sort((left, right) -> {
				var compilers = (isCompiler(right) ? 1 : 0) - (isCompiler(left) ? 1 : 0);
				if (compilers != 0)
					return compilers;
				var difference = depthOf(depth, right.id.key()) - depthOf(depth, left.id.key());
				return difference != 0 ? difference : Reflect.compare(left.id.key(), right.id.key());
			});
			mutex.acquire();
			while (slotRequests.length > 0 && slotted < workerCount) {
				var nextRequest = slotRequests.shift();
				if (nextRequest != null) {
					slotted++;
					nextRequest.release();
				}
			}
			mutex.release();
			var readyProcesses = 0;
			for (action in ready)
				if (!isCompiler(action))
					readyProcesses++;
			for (action in ready) {
				var compiler = isCompiler(action);
				if (compiler && maxConcurrentCompilers > 0 && runningCompilers >= maxConcurrentCompilers)
					continue;
				// With multiple workers, keep one slot available for a ready non-compiler action (e.g. CMake/Ninja) so
				// long queues of compilation units do not starve native builds until Haxe compilation finishes.
				if (compiler && workerCount > 1 && runningCompilers >= workerCount - 1 && readyProcesses > 0)
					continue;
				mutex.acquire();
				var free = slotted < workerCount && slotRequests.length == 0;
				if (free)
					slotted++;
				mutex.release();
				if (!free)
					continue;
				pending.remove(action.id.key());
				running++;
				if (compiler)
					runningCompilers++;
				else
					readyProcesses--;
				announce(action);
				var currentAction = action,
					dependencyFingerprints =
						[for (dependency in action.dependencies) fingerprints.get(dependency.key())];
				Thread.create(function() {
					std.thread.Thread.nameCurrent("haxeon.build.action");
					// Always report and release: an exception escaping this thread would leave the
					// scheduler waiting on the lock forever.
					var server = jobServer,
						holdsToken = server != null && server.acquire();
					// Runs `wait` without this action's slot and job token, then takes a slot again, before the scheduler starts
					// anything new.
					function outsideSlot(wait:() -> Int):Int {
						var activeServer = server;
						if (holdsToken && activeServer != null)
							activeServer.release();
						holdsToken = false;
						mutex.acquire();
						slotted--;
						mutex.release();
						signal.release();
						var status = try wait() catch (_:haxe.Exception) 1,
							granted = new Lock();
						mutex.acquire();
						slotRequests.push(granted);
						mutex.release();
						signal.release();
						granted.wait();
						holdsToken = activeServer != null && activeServer.acquire();
						return status;
					}
					var actionStarted = Sys.time() * 1000.0;
					var result = try executeAction(currentAction, dependencyFingerprints, null, false,
						outsideSlot) catch (error:haxe.Exception)
						new ActionResult(currentAction.id, 1, false, false, null, Std.string(error));
					result.elapsedMs = Sys.time() * 1000.0 - actionStarted;
					if (holdsToken && server != null)
						server.release();
					mutex.acquire();
					finished.push({action: currentAction, result: result});
					mutex.release();
					signal.release();
				});
			}
			if (running == 0) {
				if (pending.iterator().hasNext())
					throw new InternalError("Execution plan has unresolved dependencies");
				break;
			}
			signal.wait();
			mutex.acquire();
			var batch = finished.splice(0, finished.length);
			mutex.release();
			// One release per finished action, but a batch may hold several: the surplus wakes are harmless.
			batch.sort((left, right) -> Reflect.compare(left.action.id.key(), right.action.id.key()));
			for (item in batch) {
				var result = item.result;
				running--;
				mutex.acquire();
				slotted--;
				mutex.release();
				if (isCompiler(item.action))
					runningCompilers--;
				completed.set(item.action.id.key(), result);
				results.push(result);
				var actionFingerprint = result.fingerprint;
				if (actionFingerprint != null)
					fingerprints.set(item.action.id.key(), actionFingerprint);
				finishedLine(item.action, result);
			}
		}
		return new ExecutionResult(results, Sys.time() * 1000.0 - started);
	}
	#end

	function withJobServer(action:ExecutionAction, variables:Map<String, String>):Map<String, String> {
		var server = jobServer;
		if (server == null || !action.jobserverClient)
			return variables;
		var result = new Map<String, String>();
		if (variables != null)
			for (key => value in variables)
				result.set(key, value);
		result.set("MAKEFLAGS", server.makeFlags);
		return result;
	}

	/**
	 * Runs a process action. One under a shared tree's lock (`ExecutionAction.sharedLock`) is told where to report that another
	 * build holds the lock (`HAXEON_LOCK_BUSY`): `haxeon-locked.cmake` then writes that file and exits without waiting. The
	 * wait (the same command with `HAXEON_LOCK_WAIT_ONLY`, which returns once the lock is free) runs outside the action's slot
	 * (`outsideSlot`), and the step then runs again in a slot. So the builds of shared trees count against `--jobs` like every
	 * other action, while a build that waits minutes for another one keeps no ready action from starting. Without
	 * `outsideSlot` (the wave scheduler) the script waits in the slot, as it does when an older copy ignores the variable.
	 */
	function runProcess(action:ExecutionAction, command:String, arguments:Array<String>, cwd:String,
			variables:Map<String, String>, ?outsideSlot:(Void -> Int) -> Int):Int {
		var launch = withBuildStart(action, withJobServer(action, variables));
		if (!action.sharedLock || outsideSlot == null)
			return ProcessRunner.run(command, arguments, cwd, launch);
		var busy = Path.join([
			environment.buildRoot,
			".haxeon",
			"locks",
			TextDigest.sha256(action.id.key() + "\n" + startedMs + "\n" + Std.random(0x3fffffff)).substr(0,
				16) + ".busy"
		]);
		Files.createDirectory(Path.directory(busy)).unwrap();
		while (true) {
			removeQuietly(busy);
			var status = ProcessRunner.run(command, arguments, cwd, withVariable(launch, "HAXEON_LOCK_BUSY", busy));
			if (status != 0 || !FileSystem.exists(busy))
				return status;
			removeQuietly(busy);
			var waited = outsideSlot(() -> ProcessRunner.run(command, arguments, cwd,
				withVariable(launch, "HAXEON_LOCK_WAIT_ONLY", "1")));
			if (waited != 0)
				return waited;
		}
	}

	static function withVariable(variables:Null<Map<String, String>>, name:String, value:String):Map<String, String> {
		var result = new Map<String, String>();
		if (variables != null)
			for (key => value in variables)
				result.set(key, value);
		result.set(name, value);
		return result;
	}

	static function removeQuietly(path:String):Void
		try {
			if (FileSystem.exists(path))
				FileSystem.deleteFile(path);
		} catch (_:haxe.Exception) {}

	/** Tells an action under a shared tree's lock when this execution began (see `haxeon-locked.cmake`). */
	function withBuildStart(action:ExecutionAction, variables:Map<String, String>):Map<String, String> {
		if (!action.sharedLock)
			return variables;
		var result = new Map<String, String>();
		if (variables != null)
			for (key => value in variables)
				result.set(key, value);
		result.set("HAXEON_BUILD_STARTED_MS", startedMs);
		return result;
	}

	/** Milliseconds since the epoch as decimal digits; avoids 32-bit Int overflow (Y2038) and Float scientific notation. */
	static function millisecondsNow():String {
		var ms = Math.ffloor(Sys.time() * 1000.0);
		if (ms <= 0.0)
			return "0";
		var chunk = 1000000000.0,
			high = Math.ffloor(ms / chunk),
			low = Std.int(ms - high * chunk);
		if (high <= 0.0)
			return Std.string(low);
		return Std.string(Std.int(high)) + StringTools.lpad(Std.string(low), "0", 9);
	}

	/** Length of the longest chain of dependents below each action, counting itself. */
	static function chainDepths(plan:ExecutionPlan):Map<String, Int> {
		var dependents = new Map<String, Array<String>>(),
			depth = new Map<String, Int>();
		for (action in plan.actions)
			for (dependency in action.dependencies) {
				var list = dependents.get(dependency.key());
				if (list == null) {
					list = [];
					dependents.set(dependency.key(), list);
				}
				list.push(action.id.key());
			}
		// `plan.actions` lists dependencies first, so walking it backwards sees every dependent before its dependency.
		var index = plan.actions.length;
		while (index > 0) {
			index--;
			var key = plan.actions[index].id.key(), longest = 0, list = dependents.get(key);
			if (list != null)
				for (dependent in list) {
					var dependentDepth = depthOf(depth, dependent);
					if (dependentDepth > longest)
						longest = dependentDepth;
				}
			depth.set(key, longest + 1);
		}
		return depth;
	}

	/** The depth of the action `key`, which every action of the plan has. */
	static function depthOf(depth:Map<String, Int>, key:String):Int {
		return depth.get(key) ?? throw new InternalError('Action $key has no depth');
	}

	static function isCompiler(action:ExecutionAction):Bool
		return switch action.action {
			case Compiler(_, _, _, _, _): true;
			case Process(_, _, _, _) | InProcess(_, _): false;
		};

	public function name():String
		return "native";

	function failedDependency(action:ExecutionAction, completed:Map<String, ActionResult>):Null<ActionResult> {
		for (dependency in action.dependencies) {
			var result = completed.get(dependency.key());
			if (result != null && !result.succeeded())
				return result;
		}
		return null;
	}

	function dependenciesSucceeded(action:ExecutionAction, completed:Map<String, ActionResult>):Bool {
		for (dependency in action.dependencies) {
			var result = completed.get(dependency.key());
			if (result == null || !result.succeeded())
				return false;
		}
		return true;
	}

	function executeAction(action:ExecutionAction, dependencyFingerprints:Array<Null<String>>,
			?preparedFingerprint:String,
			freshnessChecked:Bool = false, ?outsideSlot:(Void -> Int) -> Int):ActionResult {
		// A cold compiler action whose outputs are missing cannot be up to date, and its post-compile fingerprint replaces the
		// pre-compile one, so skip hashing inputs twice before compilation.
		var skipPreFingerprint = preparedFingerprint == null && !freshnessChecked && isCompiler(action)
			&& isCacheable(action) && !ArtifactCache.isShareable(action)
			&& (ActionFingerprint.load(environment.buildRoot, action) == null
			|| !ActionFingerprint.outputsExist(action));
		var fingerprint = skipPreFingerprint ? null : (preparedFingerprint == null ? fingerprintFor(action,
			dependencyFingerprints) : preparedFingerprint);
		if (!skipPreFingerprint && !freshnessChecked && fingerprint != null
			&& isUpToDate(action, fingerprint, dependencyFingerprints))
			return new ActionResult(action.id, 0, true, false, fingerprint);
		try {
			if (isCacheable(action))
				ActionFingerprint.forget(environment.buildRoot, action);
			ensureOutputDirectories(action);
			var unchanged = false;
			var status = switch action.action {
				case Process(command, arguments, cwd, variables):
					runProcess(action, command, arguments, cwd, variables, outsideSlot);
				case Compiler(_, _, _, _, invoke):
					invoke();
				case InProcess(_, run):
					unchanged = !run();
					0;
			};
			if (status == 0)
				requireOutputs(action);
			if (status == 0)
				fingerprint = producedFingerprint(action, dependencyFingerprints, fingerprint);
			if (status == 0 && isCacheable(action)) {
				// Compilation may discover a different set of source dependencies. Save their completed fingerprint.
				if (isCompiler(action))
					fingerprint = ActionFingerprint.compute(action, environment.buildRoot,
						environment.target.toString(), dependencyFingerprints, digests, true);
				if (fingerprint != null)
					ActionFingerprint.save(environment.buildRoot, action, fingerprint);
				if (ArtifactCache.isShareable(action))
					artifactCache.publish(action, ActionFingerprint.globalKey(action, environment.target.toString(),
						dependencyFingerprints, digests));
			}
			return new ActionResult(action.id, status, unchanged, false, fingerprint,
				status == 0 ? null : 'Action exited with status $status');
		} catch (error:haxe.Exception) {
			return new ActionResult(action.id, 1, false, false, null, Std.string(error));
		}
	}

	/** A successful process must actually produce every output it promised. */
	static function requireOutputs(action:ExecutionAction):Void {
		for (output in action.outputs)
			if (!action.outputExists(output))
				throw new InternalError('Action ${action.id} did not produce required output $output');
	}

	/**
	 * Fingerprints hash tool binaries and inputs, which is expensive (a 30 MB compiler takes ~25 s to
	 * hash under the Haxe interpreter). Only cacheable actions and actions others depend on use one;
	 * every other action always runs, so it gets none. An action that always runs (`alwaysRun`) is never checked, so it is
	 * fingerprinted only after it ran, by what it produced (`producedFingerprint`): a delegated CMake build does not wait for
	 * a walk of its whole source tree.
	 */
	function fingerprintFor(action:ExecutionAction, dependencyFingerprints:Array<Null<String>>):Null<String> {
		if (action.alwaysRun || (!isCacheable(action) && !dependedOn.exists(action.id.key())))
			return null;
		return ActionFingerprint.compute(action, environment.buildRoot, environment.target.toString(),
			dependencyFingerprints, digests);
	}

	/** The fingerprint a successful run hands to the actions after it: for one that always runs, its products'. */
	function producedFingerprint(action:ExecutionAction, dependencyFingerprints:Array<Null<String>>,
			fingerprint:Null<String>):Null<String> {
		if (!action.alwaysRun || !dependedOn.exists(action.id.key()))
			return fingerprint;
		return ActionFingerprint.computeProduced(action, environment.target.toString(), dependencyFingerprints,
			planOutputs, digests);
	}

	function isUpToDate(action:ExecutionAction, fingerprint:String, dependencyFingerprints:Array<Null<String>>):Bool {
		if (!isCacheable(action))
			return false;
		if (ActionFingerprint.load(environment.buildRoot, action) == fingerprint
			&& ActionFingerprint.outputsExist(action))
			return true;
		if (ArtifactCache.isShareable(action)
			&& artifactCache.restore(action,
			ActionFingerprint.globalKey(action, environment.target.toString(), dependencyFingerprints, digests))) {
			ActionFingerprint.save(environment.buildRoot, action, fingerprint);
			return true;
		}
		return false;
	}

	static function isCacheable(action:ExecutionAction):Bool
		return !action.alwaysRun && switch action.action {
			case Process(_, _, _, _): action.outputs.length > 0;
			case Compiler(_, _, _, _, _): action.outputs.length > 0;
			case InProcess(_, _): false;
		};

	static function ensureOutputDirectories(action:ExecutionAction):Void {
		for (output in action.outputs) {
			var directory = haxe.io.Path.directory(output);
			if (directory == "" || directory == "." || sys.FileSystem.exists(directory))
				continue;
			Files.createDirectory(directory).unwrap();
		}
	}
}
