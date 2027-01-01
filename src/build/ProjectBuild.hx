package build;

import build.BuildEnvironment.BuildProfile;
import build.BuildScope;
import build.LiveHistoryFile;
import build.LoweringContext;
import build.execution.ActionFingerprint;
import build.execution.ActionResult.ExecutionResult;
import build.execution.ExecutionAction;
import build.execution.ExecutionBackend.ExecutionBackendFactory;
import build.execution.ExecutionPlan;
import build.native.NativeCache;
import build.provider.GeneratorProvider;
import build.provider.ShaderProvider;
import compiler.core.InternalError;
import compiler.core.ReportStyle;
import compiler.core.Verbosity;
import platform.BuildOutput;
import platform.HostFiles;
import platform.Target;
import platform.TargetLayout;
import project.ResolvedProject;
import std.time.Clock;

/** How `ProjectBuild.build` builds, each left out for its default. */
typedef ProjectBuildOptions = {
	/** How many independent actions run at once. */
	final jobs:Int;

	final ?defines:Array<String>;

	/** The command line's warning rules (`-W`), after the packages' own. */
	final ?warnings:Array<compiler.WarningRule>;

	/** Fail on any emitted warning (`--warnings-as-errors`). */
	final ?warningsAsErrors:Bool;

	/** Build cache directory or `"off"` (`--build-cache=<dir>|off`); null uses the default under the build directory. */
	final ?buildCache:String;

	/** Compilation unit cache directory or `"off"` (`--unit-cache=<dir>|off`); null uses the default under the build directory. */
	final ?unitCache:String;

	/** The loopback port a profiled compile worker serves `hlprof-live` on (`--compiler-profile-port`). */
	final ?compilerProfilePort:Int;

	/** Print the plan instead of building (`--plan`), with why each artifact is in it when `explain`. */
	final ?planOnly:Bool;

	final ?explain:Bool;

	/** Print how long resolution, planning and execution took, and the compiler's reports (`--timings`). */
	final ?timings:Bool;

	/** How long resolving the project took, for the timings. */
	final ?resolutionMs:Float;

	final ?selfHosted:Bool;

	/** What to build; `Full` by default. */
	final ?scope:BuildScope;

	final ?live:Bool;
	final ?instrument:Bool;
	final ?session:BuildSession;

	/** Module metadata for development; on by default. */
	final ?developmentMetadata:Bool;

	/** Full debug information in a release build ahead of time (`optimized-debug`); off by default. */
	final ?nativeDebugInfo:Bool;

	/** The host by default. */
	final ?target:Target;

	final ?baseline:String;
	final ?style:ReportStyle;
	final ?aheadOfTime:Bool;
	final ?scriptModule:String;
	final ?webHost:String;

	/**
	 * The host the module runs in gives the native libraries, as a web host does, so they are not built: a Wasm test run's
	 * host gives none, and a test that needs one is left out of the build. A web host implies it.
	 */
	final ?nativesFromHost:Bool;

	final ?consoleProgram:Bool;
	final ?api:build.LoweringContext.ApiDescription;

	/** With `scope` `Check`: the typed lint the check's compile server runs in its place (`LoweringContext.lint`). */
	final ?lint:build.execution.CompilerClient.ServedLint;

	/** The app's web runner directory, whose `exports.txt` names the functions its page calls; null for none. */
	final ?webRunner:String;

	/** A wasm32 module exports its allocator's statistics (`--wasm-memory-stats`). */
	final ?wasmMemoryStats:Bool;

	/** A wasm-gc module counts its allocations (`--wasm-gc-allocation-count`). */
	final ?wasmGcAllocationCount:Bool;

	/** Called after a build that found every action up to date, with what it planned (`NoopReceipt.record`). */
	final ?upToDate:(environment:BuildEnvironment, execution:ExecutionPlan) -> Void;
}

/**
 * Project-facing structured build path shared by CLI build and run, for the host, Wasm and Android. An Android build compiles
 * the module Gradle packages and the project's native libraries (docs/design/ANDROID_BUILD.md).
 */
class ProjectBuild {
	/**
	 * The project's build directory. The instrumented flavor builds into its own (`build-instrument` beside `build`), so
	 * its compiler worker, module and instrumented native libraries never mix with the ordinary build's.
	 */
	public static function outputDirectory(project:ResolvedProject, instrument:Bool):String
		return project.buildDirectory + (instrument ? "-instrument" : "");

	/** The compiler defines that turn on the instrumented flavor's probes and scope them. */
	public static function instrumentDefines(project:ResolvedProject):Array<String> {
		var scope = project.manifest.instrument;
		return [
			"haxeon-instrument=1",
			"haxeon-instrument-include=" + scope.haxeInclude.join(","),
			"haxeon-instrument-exclude=" + scope.haxeExclude.join(",")
		];
	}

	/** Where an Android build writes its module, with `.hli` and `.hcs` beside it. */
	public static function androidModulePath(project:ResolvedProject, target:Target):String
		return new TargetLayout(BuildEnvironment.ofProject(project, BuildProfile.Release,
			target)).hashLinkModulePath("app");

	/**
	 * The compiler's reports under `--timings`: its phase and allocation reports too, whatever the verbosity, which the scripts
	 * that measure builds read. Not its pass reports, which stay at `-v diagnostic`: they meter every IR pass, and so change
	 * what is being timed.
	 */
	public static function timedReportStyle(shown:ReportStyle):ReportStyle
		return shown.verbosity.atLeast(Verbosity.Detailed) ? shown : shown.withVerbosity(Verbosity.Detailed);

	/** Builds `project` into `output` with the SDK at `home`, as `options` say. */
	public static function build(project:ResolvedProject, home:String, output:String, options:ProjectBuildOptions):Int {
		var defines = options.defines == null ? [] : options.defines,
			jobs = options.jobs,
			planOnly = options.planOnly == true,
			explain = options.explain == true,
			timingsEnabled = options.timings == true,
			scope = options.scope == null ? BuildScope.Full : options.scope,
			instrument = options.instrument == true,
			session = options.session,
			webHost = options.webHost,
			nativesFromHost = webHost != null || options.nativesFromHost == true;
		var shown = options.style == null ? ReportStyle.DEFAULT : options.style;
		var buildTarget = options.target == null ? Target.detectHost() : options.target;
		if (!buildTarget.isWasm() && !buildTarget.isAndroid() && !buildTarget.equals(Target.detectHost()))
			throw new InternalError('The structured build supports the host, wasm32 and android targets, not "$buildTarget"');
		var timings = new BuildTimings();
		timings.add("resolve", options.resolutionMs == null ? 0.0 : options.resolutionMs);
		if (instrument)
			defines = defines.concat(instrumentDefines(project));
		var skipUnsupportedWasmNative = buildTarget.isWasm() && !nativesFromHost;
		var environment = BuildEnvironment.ofProject(project, BuildProfile.Release, buildTarget, instrument),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target,
				(nativesFromHost || scope == Check
				|| scope == CompilerOnly) ? NativeArtifactDemand.None : NativeArtifactDemand.Shared,
				options.aheadOfTime == true, nativesFromHost, options.consoleProgram == true,
				skipUnsupportedWasmNative),
			lowerStarted = Clock.unixTime() * 1000.0;
		var execution = PlanLowerer.lower(plan,
			new LoweringContext(environment, {
				project: project,
				output: output,
				compilerHome: home,
				extraDefines: defines,
				warnings: options.warnings,
				warningsAsErrors: options.warningsAsErrors,
				buildCache: options.buildCache,
				unitCache: options.unitCache,
				compilerProfilePort: options.compilerProfilePort,
				selfHosted: options.selfHosted,
				live: options.live,
				session: session,
				// Android packages build their own trees, publishing into jniLibs, as Gradle packages them.
				nativeCache: buildTarget.isAndroid() ? null : () -> NativeCache.root(home, environment),
				developmentMetadata: options.developmentMetadata,
				nativeDebugInfo: options.nativeDebugInfo,
				baseline: options.baseline,
				reportStyle: timingsEnabled ? timedReportStyle(shown) : shown,
				checkOnly: scope == Check,
				skipNative: scope == CompilerOnly,
				skipUnsupportedWasmNative: skipUnsupportedWasmNative,
				scriptModule: options.scriptModule,
				webHost: webHost,
				webRunner: options.webRunner,
				nativesFromHost: nativesFromHost,
				api: options.api,
				lint: options.lint,
				wasmMemoryStats: options.wasmMemoryStats,
				wasmGcAllocationCount: options.wasmGcAllocationCount
			}));
		switch scope {
			case Full:
			case CompilerOnly | Edit:
				execution = compilerExecution(execution);
			case Check | Module:
				execution = checkExecution(execution);
		}
		timings.addElapsed("plan and lower", lowerStarted);
		if (planOnly) {
			println('Build ${project.rootPackage.name} [${new TargetLayout(environment).targetDirectory()}]');
			println(plan.toDebugString());
			if (explain)
				print(plan.toExplainString());
			println("Actions:");
			print(execution.toDebugString());
			if (timingsEnabled)
				print(timings.toString());
			return 0;
		}
		if (options.live == true && session != null && !session.liveCompiled)
			compileUnrecordedModule(execution, environment, output);
		var result = scope == Edit && session != null ? executeEdit(execution, environment, jobs, session,
			shown.verbosity) : ExecutionBackendFactory.create(environment, jobs, null, session,
			shown.verbosity).execute(execution);
		timings.add("execute", result.elapsedMs);
		var upToDate = options.upToDate;
		if (upToDate != null && session == null && result.exitCode == 0
			&& result.actions.length == execution.actions.length && result.actions.all(action -> action.skipped))
			upToDate(environment, execution);
		if (explain)
			print(plan.toExplainString());
		if (timingsEnabled)
			HostFiles.written(BuildOutput.progress().writeText(timings.toString()));
		return result.exitCode;
	}

	/**
	 * Has the build compile a watch's live module again when its history is not recorded, though its sources are as they were: only the
	 * compile server that published it can then patch it, and that server may be gone (a build whose native half failed publishes
	 * its module and ends, and its server records history only once idle). Taking the module as up to date would start the app on
	 * it, and the first server to compile the program would number a new module, which the app could only reload. A server that
	 * still holds the history finds nothing changed.
	 */
	static function compileUnrecordedModule(plan:ExecutionPlan, environment:BuildEnvironment, output:String):Void {
		if (LiveHistoryFile.isRecorded(output))
			return;
		for (action in plan.actions)
			if (action.action.match(Compiler(_, _, _, _, _)) && action.outputs.indexOf(output) >= 0)
				ActionFingerprint.forget(environment.buildRoot, action);
	}

	/**
		An `Edit` build: each compile runs unchecked, after its recorded fingerprint is dropped, and records its fingerprint when the
		watch is idle. The digest store is written then too.
	 **/
	static function executeEdit(plan:ExecutionPlan, environment:BuildEnvironment, jobs:Int, session:BuildSession,
			verbosity:Verbosity):ExecutionResult {
		var target = environment.target.toString(), buildRoot = environment.buildRoot;
		for (action in plan.actions)
			ActionFingerprint.forget(buildRoot, action);
		// Run on every build (`alwaysRun`), so the executor neither checks nor records a fingerprint.
		var unchecked = new ExecutionPlan([
			for (action in plan.actions)
				action.with({fingerprintDependencies: false, alwaysRun: true})
		]);
		var result = ExecutionBackendFactory.create(environment, jobs, null, session, verbosity,
			false).execute(unchecked);
		if (result.exitCode == 0)
			for (action in plan.actions)
				// From the inputs the compiler reported reading, so an edit saved since the compile is not taken as compiled.
				session.whenIdle("fingerprint:" + action.id.key(),
					() -> ActionFingerprint.save(buildRoot, action,
					ActionFingerprint.compute(action, buildRoot, target, [], session.digests, true)));
		session.whenIdle("digests", session.digests.save);
		return result;
	}

	/** The compile and every action it depends on (the FFI imports and generators it reads), without the native libraries. */
	public static function checkExecution(plan:ExecutionPlan):ExecutionPlan {
		var needed:Map<String, Bool> = [], pending = [];
		for (action in plan.actions)
			if (action.action.match(Compiler(_, _, _, _, _)))
				pending.push(action.id);
		if (pending.length == 0)
			throw new InternalError("Build plan has no compiler action");
		while (pending.length > 0) {
			var id = pending.pop();
			if (id == null || needed.exists(id.key()))
				continue;
			needed.set(id.key(), true);
			var action = plan.action(id);
			if (action != null)
				for (dependency in action.dependencies)
					pending.push(dependency);
		}
		return new ExecutionPlan([for (action in plan.actions) if (needed.exists(action.id.key())) action]);
	}

	/** The compiles, in the order the libraries' units need, and the shaders and generators they read. Nothing else runs. */
	static function compilerExecution(plan:ExecutionPlan):ExecutionPlan {
		var actions = [], compiles:Map<String, Bool> = [];
		for (action in plan.actions)
			if (action.action.match(Compiler(_, _, _, _, _)))
				compiles.set(action.id.key(), true);
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, _, _, _, _):
					var dependencies = action.dependencies.filter(id -> ShaderProvider.owns(id)
						|| GeneratorProvider.owns(id) || compiles.exists(id.key()));
					actions.push(action.with({dependencies: dependencies, fingerprintDependencies: false}));
				case Process(_, _, _, _) | InProcess(_, _):
					if (ShaderProvider.owns(action.id) || GeneratorProvider.owns(action.id))
						actions.push(action);
			}
		if (actions.length == 0)
			throw new InternalError("Build plan has no compiler action");
		return new ExecutionPlan(actions);
	}
}
