package build;

import build.BuildEnvironment.BuildProfile;
import build.LoweringContext;
import build.WorkspaceManifest.WorkspaceProject;
import build.execution.ActionId;
import build.execution.ActionMerge;
import build.execution.ExecutionAction;
import build.execution.ExecutionPlan;
import build.native.NativeCMakeProvider;
import compiler.core.InternalError;
import compiler.core.Paths;
import project.ResolvedProject;
import std.process.ShellQuote;

/** A member project's share of the merged plan. */
class LoweredWorkspaceProject {
	public final name:String;
	public final project:ResolvedProject;

	/** Where this project's module lands, matching a standalone `haxeon build`. */
	public final output:String;

	public final actions:Array<ActionId>;

	/** See `WorkspaceProject.cacheTests` and `testInputs`. */
	public final cacheTests:Bool;

	public final testInputs:Array<String>;

	/** See `WorkspaceProject.shards`. */
	public final shards:Int;

	public function new(name:String, project:ResolvedProject, output:String, actions:Array<ActionId>,
			cacheTests:Bool = true, ?testInputs:Array<String>,
			shards:Int = 1) {
		this.name = name;
		this.project = project;
		this.output = output;
		this.actions = actions.copy();
		this.cacheTests = cacheTests;
		this.testInputs = testInputs == null ? [] : testInputs.copy();
		this.shards = shards;
	}
}

class LoweredWorkspace {
	public final environment:BuildEnvironment;
	public final plan:ExecutionPlan;
	public final projects:Array<LoweredWorkspaceProject>;

	/** Actions before merging, summed over projects. */
	public final rawActionCount:Int;

	/** For each merged action, the projects that requested it. */
	public final requestedBy:Map<String, Array<String>>;

	public function new(environment:BuildEnvironment, plan:ExecutionPlan, projects:Array<LoweredWorkspaceProject>,
			rawActionCount:Int,
			requestedBy:Map<String, Array<String>>) {
		this.environment = environment;
		this.plan = plan;
		this.projects = projects.copy();
		this.rawActionCount = rawActionCount;
		this.requestedBy = requestedBy;
	}
}

/**
 * Lowers several projects onto one shared build root and merges their actions into a single graph. Actions
 * with the same identity are one node: identical work requested by many projects runs once, and a node
 * that differs between projects is a conflict rather than a silent overwrite.
 */
class WorkspaceBuild {
	/** `warnings` and `style` are the command line's: its warning rules, after the packages' own, and how its compiles report. */
	public static function lower(workspace:WorkspaceManifest, projects:Array<WorkspaceProject>,
			resolve:(String) -> ResolvedProject, home:String,
			defines:Array<String>, checkOnly:Bool = false,
			warningsAsErrors:Bool = false, ?warnings:Array<compiler.WarningRule>,
			?style:compiler.driver.ReportStyle):LoweredWorkspace {
		var environment = new BuildEnvironment(workspace.root, workspace.buildRoot, BuildProfile.Debug),
			resolvedMembers:Array<{member:WorkspaceProject, project:ResolvedProject}> = [];
		for (member in projects) {
			var project = resolve(member.manifestPath);
			if (project.manifest.target != "host")
				throw new InternalError('Workspace project "${member.name}" targets "${project.manifest.target}"; workspace builds support "host" only');
			resolvedMembers.push({member: member, project: project});
		}
		var sharedCMakeDependencies = checkOnly
			? null : NativeCMakeProvider.sharedCMakeDependencies([for (entry in resolvedMembers) entry.project],
			new LoweringContext(environment, {compilerHome: home, sharedNative: true})),
			merged = new Map<String, ExecutionAction>(),
			order:Array<String> = [],
			requestedBy = new Map<String, Array<String>>(),
			lowered:Array<LoweredWorkspaceProject> = [],
			raw = 0;
		for (entry in resolvedMembers) {
			var member = entry.member,
				project = entry.project,
				output = checkOnly ? Paths.join([project.buildDirectory, "check", "main"])
					: Paths.join([project.buildDirectory, "host", "main.hl"]),
				plan = BuildPlanner.project(project, BuildIntent.Build, environment.target,
					checkOnly ? NativeArtifactDemand.None : NativeArtifactDemand.Shared),
				execution = PlanLowerer.lower(plan,
					new LoweringContext(environment, {
						project: project,
						output: output,
						compilerHome: home,
						extraDefines: defines,
						warnings: warnings,
						warningsAsErrors: warningsAsErrors,
						reportStyle: style,
						checkOnly: checkOnly,
						nativesFromHost: checkOnly,
						sharedNative: !checkOnly,
						sharedCMakeDependencies: sharedCMakeDependencies
					})),
				ids:Array<ActionId> = [];
			if (checkOnly)
				execution = ProjectBuild.checkExecution(execution);
			for (action in execution.actions) {
				var key = action.id.key(), existing = merged.get(key);
				if (existing == null) {
					merged.set(key, action);
					order.push(key);
					requestedBy.set(key, [member.name]);
				} else {
					var requesters = requestedBy.get(key);
					if (requesters == null)
						throw new InternalError('Missing requester list for action $key');
					merged.set(key,
						ActionMerge.combine(existing, action, requesters.join(", "), member.name));
					requesters.push(member.name);
				}
				ids.push(action.id);
				raw++;
			}
			lowered.push(new LoweredWorkspaceProject(member.name, project, output, ids, member.cacheTests,
				member.testInputs, member.shards));
		}
		var actions:Array<ExecutionAction> = [];
		for (key in order) {
			var action = merged.get(key);
			if (action != null)
				actions.push(action);
		}
		return new LoweredWorkspace(environment, new ExecutionPlan(actions), lowered, raw,
			requestedBy);
	}

	/**
	 * Adds one `test:<name>` action per project. It runs the project's module once everything built for it, the compile
	 * and the native libraries the module loads, has finished. Output goes to a per-project log so
	 * concurrent tests do not interleave; a failing test prints the tail of its log.
	 *
	 * A project with `shards` of N runs its module N times, as `test:<name>#<I>of<N>` actions that share the one compile and
	 * run side by side, each with `--shard I/N`. Each has its own log and its own cached result, so an edit that leaves a
	 * shard's inputs unchanged does not rerun it.
	 */
	public static function withTests(workspace:LoweredWorkspace, home:String, useCache:Bool = true):ExecutionPlan {
		if (Sys.systemName() == "Windows")
			throw new InternalError("Workspace tests currently run on Linux and macOS only");
		var actions = workspace.plan.actions.copy(),
			context = new LoweringContext(workspace.environment, {compilerHome: home, sharedNative: true}),
			hashlink = Paths.join([build.HashLinkPath.directory(home), "hl"]),
			variable = Sys.systemName() == "Mac" ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH",
			existing = Sys.getEnv(variable),
			runtime = runtimeFiles(home);
		for (member in workspace.projects) {
			var compile:Null<ActionId> = null;
			for (id in member.actions)
				if (StringTools.startsWith(id.key(), "compile-project:"))
					compile = id;
			if (compile == null)
				throw new InternalError('Workspace project "${member.name}" has no compile action to test');
			var directories = build.HashLinkPath.libraryPath(home), // What a passing run depends on besides the compile action: the module, the HashLink runtime,
				// the native libraries it loads, and the files beside its project. The project directory
				// stands in for test data; list data kept elsewhere under `inputs` in the workspace file.
				inputs = [member.output, member.project.root].concat(runtime).concat(member.testInputs);
			for (resolvedPackage in member.project.packages.packages) {
				var packageRoot = context.layout.packageRoot(resolvedPackage.name);
				directories.push(packageRoot);
				inputs.push(packageRoot);
				var sharedOutput = NativeCMakeProvider.sharedOutputDirectory(resolvedPackage, context);
				if (sharedOutput != null) {
					directories.push(sharedOutput);
					inputs.push(sharedOutput);
				}
			}
			if (existing != null && !existing.isEmpty())
				directories.push(existing);
			var testsDirectory = Paths.join([workspace.environment.buildRoot, "tests"]),
				environment = [variable => directories.join(":")];
			for (shard in 1...member.shards + 1) {
				var sharded = member.shards > 1,
					runName = sharded ? member.name + "#" + shard + "of" + member.shards : member.name,
					safeName = StringTools.replace(runName, "/", "-"),
					log = Paths.join([testsDirectory, safeName + ".log"]),
					stamp = Paths.join([testsDirectory, safeName + ".passed"]), // The stamp exists only while the last run of this action passed; the executor skips the run
					// when it exists and every input is unchanged since a passing run.
					arguments = sharded ? " --shard " + shard + "/" + member.shards : "",
					script =
						'mkdir -p ${ShellQuote.posix(testsDirectory)} && rm -f ${ShellQuote.posix(stamp)} && ${ShellQuote.posix(hashlink)} ${ShellQuote.posix(member.output)}$arguments > ${ShellQuote.posix(log)} 2>&1; status=$$?; '
						+ 'if [ $$status -eq 0 ]; then tail -n 1 ${ShellQuote.posix(log)}; touch ${ShellQuote.posix(stamp)}; else tail -n 40 ${ShellQuote.posix(log)}; fi; exit $$status';
				actions.push(new ExecutionAction(new ActionId("test:" + runName), member.actions, inputs, [stamp],
					'Test $runName (log: $log)',
					Process("sh", [
						"-c",
						script
					], member.project.root, environment), true, !(useCache && member.cacheTests), false, null, false));
			}
		}
		return new ExecutionPlan(actions);
	}

	/** HashLink and Haxeon runtime libraries a module loads, without the many compiled programs beside them. */
	static function runtimeFiles(home:String):Array<String> {
		var files:Array<String> = [];
		for (directory in build.HashLinkPath.libraryPath(home))
			if (sys.FileSystem.exists(directory) && sys.FileSystem.isDirectory(directory))
				for (entry in sys.FileSystem.readDirectory(directory)) {
					var path = Paths.join([directory, entry]);
					if (!sys.FileSystem.isDirectory(path)
						&& (entry == "hl"
						|| StringTools.endsWith(entry, ".hdll")
						|| StringTools.endsWith(entry, ".so")
						|| !StringTools.startsWith(entry, ".so.") && entry.contains(".so.")
						|| StringTools.endsWith(entry, ".dylib")))
						files.push(path);
				}
		return files;
	}
}
