package cli;

import build.NativeTargetSupport;
import build.WorkspaceBuild;
import build.WorkspaceManifest;
import build.execution.Executor;
import build.execution.JobServer;
import build.native.NativeCMakeProvider;
import build.provider.FfiProvider;
import cli.CliBuildOptions.BuildOptions;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.TextDigest;
import compiler.core.UsageError;
import compiler.core.Verbosity;
import platform.BuildOutput;
import platform.HostFiles;
import platform.Target;
import project.PackageLockfile;
import project.PackageManifest;
import project.PackageResolver;
import project.ProjectDiscovery;
import project.ResolvedPackage;
import project.ResolvedProject;
import project.sources.PackageSourceCodec;
import project.sources.PackageSourceTools;
import project.sources.RegistryIndex;
import project.sources.RegistryPublisher;
import project.sources.SourceCache;
import std.fs.FileTree;
import std.fs.Files;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.time.Clock;

private typedef PackageOptions = {
	final projectPath:String;
	final locked:Bool;
}

private typedef AddOptions = {
	final projectPath:String;
	final name:Null<String>;
	/** A Git dependency's URL and ref, or null for a registry dependency. */
	final git:Null<String>;
	final rev:Null<String>;
	/** A registry dependency's registry (default `haxeon`) and version range (default: from its latest release). */
	final registry:Null<String>;
	final version:Null<String>;
}

private typedef PublishOptions = {
	final projectPath:String;
	final registry:String;
	final version:String;
}

/** Project, package, dependency, clean and workspace commands. */
class CliProjectCommands {
	/**
	 * `haxeon migrate [--project PATH | --workspace PATH] [--dry-run]`: rewrites a JSON project manifest (`haxeon.json` or
	 * `haxeon.<variant>.json`) or workspace manifest (`*.workspace.json`) as the matching `.toml` file.
	 */
	public static function migrate(arguments:Array<String>):Int {
		var projectPath:Null<String> = null, workspacePath:Null<String> = null, dryRun = false, index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--dry-run")
				dryRun = true;
			else if (argument == "--project") {
				if (index >= arguments.length)
					throw new UsageError('Option "--project" requires a value');
				projectPath = arguments[index++];
			} else if (argument.startsWith("--project="))
				projectPath = argument.removePrefix("--project=");
			else if (argument == "--workspace") {
				if (index >= arguments.length)
					throw new UsageError('Option "--workspace" requires a value');
				workspacePath = arguments[index++];
			} else if (argument.startsWith("--workspace="))
				workspacePath = argument.removePrefix("--workspace=");
			else
				throw new UsageError('Unknown migrate option "$argument"');
		}
		if (projectPath != null && workspacePath != null)
			throw new UsageError('Cannot combine "--project" with "--workspace"');
		if (workspacePath != null)
			return migrateWorkspace(workspacePath, dryRun);
		if (projectPath != null)
			return migrateProject(projectPath, dryRun);
		var directory = Cli.resolvePath(".", Files.workingDirectory().toString());
		if (HostFiles.exists(Paths.join([directory, PackageManifest.JSON_NAME])))
			return migrateProject(directory, dryRun);
		var jsonWorkspaces = WorkspaceManifest.filesWithSuffix(directory, WorkspaceManifest.JSON_SUFFIX);
		if (jsonWorkspaces.length == 1)
			return migrateWorkspaceFile(jsonWorkspaces[0], dryRun);
		if (jsonWorkspaces.length > 1)
			throw new UsageError('Multiple workspace files found in $directory ('
				+ [for (file in jsonWorkspaces) Paths.withoutDirectory(file)].join(", ") + '); pass --workspace PATH');
		if (HostFiles.exists(Paths.join([directory, PackageManifest.TOML_NAME])))
			throw new UsageError('${Paths.join([directory, PackageManifest.TOML_NAME])} is already TOML');
		var tomlWorkspaces = WorkspaceManifest.filesWithSuffix(directory, WorkspaceManifest.TOML_SUFFIX);
		if (tomlWorkspaces.length > 0)
			throw new UsageError('${tomlWorkspaces[0]} is already TOML');
		throw new UsageError('Project file not found: ${Paths.join([directory, PackageManifest.JSON_NAME])}');
	}

	static function migrateProject(projectPath:String, dryRun:Bool):Int {
		var manifestPath = projectManifestForMigration(projectPath, dryRun);
		if (PackageManifest.isToml(manifestPath))
			throw new UsageError(HostFiles.exists(manifestPath)
				? '$manifestPath is already TOML' : 'Project file not found: $manifestPath');
		if (!HostFiles.exists(manifestPath))
			throw new UsageError('Project file not found: $manifestPath');
		var tomlPath = Paths.withExtension(manifestPath, "toml");
		if (tomlPath == manifestPath)
			throw new UsageError('$manifestPath is not a JSON manifest');
		var toml = PackageManifest.migrateToToml(manifestPath, HostFiles.readText(manifestPath));
		if (dryRun) {
			print(toml);
			return 0;
		}
		if (HostFiles.exists(tomlPath))
			throw new UsageError('${Paths.directory(manifestPath)} has both ${Paths.withoutDirectory(tomlPath)} and ${Paths.withoutDirectory(manifestPath)}; remove ${Paths.withoutDirectory(manifestPath)}');
		HostFiles.writeText(tomlPath, toml);
		HostFiles.deleteFile(manifestPath);
		println('Migrated ${Cli.displayPath(manifestPath)} to ${Cli.displayPath(tomlPath)}');
		return 0;
	}

	static function migrateWorkspace(workspacePath:String, dryRun:Bool):Int {
		var path = Cli.resolvePath(workspacePath, Files.workingDirectory().toString());
		if (!HostFiles.isDirectory(path))
			return migrateWorkspaceFile(path, dryRun);
		var jsonWorkspaces = WorkspaceManifest.filesWithSuffix(path, WorkspaceManifest.JSON_SUFFIX);
		if (jsonWorkspaces.length == 1)
			return migrateWorkspaceFile(jsonWorkspaces[0], dryRun);
		if (jsonWorkspaces.length > 1)
			throw new UsageError('Multiple workspace files found in $path ('
				+ [for (file in jsonWorkspaces) Paths.withoutDirectory(file)].join(", ") + '); pass --workspace PATH');
		var tomlWorkspaces = WorkspaceManifest.filesWithSuffix(path, WorkspaceManifest.TOML_SUFFIX);
		if (tomlWorkspaces.length > 0)
			throw new UsageError('${tomlWorkspaces[0]} is already TOML');
		throw new UsageError('No *${WorkspaceManifest.JSON_SUFFIX} file found in $path');
	}

	static function migrateWorkspaceFile(manifestPath:String, dryRun:Bool):Int {
		if (WorkspaceManifest.isToml(manifestPath))
			throw new UsageError(HostFiles.exists(manifestPath)
				? '$manifestPath is already TOML' : 'Workspace file not found: $manifestPath');
		if (!HostFiles.exists(manifestPath))
			throw new UsageError('Workspace file not found: $manifestPath');
		var tomlPath = Paths.withExtension(manifestPath, "toml");
		if (tomlPath == manifestPath)
			throw new UsageError('$manifestPath is not a JSON workspace file');
		var toml = WorkspaceManifest.migrateToToml(manifestPath, HostFiles.readText(manifestPath));
		if (dryRun) {
			print(toml);
			return 0;
		}
		if (HostFiles.exists(tomlPath))
			throw new UsageError('${Paths.directory(manifestPath)} has both ${Paths.withoutDirectory(tomlPath)} and ${Paths.withoutDirectory(manifestPath)}; remove ${Paths.withoutDirectory(manifestPath)}');
		HostFiles.writeText(tomlPath, toml);
		HostFiles.deleteFile(manifestPath);
		println('Migrated ${Cli.displayPath(manifestPath)} to ${Cli.displayPath(tomlPath)}');
		return 0;
	}

	public static function add(arguments:Array<String>):Int {
		var options = parseAddOptions(arguments),
			manifestPath = Cli.projectManifest(options.projectPath);
		if (!HostFiles.exists(manifestPath))
			throw new UsageError('Project file not found: $manifestPath');
		var name = options.name != null ? options.name : (options.git == null ? null : inferPackageName(options.git));
		if (name == null || name.isEmpty())
			throw new UsageError('Git dependencies require a package name (pass it as the final argument or with --name)');
		var source:JsonValue, added:String;
		if (options.git != null) {
			var rev = options.rev;
			source = JsonValue.Object(JsonObject.of([
				new JsonField("git", JsonValue.Text(options.git)),
				new JsonField("rev", rev == null ? JsonValue.Null : JsonValue.Text(rev))
			]));
			added = 'Added Git dependency ${name}@${options.rev}';
		} else {
			var registry = options.registry == null ? PackageSourceCodec.DEFAULT_REGISTRY : options.registry,
				range = options.version == null ? "^" + registryIndex(registry,
					name).latest(name).version : options.version;
			// A dependency on the default registry is written as its version range alone: `ui = "^0.3.0"`.
			source = registry == PackageSourceCodec.DEFAULT_REGISTRY
				? JsonValue.Text(range) : JsonValue.Object(JsonObject.of([
					new JsonField("registry", JsonValue.Text(registry)),
					new JsonField("version", JsonValue.Text(range))
				]));
			added = 'Added ${name} ${range} from the "$registry" registry';
		}
		addTomlDependency(manifestPath, name, source);
		println(added);
		return 0;
	}

	/** The index of `registry` that `name` resolves from: the SDK's for the haxeon registry, else the source cache's. */
	static function registryIndex(registry:String, name:String):RegistryIndex
		return ProjectDiscovery.sourceAcquirer().registry.index(registry, name);

	/**
	 * Adds `name = { ... }` to a haxeon.toml's `[dependencies]` section (made at the end when there is none), keeping the rest of
	 * the file, comments included, as it is. The result must read back as a manifest that declares the dependency.
	 */
	static function addTomlDependency(manifestPath:String, name:String, source:JsonValue):Void {
		var content = HostFiles.readText(manifestPath),
			dependencies = JsonValues.get(PackageManifest.decode(manifestPath, content), "dependencies"),
			listed = dependencies?.asList();
		if (listed != null) {
			if (listed.any(item -> item.asText() == name))
				throw new InternalError('Dependency "$name" is already declared in $manifestPath');
			throw new InternalError('$manifestPath lists its dependencies as an array, which only takes them from the workspace; '
				+ 'write it as a [dependencies] table, with NAME = "workspace" for each, to add "$name"');
		}
		if (JsonValues.table(dependencies)?.has(name) == true)
			throw new InternalError('Dependency "$name" is already declared in $manifestPath');
		var wrapper = JsonObject.of([
			new JsonField("dependencies", JsonValue.Object(JsonObject.of([new JsonField(name, source)])))
		]);
		// The printed document is the section header, then the entry.
		var line = PackageManifest.toToml(wrapper).split("\n")[1],
			lines = content.split("\n"),
			section = -1;
		for (index in 0...lines.length)
			if (lines[index].split("#")[0].trim() == "[dependencies]")
				section = index;
		if (section < 0) {
			while (lines.length > 0 && lines[lines.length - 1].trim() == "")
				lines.pop();
			lines = lines.concat(["", "[dependencies]", line, ""]);
		} else {
			var end = section + 1;
			while (end < lines.length && !lines[end].trim().startsWith("["))
				end++;
			while (end > section + 1 && lines[end - 1].trim() == "")
				end--;
			lines.insert(end, line);
		}
		var updated = lines.join("\n"), problem = "the result does not declare it";
		var declares = try PackageManifest.parse(manifestPath,
			updated).dependencies.exists(name) catch (error:Exception) {
				problem = '$error';
				false;
			}
		if (!declares)
			throw new InternalError('Could not add "$name" to $manifestPath ($problem); add `$line` to its dependencies by hand');
		HostFiles.writeText(manifestPath, updated);
	}

	public static function install(arguments:Array<String>):Int {
		var options = parsePackageOptions(arguments, true, "install"),
			manifestPath = Cli.projectManifest(options.projectPath),
			lockPath = Cli.lockfilePath(manifestPath),
			lockfile = HostFiles.exists(lockPath)
				? PackageLockfile.parse(lockPath, HostFiles.readText(lockPath)) : null;
		if (options.locked && lockfile == null)
			throw new InternalError('haxeon.lock is required for "haxeon install --locked"');
		var project = resolveProject(manifestPath, lockfile, options.locked);
		if (!options.locked)
			project.lockfile.save(lockPath);
		println('${options.locked ? "Validated" : "Installed"} ${project.packages.packages.length} packages');
		return 0;
	}

	public static function update(arguments:Array<String>):Int {
		var options = parsePackageOptions(arguments, false, "update"),
			manifestPath = Cli.projectManifest(options.projectPath),
			project = resolveProject(manifestPath, null, false);
		project.lockfile.save(Cli.lockfilePath(manifestPath));
		println('Updated ${project.packages.packages.length} packages');
		return 0;
	}

	public static function publish(arguments:Array<String>):Int {
		var options = parsePublishOptions(arguments),
			manifestPath = Cli.projectManifest(options.projectPath),
			checksum = RegistryPublisher.publish(manifestPath,
				Paths.join([SourceCache.registryRoot(), TextDigest.sha256(options.registry)]),
				PackageManifest.parse(manifestPath, HostFiles.readText(manifestPath)).packageName, options.version, []);
		println('Published ${options.version} from $manifestPath to ${options.registry} (checksum $checksum)');
		return 0;
	}

	public static function packageCommand(arguments:Array<String>):Int {
		if (arguments.length == 0 || arguments[0] != "check")
			throw new UsageError('Usage: haxeon package check [--project PATH]');
		var options = parsePackageOptions(arguments.slice(1), false, "package check"),
			manifestPath = Cli.projectManifest(options.projectPath),
			project = Cli.discoverProject(manifestPath),
			target = Target.parse(project.manifest.target);
		NativeTargetSupport.validate(project, target);
		println('Package graph for ${project.rootPackage.name} [${target.toString()}]');
		for (resolvedPackage in project.packages.packages) {
			var native = resolvedPackage.manifest.native == null ? "none"
				: resolvedPackage.manifest.native.cmake != null ? "cmake"
				: resolvedPackage.manifest.native.cargo != null ? "cargo"
				: resolvedPackage.manifest.native.hxon != null ? "hxon" : "sources";
			println('  ${resolvedPackage.name} ${PackageSourceTools.describe(resolvedPackage.source)} native:$native');
		}
		if (HostFiles.exists(Cli.lockfilePath(manifestPath)))
			println("  lockfile: validated");
		else
			println("  lockfile: not present");
		return 0;
	}

	public static function tree(arguments:Array<String>):Int {
		var options = parsePackageOptions(arguments, false, "tree"),
			manifestPath = Cli.projectManifest(options.projectPath),
			project = Cli.discoverProject(manifestPath);
		printTree(project.rootPackage, project, "", new Map());
		return 0;
	}

	public static function why(arguments:Array<String>):Int {
		var projectPath = ".", packageName:Null<String> = null, index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--project") {
				if (index >= arguments.length)
					throw new UsageError('Option "--project" requires a value');
				projectPath = arguments[index++];
			} else if (argument.startsWith("--project="))
				projectPath = argument.removePrefix("--project=");
			else if (argument.startsWith("--"))
				throw new UsageError('Unknown why option "$argument"');
			else if (packageName == null)
				packageName = argument;
			else
				throw new UsageError('Unexpected why argument "$argument"');
		}
		if (packageName == null || packageName.isEmpty())
			throw new UsageError('Usage: haxeon why <package> [--project PATH]');
		var project = Cli.discoverProject(Cli.projectManifest(projectPath)),
			path = packagePath(project.rootPackage, packageName, project, new Map());
		if (path == null)
			throw new InternalError('Package "$packageName" is not reachable from ${project.rootPackage.name}');
		println(path.join(" -> "));
		return 0;
	}

	/**
	 * `haxeon clean`: removes the project's build directories (`outputDir`, and the instrumented flavor's beside it) and its tests
	 * project's. What projects share (compiler workers, the native and artifact caches) stays.
	 */
	public static function clean(arguments:Array<String>):Int {
		var options = parsePackageOptions(arguments, false, "clean"),
			manifestPath = Cli.projectManifest(options.projectPath),
			directories:Array<String> = [];
		if (!HostFiles.exists(manifestPath))
			throw new UsageError('Project file not found: $manifestPath');
		var testsDirectory = Paths.join([Paths.directory(manifestPath), "tests"]),
			tests = HostFiles.isDirectory(testsDirectory) ? PackageManifest.find(testsDirectory) : null;
		directories = buildDirectories(manifestPath);
		if (tests != null)
			directories = directories.concat(buildDirectories(tests));
		var removed = 0;
		for (directory in directories)
			if (HostFiles.exists(directory)) {
				FileTree.removeAll(directory).unwrap();
				println('Removed ${Cli.displayPath(directory)}');
				removed++;
			}
		if (removed == 0)
			println("Nothing to remove");
		return 0;
	}

	/** A project's build directories. One that would hold the project itself is refused, never removed. */
	static function buildDirectories(manifestPath:String):Array<String> {
		var manifest = PackageManifest.parse(manifestPath, HostFiles.readText(manifestPath)),
			root = Paths.normalize(Paths.directory(manifestPath));
		return [for (suffix in ["", "-instrument"]) {
			var directory = Cli.resolvePath(manifest.outputDir + suffix, root);
			if (directory == root || (root + "/").startsWith(directory + "/"))
				throw new InternalError('The "outputDir" of $manifestPath is $directory, which holds the project; remove its build by hand');
			directory;
		}];
	}

	/** `haxeon workspace plan|build|test|check`: lower member projects onto one graph and run, test, or type-check them. */
	public static function workspaceCommand(arguments:Array<String>):Int {
		var subcommand = arguments.shift() ?? "";
		if (WorkspaceOptions.COMMANDS.indexOf(subcommand) < 0)
			throw new UsageError(WorkspaceOptions.usage());
		var options = new WorkspaceOptions(arguments),
			checkOnly = subcommand == "check",
			reporting = workspaceReporting(options, checkOnly),
			jobs = options.jobs ?? CliBuildOptions.defaultWorkspaceJobs(),
			cwd = Files.workingDirectory().toString(),
			path = options.path,
			resolvedPath = path != null ? Cli.resolvePath(path, cwd) : WorkspaceManifest.find(cwd);
		if (resolvedPath == null)
			throw new UsageError('No *${WorkspaceManifest.TOML_SUFFIX} or *${WorkspaceManifest.JSON_SUFFIX} file found in $cwd; pass --workspace PATH');
		var workspace = WorkspaceManifest.load(resolvedPath),
			selected = [for (member in workspace.projects) if (options.selects(member)) member];
		if (selected.length == 0)
			throw new InternalError("No workspace projects selected");
		var generateTestEntry = checkOnly || subcommand == "test",
			started = Clock.unixTime() * 1000.0,
			lowered = WorkspaceBuild.lower(workspace, selected,
				manifest -> resolveWorkspaceMember(manifest, checkOnly, generateTestEntry),
				Cli.haxeonHome(), [], checkOnly, options.warningsAsErrors, reporting.warnings,
				reporting.style),
			elapsed = Clock.unixTime() * 1000.0 - started;
		if (subcommand != "plan") {
			FfiProvider.syncProjectsAudits([for (member in lowered.projects) member.project],
				options.frozenFfi || FfiProvider.isCiEnvironment(),
				args -> Cli.runCompilerRole("ffi-audit", "cli.ffi.AuditMain", args), Cli.displayPath);
			var execution = subcommand == "test" ? WorkspaceBuild.withTests(lowered, Cli.haxeonHome(),
				!options.noTestCache) : lowered.plan,
				verbosity = reporting.verbosity,
				executor = new Executor(lowered.environment, jobs, null, null, verbosity);
			BuildOutput.color = reporting.style.color;
			// Left out by `-v quiet`, which prints diagnostics and what failed.
			function say(line:String):Void
				if (verbosity.atLeast(Verbosity.Minimal))
					println(line);
			executor.maxConcurrentCompilers = options.compilers;
			executor.keepGoing = options.keepGoing;
			var ninja = checkOnly ? "" : NativeCMakeProvider.ninjaExecutable(Cli.haxeonHome()),
				server:Null<JobServer> = null;
			if (!checkOnly && NativeCMakeProvider.ninjaSupportsJobserver(ninja))
				server = JobServer.start(Paths.join([lowered.environment.buildRoot, ".haxeon"]), jobs);
			executor.jobServer = server;
			say('Workspace ${subcommand}: ${selected.length} projects, ${execution.actions.length} actions, $jobs jobs (planned in ${elapsed.toInt()} ms)');
			if (!checkOnly)
				say(server != null ? 'Job server: $jobs tokens shared with Ninja'
					: 'Job server: off (needs Ninja 1.13+; native builds use their own parallelism)');
			var result:build.execution.ActionResult.ExecutionResult;
			try {
				result = executor.execute(execution);
			} catch (error:Exception) {
				if (server != null)
					server.stop();
				throw error;
			}
			if (server != null)
				server.stop();
			var failed = [for (item in result.actions) if (!item.succeeded()) item];
			if (subcommand == "test") {
				var tests = [
					for (item in result.actions)
						if (item.id.key().startsWith("test:")) item
				];
				say("Tests:");
				for (item in tests)
					say('  ${item.succeeded() ? (item.skipped ? "pass (cached)" : "pass") : (item.blocked ? "blocked" : "FAIL")}  ${item.id.key().removePrefix("test:")}'
						+ (item.elapsedMs > 0 ? '  ${WorkspaceReport.duration(item.elapsedMs)}' : ""));
			}
			if (verbosity.atLeast(Verbosity.Normal)) {
				var timed = [for (item in result.actions) if (item.elapsedMs > 0) item];
				timed.sort((left, right) -> left.elapsedMs > right.elapsedMs
					? -1 : (left.elapsedMs < right.elapsedMs ? 1 : 0));
				say("Slowest actions:");
				for (item in timed.slice(0, 8))
					say('  ${(item.elapsedMs / 1000).toInt()}s  ${item.id.key()}');
			}
			if (checkOnly || subcommand == "test") {
				var outcomes = WorkspaceReport.of(lowered.projects, result.actions, lowered.requestedBy, checkOnly);
				for (line in WorkspaceReport.lines(outcomes))
					say(line);
				if (!verbosity.atLeast(Verbosity.Minimal))
					for (outcome in outcomes)
						if (outcome.reason != null)
							BuildOutput.error('${outcome.status}  ${outcome.name}  (${outcome.reason})');
			}
			say('${failed.length == 0 ? "OK" : "FAILED (" + failed.length + " actions)"} in ${(result.elapsedMs / 1000).toInt()}s');
			return failed.length == 0 ? 0 : (result.exitCode == 0 ? 1 : result.exitCode);
		}
		var shared = [
			for (action in lowered.plan.actions)
				if ((lowered.requestedBy.get(action.id.key()) ?? []).length > 1) action
		],
			cmake = [
				for (action in lowered.plan.actions)
					if (action.id.key().startsWith("native-cmake-")) action
			];
		println('Workspace ${workspace.path}: ${selected.length} projects');
		for (member in lowered.projects)
			println('  ${member.name}: ${member.actions.length} actions');
		println('Actions: ${lowered.rawActionCount} requested -> ${lowered.plan.actions.length} after merging (${lowered.rawActionCount - lowered.plan.actions.length} shared)');
		println('CMake actions: ${cmake.length} (each project would otherwise run its own)');
		if (shared.length > 0) {
			println("Shared actions:");
			for (action in shared) {
				var users = lowered.requestedBy.get(action.id.key()) ?? [];
				println('  ${action.id}  x${users.length}: ${users.join(", ")}');
			}
		}
		if (options.showActions)
			print(lowered.plan.toDebugString());
		println('Planned in ${elapsed.toInt()} ms');
		return 0;
	}

	/**
	 * Which warnings a workspace's compiles raise and how they report, as `haxeon check` reads the options. By default each action
	 * is a line, and a check's diagnostics are in the full format, which names a file by its path from the current directory; the
	 * short one's `Main.hx:2:14` could be any project's.
	 */
	static function workspaceReporting(options:WorkspaceOptions, checkOnly:Bool):BuildOptions {
		// The job count is not used, but finding its default can start a process.
		var defaults = [
			"--jobs=1",
			"--verbosity=normal",
			"--diagnostic-format=" + (checkOnly ? "full" : "short")
		];
		return CliBuildOptions.parse(defaults.concat(options.reporting));
	}

	/**
	 * Resolves a workspace member manifest, synthesizing a `TestEntry` harness for entry-less discovery test projects
	 * (projects declaring `@:test` functions without an explicit `entry`) when checking or testing the workspace.
	 */
	static function resolveWorkspaceMember(manifest:String, checkOnly:Bool,
			generateTestEntry:Bool):ResolvedProject {
		var resolved = Cli.discoverProject(manifest, null, !checkOnly);
		if (generateTestEntry && resolved.manifest.entry == null) {
			var target = Target.parse(resolved.manifest.target),
				root = TestEntry.writeIfAny(resolved, Paths.join([resolved.buildDirectory, "test-entry"]), [],
					target, "");
			if (root != null)
				resolved = ProjectDiscovery.resolve(manifest, target, false,
					resolved.manifest.withGeneratedEntry(TestEntry.MODULE, root), !checkOnly);
		}
		return resolved;
	}

	static function parsePackageOptions(arguments:Array<String>, allowLocked:Bool, command:String):PackageOptions {
		var projectPath = ".", locked = false, index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--locked") {
				if (!allowLocked)
					throw new UsageError('Unknown $command option "--locked"');
				locked = true;
			} else if (argument == "--project") {
				if (index >= arguments.length)
					throw new UsageError('Option "--project" requires a value');
				projectPath = arguments[index++];
			} else if (argument.startsWith("--project="))
				projectPath = argument.removePrefix("--project=");
			else
				throw new UsageError('Unknown $command option "$argument"');
		}
		return {projectPath: projectPath, locked: locked};
	}

	static function parseAddOptions(arguments:Array<String>):AddOptions {
		var projectPath = ".",
			name:Null<String> = null,
			git:Null<String> = null,
			rev:Null<String> = null,
			registry:Null<String> = null,
			version:Null<String> = null,
			index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--git" || argument == "--rev" || argument == "--name" || argument == "--project"
				|| argument == "--registry" || argument == "--version") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				var value = arguments[index++];
				switch argument {
					case "--git":
						git = value;
					case "--rev":
						rev = value;
					case "--name":
						name = value;
					case "--project":
						projectPath = value;
					case "--registry":
						registry = value;
					case "--version":
						version = value;
					case _:
				}
			} else if (argument.startsWith("--registry="))
				registry = argument.removePrefix("--registry=");
			else if (argument.startsWith("--version="))
				version = argument.removePrefix("--version=");
			else if (argument.startsWith("--git="))
				git = argument.removePrefix("--git=");
			else if (argument.startsWith("--rev="))
				rev = argument.removePrefix("--rev=");
			else if (argument.startsWith("--name="))
				name = argument.removePrefix("--name=");
			else if (argument.startsWith("--project="))
				projectPath = argument.removePrefix("--project=");
			else if (argument.startsWith("--"))
				throw new UsageError('Unknown add option "$argument"');
			else if (name == null)
				name = argument;
			else
				throw new UsageError('Unexpected add argument "$argument"');
		}
		if (git == null) {
			if (rev != null)
				throw new UsageError('Option "--rev" needs "--git"');
			if (name == null || name.isEmpty())
				throw new UsageError('A registry dependency needs a package name: haxeon add NAME');
			if ((registry != null && registry.isEmpty()) || (version != null && version.isEmpty()))
				throw new UsageError('Options "--registry" and "--version" need a non-empty value');
		} else {
			if (registry != null || version != null)
				throw new UsageError('Options "--registry" and "--version" are for registry dependencies, not "--git"');
			if (git.isEmpty())
				throw new UsageError('Option "--git" requires a non-empty URL');
			if (rev == null || rev.isEmpty())
				throw new UsageError('Option "--rev" requires a non-empty ref');
		}
		return {
			projectPath: projectPath,
			name: name,
			git: git,
			rev: rev,
			registry: registry,
			version: version
		};
	}

	static function parsePublishOptions(arguments:Array<String>):PublishOptions {
		var projectPath = ".", registry:Null<String> = null, version:Null<String> = null, index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--registry" || argument == "--version" || argument == "--project") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				var value = arguments[index++];
				switch argument {
					case "--registry":
						registry = value;
					case "--version":
						version = value;
					case "--project":
						projectPath = value;
					case _:
				}
			} else if (argument.startsWith("--registry="))
				registry = argument.removePrefix("--registry=");
			else if (argument.startsWith("--version="))
				version = argument.removePrefix("--version=");
			else if (argument.startsWith("--project="))
				projectPath = argument.removePrefix("--project=");
			else
				throw new UsageError('Unknown publish option "$argument"');
		}
		if (registry == null || registry.isEmpty())
			throw new UsageError('Option "--registry" requires a non-empty registry name');
		if (version == null || version.isEmpty())
			throw new UsageError('Option "--version" requires an exact package version');
		return {projectPath: projectPath, registry: registry, version: version};
	}

	static function resolveProject(manifestPath:String, lockfile:Null<PackageLockfile>, locked:Bool,
			?target:Target):ResolvedProject {
		return new PackageResolver(ProjectDiscovery.sourceAcquirer()).resolve(manifestPath, lockfile, locked, target,
			null, locked);
	}

	static function inferPackageName(url:String):String {
		var value = url;
		while (value.endsWith("/"))
			value = value.removeSuffix("/");
		var parts = value.splitOnceLast("/");
		value = parts == null ? value : parts.after;
		return value.removeSuffix(".git");
	}

	static function printTree(packageValue:ResolvedPackage, project:ResolvedProject, prefix:String,
			active:Map<String, Bool>):Void {
		println('$prefix${packageValue.name} [${projectPackageSource(packageValue)}]');
		if (active.exists(packageValue.name))
			return;
		active.set(packageValue.name, true);
		for (dependency in packageValue.dependencies) {
			var child = project.packages.get(dependency);
			if (child != null)
				printTree(child, project, prefix + "  ", active);
		}
		active.remove(packageValue.name);
	}

	static function projectPackageSource(packageValue:ResolvedPackage):String
		return PackageSourceTools.describe(packageValue.source);

	static function packagePath(current:ResolvedPackage, target:String, project:ResolvedProject,
			active:Map<String, Bool>):Null<Array<String>> {
		if (current.name == target)
			return [current.name];
		if (active.exists(current.name))
			return null;
		active.set(current.name, true);
		for (dependency in current.dependencies) {
			var child = project.packages.get(dependency);
			if (child != null) {
				var path = packagePath(child, target, project, active);
				if (path != null) {
					active.remove(current.name);
					return [current.name].concat(path);
				}
			}
		}
		active.remove(current.name);
		return null;
	}

	/** The manifest `haxeon migrate --project` names: the file, or the haxeon.toml or legacy haxeon.json of the directory. */
	static function projectManifestForMigration(projectPath:String, dryRun:Bool):String {
		var path = Cli.resolvePath(projectPath, Files.workingDirectory().toString());
		if (!HostFiles.isDirectory(path))
			return path;
		if (dryRun) {
			var json = Paths.join([path, PackageManifest.JSON_NAME]);
			if (HostFiles.exists(json))
				return json;
		}
		var found = PackageManifest.findForMigration(path);
		return found != null ? found : Paths.join([path, PackageManifest.JSON_NAME]);
	}
}
