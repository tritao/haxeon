package cli;

import build.HashLinkPath;
import build.WorkspaceManifest;
import build.provider.FfiProvider;
import cli.CliBuildOptions.BuildOptions;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.BuildOutput;
import platform.HostFiles;
import platform.ProcessRunner;
import project.PackageManifest;
import std.fs.Files;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.time.Clock;
import workspace.SourceFiles;
import workspace.WorkspaceFiles;

/** One library a workspace check found, and how its check ended. */
private class CheckedLibrary {
	public final manifestPath:String;

	/** The package's name, with its manifest's path from the workspace's directory. */
	public final label:String;

	/** The directory its check works in, which no other check may use meanwhile. */
	public var buildDirectory = "";

	/** `pass`, `FAIL` or `skip`; empty until it is known. */
	public var status = "";

	/** The errors and warnings of the check, or why it did not run. */
	public var output = "";

	public var elapsedMs = 0.0;

	public function new(manifestPath:String, label:String) {
		this.manifestPath = manifestPath;
		this.label = label;
	}
}

/**
 * `haxeon check --workspace FILE`: the check of `haxeon workspace check`, of the projects the workspace lists. With `--libraries`,
 * instead, of every library below the workspace file, listed or not: each `haxeon*.toml` with a `[package]` and no `entry` that
 * `[lint] exclude` does not leave out (`WorkspaceFiles.manifests`). Each is checked as `haxeon check --project` checks it, by a
 * process of its own, `--jobs` of them at once, so a library that fails, or does not even resolve, leaves the others' checks alone.
 */
class LibraryCheck {
	/** Checks at once by default, as `haxeon workspace` compiles (`--compilers`): each holds a compiler's heap. */
	static inline final DEFAULT_JOBS = 3;

	static final OPTIONS = ["--workspace", "--libraries"];

	/** Whether the arguments of `haxeon check` ask for a workspace rather than a project. */
	public static function requested(arguments:Array<String>):Bool {
		for (argument in arguments) {
			if (argument == "--")
				return false;
			if (OPTIONS.indexOf(argument.split("=")[0]) >= 0)
				return true;
		}
		return false;
	}

	public static function run(arguments:Array<String>):Int {
		if (arguments.any(argument -> argument.split("=")[0] == "--project"))
			throw new UsageError('"--project" checks one project; it cannot be combined with "--workspace" or "--libraries"');
		if (arguments.indexOf("--libraries") < 0)
			return CliProjectCommands.workspaceCommand(["check"].concat(arguments));
		var workspacePath:Null<String> = null,
			jobs = DEFAULT_JOBS,
			// What each library's check is given.
			rest:Array<String> = [],
			index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++],
				parts = argument.startsWith("--") ? argument.splitOnce("=") : null,
				name = parts == null ? argument : parts.before;
			if (argument == "--libraries")
				continue;
			if (name != "--workspace" && name != "--jobs" && name != "-j") {
				rest.push(argument);
				continue;
			}
			if (parts == null && index >= arguments.length)
				throw new UsageError('Option "$name" requires a value');
			var value = parts == null ? arguments[index++] : parts.after;
			if (name == "--workspace") {
				if (value == "")
					throw new UsageError('Option "--workspace" requires a value');
				workspacePath = value;
			} else
				jobs = CliBuildOptions.parse(["--jobs", value]).jobs ?? DEFAULT_JOBS;
		}
		var options = CliBuildOptions.parse(rest);
		CliDocAndFormatCommands.requireCheckOptions(options, "check", false);
		if (options.standardLibrary || options.debugPort != null || options.diagnosticsPort != null
			|| options.launchPlan != null)
			throw new UsageError('"--standard-library", "--debug-port", "--diagnostics-port" and "--launch-plan" are not options of haxeon check');
		if (options.buildDirectory != null)
			throw new UsageError('"--build-dir" names one project\'s build directory; "--libraries" checks many');
		var cwd = Files.workingDirectory().toString(),
			path = workspacePath != null ? Cli.resolvePath(workspacePath, cwd) : WorkspaceManifest.find(cwd);
		if (path == null)
			throw new UsageError('No *${WorkspaceManifest.TOML_SUFFIX} file found in $cwd; pass --workspace FILE');
		var started = Clock.unixTime() * 1000.0, libraries = find(path);
		if (libraries.length == 0)
			throw new UsageError('$path has no library to check: no haxeon*.toml below it has a [package] and no "entry"');
		BuildOutput.line('Checking ${libraries.length} libraries of ${Cli.displayPath(path)}, $jobs at once');
		check(libraries, options, rest, jobs);
		var failed = [for (library in libraries) if (library.status == "FAIL") library.label],
			skipped = [for (library in libraries) if (library.status == "skip") library].length;
		BuildOutput.line('${libraries.length - failed.length - skipped} passed, ${failed.length} failed, $skipped skipped in '
			+ WorkspaceReport.duration(Clock.unixTime() * 1000.0 - started));
		if (failed.length > 0)
			BuildOutput.error("Failed: " + failed.join(", "));
		return failed.length > 0 ? 1 : 0;
	}

	/** The libraries of the workspace at `path`, by manifest. One whose manifest cannot be read has failed already. */
	static function find(path:String):Array<CheckedLibrary> {
		var root = Paths.addTrailingSlash(Paths.normalize(WorkspaceManifest.load(path).root)),
			found:Array<CheckedLibrary> = [];
		for (manifestPath in WorkspaceFiles.load(path).manifests()) {
			if (!PackageManifest.isToml(manifestPath))
				continue;
			var relative = manifestPath.startsWith(root)
				? manifestPath.removePrefix(root) : manifestPath;
			try {
				var content = HostFiles.readText(manifestPath);
				// Before the rest of it is read: a file such as haxeon-sdk.toml is no manifest.
				if (!PackageManifest.declaresPackage(PackageManifest.decode(manifestPath, content)))
					continue;
				var manifest = PackageManifest.parse(manifestPath, content);
				if (manifest.entry != null)
					continue;
				var library = new CheckedLibrary(manifestPath, '${manifest.packageName} ($relative)');
				if (!hasSources(manifest, Paths.directory(manifestPath))) {
					library.status = "skip";
					library.output = "no .hx file in " + manifest.sourceRoots.join(", ");
				}
				found.push(library);
			} catch (error:Exception) {
				var library = new CheckedLibrary(manifestPath, relative);
				library.status = "FAIL";
				library.output = error.message;
				found.push(library);
			}
		}
		return found;
	}

	/** Whether the package at `directory` has a module; a package that only names others for its users to depend on has none. */
	static function hasSources(manifest:PackageManifest, directory:String):Bool {
		if (manifest.legacySources.length > 0)
			return true;
		for (sourceRoot in manifest.sourceRoots) {
			var path = Cli.resolvePath(sourceRoot, directory);
			if (HostFiles.exists(path) && (!HostFiles.isDirectory(path) || SourceFiles.expand([path]).length > 0))
				return true;
		}
		return false;
	}

	static function check(libraries:Array<CheckedLibrary>, options:BuildOptions, arguments:Array<String>,
			jobs:Int):Void {
		var target = options.target == null ? null : CliBuildOptions.parseTarget(options.target),
			// The libraries that share a build directory, by it: they are checked one after another.
			groups:Map<String, Array<CheckedLibrary>> = [],
			order:Array<Array<CheckedLibrary>> = [];
		for (library in libraries) {
			// Here, in one process, as it may rewrite an interface in the sources of a package several libraries depend on.
			if (library.status == "")
				try {
					var project = CliBuildCommands.resolveProject(options, library.manifestPath, target, false);
					FfiProvider.syncProjectAudits(project, options.frozenFfi || FfiProvider.isCiEnvironment(),
						args -> Cli.runCompilerRole("ffi-audit", "cli.ffi.AuditMain", args), Cli.displayPath);
					library.buildDirectory = project.buildDirectory;
				} catch (error:Exception) {
					library.status = "FAIL";
					library.output = error.message;
				}
			if (library.status != "") {
				report(library);
				continue;
			}
			var group = groups.get(library.buildDirectory);
			if (group == null) {
				group = [];
				groups.set(library.buildDirectory, group);
				order.push(group);
			}
			group.push(library);
		}
		var command = HashLinkPath.executable(Cli.haxeonHome(), "haxeon"),
			color = options.style.color ? "always" : "never",
			remaining = 0,
			// The threads take a group and hand each library back once checked; only this thread prints.
			ended:Array<CheckedLibrary> = [],
			mutex = new Mutex(),
			signal = new Semaphore();
		for (group in order)
			remaining += group.length;
		function work():Void {
			std.thread.Thread.nameCurrent("haxeon.check.library");
			while (true) {
				mutex.acquire();
				var group = order.shift();
				mutex.release();
				if (group == null)
					return;
				for (library in group) {
					checkOne(library, command, arguments, color);
					mutex.acquire();
					ended.push(library);
					mutex.release();
					signal.release();
				}
			}
		}
		for (_ in 0...(jobs < order.length ? jobs : order.length))
			std.thread.Thread.spawn("sys.thread", work);
		while (remaining > 0) {
			signal.acquire();
			mutex.acquire();
			var library = ended.shift();
			mutex.release();
			if (library != null)
				report(library);
			remaining--;
		}
	}

	static function checkOne(library:CheckedLibrary, command:String, arguments:Array<String>, color:String):Void {
		var started = Clock.unixTime() * 1000.0;
		// An exception that left the thread would leave the command waiting for this library.
		try {
			// The user's options come later, so theirs win; the colour is for this command's own output, not the pipe.
			var result = ProcessRunner.capture(command, [
				"check",
				"--project",
				library.manifestPath,
				"--verbosity=quiet",
				"--jobs=1"
			].concat(arguments).concat(["--color=" + color]));
			library.output = result.output.trimEnd();
			library.status = result.status == 0 ? "pass" : "FAIL";
		} catch (error:Exception) {
			library.output = error.message;
			library.status = "FAIL";
		}
		library.elapsedMs = Clock.unixTime() * 1000.0 - started;
	}

	/** A library's line, as its check ends, with what the check printed below it. */
	static function report(library:CheckedLibrary):Void {
		if (library.status == "skip") {
			BuildOutput.line('  skip  ${library.label}  (${library.output})');
			return;
		}
		BuildOutput.line('  ${library.status}  ${library.label}'
			+ (library.elapsedMs > 0 ? '  ${WorkspaceReport.duration(library.elapsedMs)}' : ""));
		if (library.output != "")
			BuildOutput.error(library.output);
	}
}
